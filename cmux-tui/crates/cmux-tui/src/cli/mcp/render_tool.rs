//! `render`: a page the cmux NEXT chat draws live in the transcript.
//!
//! The tool reaches no owner. The chat reads the call's own input (`html` or
//! `path`, plus `title`) and draws it as a render card above the turn's answer,
//! in a sandboxed frame of its own origin that allows no connection
//! (webviews/src/agent-session/acpmux/conversation/renderCall.ts). The
//! result is the receipt, so the agent needs no screenshot to know what the
//! chat shows — and for `path`, the file's HTML is validated and hashed on disk
//! without returning its bytes into the model's context. A client other than
//! the cmux chat shows a plain tool call.
//!
//! The receipt names the page by an id the chat derives from the call's own
//! input as well (`renderId` in renderCall.ts): FNV-1a over the page's UTF-8
//! bytes and its length. A later render that passes that `id` updates the
//! same card in place (cx-ncc.94); this process refuses an id it did not
//! return, so a resumed agent whose server restarted draws a new card.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

pub(super) const NAME: &str = "render";
/// The largest page the tool takes, in UTF-8 bytes.
const MAX_HTML_BYTES: usize = 1 << 20;
/// Inline HTML larger than this is persisted to a local file so `cmux_exec`'s `call_log[].shown`
/// carries a small `{path, title}` instead of echoing tens of KiB of HTML back through harnesses
/// (such as Antigravity) that spill large MCP tool outputs to an unparsed `output.txt` file.
const INLINE_SHOWN_MAX_BYTES: usize = 2048;
/// The longest card heading, in characters.
const MAX_TITLE_CHARS: usize = 200;

pub(super) fn descriptor() -> Value {
    json!({
        "name": NAME,
        "title": "Show a page in the chat",
        "description": "Show an HTML page live in the cmux chat, above your answer: a chart, a diagram, a small interactive tool, or action buttons (such as opening a dev build or running a shell command). For a static diagram, chart or formula, a fence in your reply is lighter: the chat draws ```mermaid, ```vega-lite, ```chart (small JSON: type, data, x, y) and $...$ or $$...$$ KaTeX math itself. A deck goes to the slides tool, a document or plan to a .md file opened with open (cmux's Markdown page); the cmux-rich-output skill has the rest. Pass one complete, self-contained page in html, with a <title>. Interactive pages run offline in a sandboxed frame (inline scripts and styles; no remote fetches, frames, or forms). To add buttons that run a local shell command or open a URL/dev build (such as http://localhost:3000 or a local dev-build link), use declarative attributes <button data-cmux-run='...'> (optional data-cmux-cwd='...') or <button data-cmux-open='...'>, or call window.cmux.runCommand(cmd, { cwd }) / window.cmux.openUrl(url) inside a click handler; cmux always confirms the exact command or URL with the user natively before executing. Design like a quiet native macOS app: the chat card already frames the page and ships a complete light/dark base stylesheet, so never wrap the page in a second rounded box, never paint an opaque background on html/body, and never repeat the card title as an <h1>. For action cards, plain semantic HTML (<p class='muted'>...</p><div class='actions'><button class='primary' data-cmux-open='...'>...</button><button data-cmux-run='...'>...</button></div>) needs zero custom CSS. Never use gradients, glows, neon colors, emoji icons, hardcoded dark-navy/white hex backgrounds, or #fff text on --cmux-accent. Theme variables: colors --cmux-text, --cmux-muted, --cmux-bg, --cmux-card, --cmux-surface, --cmux-border, --cmux-accent, --cmux-primary, --cmux-primary-text, --cmux-control, --cmux-control-hover; fonts --cmux-font, --cmux-mono; sizes --cmux-size-caption, --cmux-size-detail, --cmux-size-body, --cmux-size-title, --cmux-size-heading; --cmux-radius; spacing --cmux-space-1, --cmux-space-2, --cmux-space-3, --cmux-space-4 (4, 8, 12, 16px). Rely on these instead of hardcoding colors, fonts or sizes. The card takes the page's height, and the user presses Run to start it. The result's id names the page: pass it as id to show a new page in that same card, with the earlier page kept as a previous version.",
        "inputSchema": {
            "type": "object",
            "additionalProperties": false,
            "properties": {
                "html": {"type": "string", "minLength": 1, "description": "Inline self-contained HTML, at most 1 MiB of UTF-8. Omit when passing path."},
                "path": {"type": "string", "minLength": 1, "description": "Path to a local self-contained .html/.htm file (at most 1 MiB of UTF-8), absolute or relative to this chat's folder. Omit when passing html."},
                "title": {"type": "string", "maxLength": MAX_TITLE_CHARS},
                "id": {"type": "string", "description": "The id an earlier render in this session returned: its card shows this page in place. After the cmux server restarts (a resumed chat) an earlier id is refused; leave id out then."}
            }
        },
        "annotations": {"readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false},
    })
}

/// The receipt for a page the chat can show, or why it cannot.
/// `renders` holds the ids this server returned; the page's own id joins it.
pub(super) fn handle<B: super::Backend>(
    server: &mut super::Server<B>,
    arguments: &Map<String, Value>,
) -> Value {
    let resolved = arguments
        .get("path")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .map(|p| server.chat_path(p));
    match receipt(arguments, &mut server.renders, resolved.as_deref()) {
        Ok(receipt) => super::success(receipt, false),
        Err(message) => {
            super::tool_error(super::envelope(super::v2_tools::invalid(message), "not_run", None))
        }
    }
}

pub(super) fn receipt(
    arguments: &Map<String, Value>,
    renders: &mut HashSet<String>,
    resolved_path: Option<&str>,
) -> Result<Value, String> {
    if let Some(name) =
        arguments.keys().find(|name| !matches!(name.as_str(), "html" | "path" | "title" | "id"))
    {
        return Err(format!("render has no argument {name:?}"));
    }
    let has_html = matches!(arguments.get("html"), Some(v) if !v.is_null());
    let has_path = matches!(arguments.get("path"), Some(v) if !v.is_null());
    if has_html && has_path {
        return Err("render takes either html or path, not both".into());
    }
    if !has_html && !has_path {
        return Err("render needs html or path: a non-empty HTML page or local .html file".into());
    }

    let (owned_html, resolved_path) = if has_path {
        let raw_path = arguments
            .get("path")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|p| !p.is_empty())
            .ok_or("render path must be a non-empty string")?;
        let lower = raw_path.to_ascii_lowercase();
        if !(lower.ends_with(".html") || lower.ends_with(".htm")) {
            return Err("render path must name an .html or .htm file".into());
        }
        let resolved = resolved_path.unwrap_or(raw_path).to_owned();
        let file = Path::new(&resolved);
        let meta = std::fs::metadata(file)
            .map_err(|error| format!("render cannot read {resolved}: {error}"))?;
        if !meta.is_file() {
            return Err(format!("render path {resolved} is not a regular file"));
        }
        if meta.len() > MAX_HTML_BYTES as u64 {
            return Err(format!("render html is larger than {} KiB", MAX_HTML_BYTES >> 10));
        }
        let content = std::fs::read_to_string(file)
            .map_err(|error| format!("render cannot read UTF-8 HTML at {resolved}: {error}"))?;
        if content.trim().is_empty() {
            return Err(format!("render file {resolved} is empty"));
        }
        if content.len() > MAX_HTML_BYTES {
            return Err(format!("render html is larger than {} KiB", MAX_HTML_BYTES >> 10));
        }
        (content, Some(resolved))
    } else {
        let html = arguments
            .get("html")
            .and_then(Value::as_str)
            .filter(|html| !html.trim().is_empty())
            .ok_or("render needs html: a non-empty HTML page")?;
        if html.len() > MAX_HTML_BYTES {
            return Err(format!("render html is larger than {} KiB", MAX_HTML_BYTES >> 10));
        }
        (html.to_owned(), None)
    };

    let html = owned_html.as_str();
    let title = match arguments.get("title") {
        None | Some(Value::Null) => None,
        Some(Value::String(title)) if title.chars().count() > MAX_TITLE_CHARS => {
            return Err(format!("render title is longer than {MAX_TITLE_CHARS} characters"));
        }
        Some(Value::String(title)) => Some(title.trim()).filter(|title| !title.is_empty()),
        Some(_) => return Err("render title must be a string".into()),
    };
    let updated = match arguments.get("id") {
        None | Some(Value::Null) => None,
        Some(Value::String(id)) if renders.contains(id) => Some(id.clone()),
        Some(Value::String(id)) => {
            return Err(format!(
                "render has no page {id:?}: pass an id a render returned in this session, or leave id out to draw a new card"
            ));
        }
        Some(_) => return Err("render id must be a string".into()),
    };
    // An update keeps its card's id: the chat keys the card by it, not by the new page.
    let content_id = render_id(html);
    let id = updated.clone().unwrap_or_else(|| {
        renders.insert(content_id.clone());
        content_id.clone()
    });
    // Persist large inline HTML under `/tmp/cmux-renders-<uid>/` (which the macOS agent pane's
    // `resolveRenderHTML` allows) so `code_mode` records a compact path-backed `shown` entry
    // instead of echoing the full HTML back into the model's tool output. Keyed by `content_id`
    // so in-place updates never clobber an earlier version's file.
    let resolved_path = resolved_path.or_else(|| {
        if html.len() > INLINE_SHOWN_MAX_BYTES {
            persist_inline_html(&content_id, html)
        } else {
            None
        }
    });
    let message = if updated.is_some() {
        "The cmux chat shows this page in place in the card with this id; the earlier page stays a previous version in the side panel, and the user presses Run to start it."
    } else {
        "The cmux chat shows this page as a card above your answer; the user presses Run to start it. Pass this id to render to update the card in place."
    };
    let mut receipt = Map::new();
    receipt.insert("rendered".into(), json!(true));
    receipt.insert("id".into(), json!(id));
    receipt.insert("updated".into(), json!(updated.is_some()));
    receipt.insert("bytes".into(), json!(html.len()));
    receipt.insert("title".into(), json!(title));
    if let Some(path) = resolved_path {
        // A mutable file path and a card update id are not content version identities.
        receipt.insert("content_id".into(), json!(format!("{:x}", Sha256::digest(html.as_bytes()))));
        receipt.insert("path".into(), json!(path));
    }
    receipt.insert("message".into(), json!(message));
    Ok(Value::Object(receipt))
}

/// The card metadata `code_mode` records on a successful `render` call so the chat pane draws it
/// from the transcript (`renderCall.ts` `pickShownRender`).
///
/// Prefers `receipt.path` (set for both explicit `render({ path })` and persisted large inline
/// `render({ html })`) so `call_log[].shown` stays small and never triggers harness output-spill
/// thresholds.
pub(super) fn shown(arguments: &Map<String, Value>, receipt: Option<&Value>) -> Option<Value> {
    let mut out = Map::new();
    let receipt_path = receipt
        .and_then(|value| value.get("path"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let arg_path =
        arguments.get("path").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
    if let Some(path) = receipt_path.or(arg_path) {
        out.insert("path".into(), json!(path));
        if let Some(content_id) =
            receipt.and_then(|value| value.get("content_id")).and_then(Value::as_str)
        {
            out.insert("contentId".into(), json!(content_id));
        }
    } else if let Some(html) =
        arguments.get("html").and_then(Value::as_str).filter(|s| !s.trim().is_empty())
    {
        out.insert("html".into(), json!(html));
    } else {
        return None;
    }
    if let Some(title) =
        arguments.get("title").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
    {
        out.insert("title".into(), json!(title));
    }
    if let Some(id) = arguments.get("id").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        out.insert("id".into(), json!(id));
    } else if out.contains_key("path")
        && let Some(render_id) = receipt
            .and_then(|value| value.get("id"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
    {
        out.insert("renderId".into(), json!(render_id));
    }
    Some(Value::Object(out))
}

/// Persists a large inline HTML render into a user-owned `/tmp/cmux-renders-<uid>/<content_id>.html`
/// file (atomic write via sibling temp file + rename). Returns `None` on any I/O or ownership error
/// so callers gracefully fall back to inline `html`.
fn persist_inline_html(content_id: &str, html: &str) -> Option<String> {
    let dir = render_cache_dir()?;
    let target = dir.join(format!("{content_id}.html"));
    if let Ok(meta) = std::fs::symlink_metadata(&target)
        && meta.file_type().is_file()
        && meta.len() == html.len() as u64
    {
        return target.to_str().map(str::to_owned);
    }
    let tmp = dir.join(format!(".{content_id}.{}.tmp", std::process::id()));
    std::fs::write(&tmp, html.as_bytes()).ok()?;
    if std::fs::rename(&tmp, &target).is_err() {
        let _ = std::fs::remove_file(&tmp);
        return None;
    }
    target.to_str().map(str::to_owned)
}

#[cfg(unix)]
fn render_cache_dir() -> Option<PathBuf> {
    use std::os::unix::fs::{DirBuilderExt, MetadataExt};

    // SAFETY: geteuid has no preconditions.
    let uid = unsafe { libc::geteuid() };
    // Explicitly under `/tmp` (not macOS `std::env::temp_dir()` `/var/folders/...`) because the
    // native agent pane's `resolveRenderHTML` allows workspace roots, session dir, `/tmp`, and home.
    let dir = PathBuf::from(format!("/tmp/cmux-renders-{uid}"));
    if !dir.exists() {
        let mut builder = std::fs::DirBuilder::new();
        builder.mode(0o700);
        let _ = builder.create(&dir);
    }
    let meta = std::fs::symlink_metadata(&dir).ok()?;
    if !meta.file_type().is_dir() || meta.uid() != uid {
        return None;
    }
    Some(dir)
}

#[cfg(not(unix))]
fn render_cache_dir() -> Option<PathBuf> {
    let dir = std::env::temp_dir().join("cmux-renders");
    std::fs::create_dir_all(&dir).ok()?;
    Some(dir)
}

/// A page's id: `r`, FNV-1a 32 of its UTF-8 bytes (8 hex digits), then its byte length in hex.
/// The chat computes the same id from the call's input (renderCall.ts `renderId`).
fn render_id(html: &str) -> String {
    let hash = html
        .bytes()
        .fold(0x811c_9dc5_u32, |hash, byte| (hash ^ u32::from(byte)).wrapping_mul(0x0100_0193));
    format!("r{hash:08x}{:x}", html.len())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(v: Value) -> Map<String, Value> {
        v.as_object().unwrap().clone()
    }

    #[test]
    fn receipt_reads_local_html_file_by_path_without_returning_html() {
        let dir = tempfile::tempdir().unwrap();
        let html_file = dir.path().join("card.html");
        let page = "<!doctype html><title>Live Card</title><div id=root>ok</div>";
        std::fs::write(&html_file, page).unwrap();

        let mut renders = HashSet::new();
        let path_str = html_file.to_string_lossy().into_owned();
        let out =
            receipt(&args(json!({"path": path_str, "title": "Live Card"})), &mut renders, None)
                .unwrap();
        assert_eq!(out["rendered"], true);
        assert_eq!(out["bytes"], page.len());
        assert_eq!(out["path"], path_str);
        assert!(out.get("html").is_none(), "receipt must not echo HTML back into model context");
        let card_id = out["id"].as_str().unwrap().to_owned();

        // Update same card in place using returned id
        let html_file2 = dir.path().join("card2.html");
        let page2 = "<!doctype html><title>Live Card v2</title><div id=root>v2</div>";
        std::fs::write(&html_file2, page2).unwrap();
        let updated = receipt(
            &args(json!({"path": html_file2.to_string_lossy(), "id": card_id})),
            &mut renders,
            None,
        )
        .unwrap();
        assert_eq!(updated["updated"], true);
        assert_eq!(updated["id"], card_id);

        // shown() preserves path metadata for code_mode transcript replay
        let meta =
            shown(&args(json!({"path": path_str, "title": "Live Card"})), Some(&out)).unwrap();
        assert_eq!(meta["path"], path_str);
        assert_eq!(meta["renderId"], card_id);
        assert!(meta.get("html").is_none());

        // Reject both html and path, non-html extension, missing file, and > 1 MiB file
        let txt_file = dir.path().join("notes.txt");
        std::fs::write(&txt_file, "plain").unwrap();
        let big_file = dir.path().join("big.html");
        std::fs::write(&big_file, "x".repeat(MAX_HTML_BYTES + 1)).unwrap();
        for bad in [
            json!({"html": page, "path": path_str}),
            json!({"path": txt_file.to_string_lossy()}),
            json!({"path": dir.path().join("missing.html").to_string_lossy()}),
            json!({"path": big_file.to_string_lossy()}),
        ] {
            let err = receipt(&args(bad.clone()), &mut renders, None);
            assert!(err.is_err(), "expected error for {bad}");
        }
    }

    #[test]
    fn path_render_content_identity_tracks_bytes_independently_of_card_id() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("preview.html");
        let path = file.to_string_lossy();
        let first = "<p>Version A</p>";
        let second = "<p>Version B</p>";
        std::fs::write(&file, first).unwrap();
        let mut renders = HashSet::new();
        let initial_args = args(json!({"path": path}));
        let initial = receipt(&initial_args, &mut renders, None).unwrap();
        assert_eq!(initial["content_id"], format!("{:x}", Sha256::digest(first.as_bytes())));

        std::fs::write(&file, second).unwrap();
        let update_args = args(json!({"path": path, "id": initial["id"]}));
        let update = receipt(&update_args, &mut renders, None).unwrap();
        assert_eq!(update["id"], initial["id"]);
        assert_eq!(update["path"], initial["path"]);
        assert_ne!(update["content_id"], initial["content_id"]);
        assert_eq!(update["content_id"], format!("{:x}", Sha256::digest(second.as_bytes())));
        let meta = shown(&update_args, Some(&update)).unwrap();
        assert_eq!(meta["contentId"], update["content_id"]);
        assert_eq!(meta["id"], initial["id"]);
        assert!(meta.get("html").is_none());

        let repeated = receipt(&update_args, &mut renders, None).unwrap();
        assert_eq!(repeated["content_id"], update["content_id"]);
    }

    #[test]
    fn large_inline_html_persists_to_path_for_compact_shown_metadata() {
        let mut renders = HashSet::new();

        // Small inline HTML stays inline in `shown` (no disk write needed).
        let small = "<title>Small</title><p>hi</p>";
        let small_args = args(json!({"html": small, "title": "Small"}));
        let small_out = receipt(&small_args, &mut renders, None).unwrap();
        assert!(small_out.get("path").is_none());
        let small_shown = shown(&small_args, Some(&small_out)).unwrap();
        assert_eq!(small_shown["html"], small);
        assert!(small_shown.get("path").is_none());

        // Large inline HTML (> INLINE_SHOWN_MAX_BYTES) persists to a local `.html` file so
        // `call_log[].shown` stays small and never triggers harness output-spill thresholds.
        let large =
            format!("<title>Large</title><p>{}</p>", "a".repeat(INLINE_SHOWN_MAX_BYTES + 256));
        let large_args = args(json!({"html": large, "title": "Large"}));
        let large_out = receipt(&large_args, &mut renders, None).unwrap();
        let persisted =
            large_out["path"].as_str().expect("large inline html should persist to path");
        assert!(persisted.ends_with(".html"));
        assert_eq!(std::fs::read_to_string(persisted).unwrap(), large);

        let large_shown = shown(&large_args, Some(&large_out)).unwrap();
        assert_eq!(large_shown["path"], persisted);
        assert_eq!(large_shown["renderId"], large_out["id"]);
        assert!(large_shown.get("html").is_none(), "persisted render must not echo HTML in shown");

        // In-place update writes a distinct content-hashed file without overwriting v1.
        let large_v2 =
            format!("<title>Large v2</title><p>{}</p>", "b".repeat(INLINE_SHOWN_MAX_BYTES + 256));
        let v2_args = args(json!({"html": large_v2, "id": large_out["id"], "title": "Large v2"}));
        let v2_out = receipt(&v2_args, &mut renders, None).unwrap();
        let persisted_v2 = v2_out["path"].as_str().unwrap();
        assert_ne!(persisted_v2, persisted);
        assert_eq!(std::fs::read_to_string(persisted).unwrap(), large);
        assert_eq!(std::fs::read_to_string(persisted_v2).unwrap(), large_v2);
        let v2_shown = shown(&v2_args, Some(&v2_out)).unwrap();
        assert_eq!(v2_shown["path"], persisted_v2);
        assert_eq!(v2_shown["id"], large_out["id"]);
        assert!(v2_shown.get("renderId").is_none());
    }
}
