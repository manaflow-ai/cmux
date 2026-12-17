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

pub(super) const NAME: &str = "render";
/// The largest page the tool takes, in UTF-8 bytes.
const MAX_HTML_BYTES: usize = 1 << 20;
/// Inline HTML larger than this is persisted to a local file so `cmux_exec`'s `call_log[].shown`
/// carries a small `{path, title}` instead of echoing tens of KiB of HTML back through harnesses
/// (such as Antigravity) that spill large MCP tool outputs to an unparsed `output.txt` file.
const INLINE_SHOWN_MAX_BYTES: usize = 2048;
/// The longest card heading, in characters.
const MAX_TITLE_CHARS: usize = 200;
/// The longest paired pane label, in characters.
const MAX_LABEL_CHARS: usize = 60;

pub(super) fn descriptor() -> Value {
    json!({
        "name": NAME,
        "title": "Show a page in the chat",
        "description": "Show an HTML page live in the cmux chat, above your answer: a chart, a diagram, a small interactive tool, a 1:1 UI preview (via path, such as a card built by `bun run gallery:card <entry>[/<variant>] --out /tmp/card.html`), a side-by-side Before/After pair (via `pair: [{path|html, label?}, {path|html, label?}]`), or action buttons (such as opening a dev build or running a shell command). For a static diagram, chart or formula, a fence in your reply is lighter: the chat draws ```mermaid, ```vega-lite, ```chart (small JSON: type, data, x, y) and $...$ or $$...$$ KaTeX math itself. A deck goes to the slides tool, a document or plan to a .md file opened with open (cmux's Markdown page); the cmux-rich-output and cmux-ui-preview skills have the rest. Pass one complete, self-contained page in html, a local .html file in path (zero HTML tokens in context), or two pages in pair, with a <title>. Interactive pages run offline in a sandboxed frame (inline scripts and styles; no remote fetches, frames, or forms). To add buttons that run a local shell command or open a URL/dev build (such as http://localhost:3000 or a local dev-build link), use declarative attributes <button data-cmux-run='...'> (optional data-cmux-cwd='...') or <button data-cmux-open='...'>, or call window.cmux.runCommand(cmd, { cwd }) / window.cmux.openUrl(url) inside a click handler; cmux always confirms the exact command or URL with the user natively before executing. Design like a quiet native macOS app: the chat card already frames the page and ships a complete light/dark base stylesheet, so never wrap the page in a second rounded box, never paint an opaque background on html/body, and never repeat the card title as an <h1>. For action cards, plain semantic HTML (<p class='muted'>...</p><div class='actions'><button class='primary' data-cmux-open='...'>...</button><button data-cmux-run='...'>...</button></div>) needs zero custom CSS. Never use gradients, glows, neon colors, emoji icons, hardcoded dark-navy/white hex backgrounds, or #fff text on --cmux-accent. Theme variables: colors --cmux-text, --cmux-muted, --cmux-bg, --cmux-card, --cmux-surface, --cmux-border, --cmux-accent, --cmux-primary, --cmux-primary-text, --cmux-control, --cmux-control-hover; fonts --cmux-font, --cmux-mono; sizes --cmux-size-caption, --cmux-size-detail, --cmux-size-body, --cmux-size-title, --cmux-size-heading; --cmux-radius; spacing --cmux-space-1, --cmux-space-2, --cmux-space-3, --cmux-space-4 (4, 8, 12, 16px). Rely on these instead of hardcoding colors, fonts or sizes. The card takes the page's height, and the user presses Run to start it. The result's id names the page: pass it as id to show a new page in that same card, with the earlier page kept as a previous version.",
        "inputSchema": {
            "type": "object",
            "additionalProperties": false,
            "properties": {
                "html": {"type": "string", "minLength": 1, "description": "Inline self-contained HTML, at most 1 MiB of UTF-8. Omit when passing path or pair."},
                "path": {"type": "string", "minLength": 1, "description": "Path to a local self-contained .html/.htm file (at most 1 MiB of UTF-8), absolute or relative to this chat's folder. Omit when passing html or pair."},
                "pair": {
                    "type": "array",
                    "minItems": 2,
                    "maxItems": 2,
                    "description": "Two self-contained HTML pages shown side-by-side in one card (for example Before and After 1:1 interactive previews). Each entry takes html or path (at most 1 MiB each) and an optional label. Omit top-level html and path when passing pair.",
                    "items": {
                        "type": "object",
                        "additionalProperties": false, // skew: strict: an MCP tool input schema the model fills in, like the top level; no peer decodes it
                        "properties": {
                            "html": {"type": "string", "minLength": 1},
                            "path": {"type": "string", "minLength": 1},
                            "label": {"type": "string", "maxLength": MAX_LABEL_CHARS}
                        }
                    }
                },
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
    // Resolve every path the call names before `renders` is borrowed mutably: the resolver must
    // not hold `server` while `receipt_with_resolver` writes the returned id into it.
    let resolved: std::collections::HashMap<String, String> = std::iter::once(arguments)
        .chain(
            arguments
                .get("pair")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(Value::as_object),
        )
        .filter_map(|obj| obj.get("path").and_then(Value::as_str).map(str::trim))
        .filter(|p| !p.is_empty())
        .map(|p| (p.to_owned(), server.chat_path(p)))
        .collect();
    let resolve = |raw: &str| resolved.get(raw).cloned().unwrap_or_else(|| raw.to_owned());
    match receipt_with_resolver(arguments, &mut server.renders, &resolve) {
        Ok(receipt) => super::success(receipt, false),
        Err(message) => {
            super::tool_error(super::envelope(super::v2_tools::invalid(message), "not_run", None))
        }
    }
}

fn load_page(
    obj: &Map<String, Value>,
    resolve: &dyn Fn(&str) -> String,
) -> Result<(String, Option<String>), String> {
    let has_html = matches!(obj.get("html"), Some(v) if !v.is_null());
    let has_path = matches!(obj.get("path"), Some(v) if !v.is_null());
    if has_html && has_path {
        return Err("render takes either html or path, not both".into());
    }
    if !has_html && !has_path {
        return Err("render needs html or path: a non-empty HTML page or local .html file".into());
    }
    if has_path {
        let raw_path = obj
            .get("path")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|p| !p.is_empty())
            .ok_or("render path must be a non-empty string")?;
        let lower = raw_path.to_ascii_lowercase();
        if !(lower.ends_with(".html") || lower.ends_with(".htm")) {
            return Err("render path must name an .html or .htm file".into());
        }
        let resolved = resolve(raw_path);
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
        Ok((content, Some(resolved)))
    } else {
        let html = obj
            .get("html")
            .and_then(Value::as_str)
            .filter(|html| !html.trim().is_empty())
            .ok_or("render needs html: a non-empty HTML page")?;
        if html.len() > MAX_HTML_BYTES {
            return Err(format!("render html is larger than {} KiB", MAX_HTML_BYTES >> 10));
        }
        Ok((html.to_owned(), None))
    }
}

#[cfg(test)]
pub(super) fn receipt(
    arguments: &Map<String, Value>,
    renders: &mut HashSet<String>,
    resolved_path: Option<&str>,
) -> Result<Value, String> {
    let resolve = |raw: &str| resolved_path.unwrap_or(raw).to_owned();
    receipt_with_resolver(arguments, renders, &resolve)
}

fn receipt_with_resolver(
    arguments: &Map<String, Value>,
    renders: &mut HashSet<String>,
    resolve: &dyn Fn(&str) -> String,
) -> Result<Value, String> {
    if let Some(name) = arguments
        .keys()
        .find(|name| !matches!(name.as_str(), "html" | "path" | "pair" | "title" | "id"))
    {
        return Err(format!("render has no argument {name:?}"));
    }
    let has_html = matches!(arguments.get("html"), Some(v) if !v.is_null());
    let has_path = matches!(arguments.get("path"), Some(v) if !v.is_null());
    let has_pair = matches!(arguments.get("pair"), Some(v) if !v.is_null());
    if has_pair && (has_html || has_path) {
        return Err("render takes pair or html/path, not both".into());
    }

    let (hash_seed, total_bytes, single_path, pair_receipt) = if has_pair {
        let items = arguments
            .get("pair")
            .and_then(Value::as_array)
            .ok_or("render pair must be a 2-item array")?;
        if items.len() != 2 {
            return Err("render pair requires exactly 2 items".into());
        }
        let mut seed_parts = Vec::with_capacity(2);
        let mut total = 0usize;
        let mut pair_meta = Vec::with_capacity(2);
        for item in items {
            let obj = item.as_object().ok_or("each render pair item must be an object")?;
            if let Some(name) =
                obj.keys().find(|name| !matches!(name.as_str(), "html" | "path" | "label"))
            {
                return Err(format!("render pair item has no argument {name:?}"));
            }
            let label = match obj.get("label") {
                None | Some(Value::Null) => None,
                Some(Value::String(label)) if label.chars().count() > MAX_LABEL_CHARS => {
                    return Err(format!(
                        "render pair label is longer than {MAX_LABEL_CHARS} characters"
                    ));
                }
                Some(Value::String(label)) => Some(label.trim()).filter(|s| !s.is_empty()),
                Some(_) => return Err("render pair label must be a string".into()),
            };
            let (content, resolved) = load_page(obj, resolve)?;
            total += content.len();
            let mut meta = Map::new();
            meta.insert("bytes".into(), json!(content.len()));
            if let Some(path) = resolved {
                meta.insert("path".into(), json!(path));
            }
            if let Some(label) = label {
                meta.insert("label".into(), json!(label));
            }
            pair_meta.push(Value::Object(meta));
            seed_parts.push(content);
        }
        let combined = format!("{}\0{}", seed_parts[0], seed_parts[1]);
        (combined, total, None, Some(Value::Array(pair_meta)))
    } else {
        let (content, resolved) = load_page(arguments, resolve)?;
        let len = content.len();
        (content, len, resolved, None)
    };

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
    let content_id = render_id(&hash_seed);
    let id = updated.clone().unwrap_or_else(|| {
        renders.insert(content_id.clone());
        content_id.clone()
    });
    // Persist large inline HTML under `/tmp/cmux-renders-<uid>/` (which the macOS agent pane's
    // `resolveRenderHTML` allows) so `code_mode` records a compact path-backed `shown` entry
    // instead of echoing the full HTML back into the model's tool output. Keyed by `content_id`
    // so in-place updates never clobber an earlier version's file.
    // A pair keeps its own per-pane entries; only a single inline page is persisted.
    let single_path = single_path.or_else(|| {
        if pair_receipt.is_none() && hash_seed.len() > INLINE_SHOWN_MAX_BYTES {
            persist_inline_html(&content_id, &hash_seed)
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
    receipt.insert("bytes".into(), json!(total_bytes));
    receipt.insert("title".into(), json!(title));
    if let Some(path) = single_path {
        receipt.insert("path".into(), json!(path));
    }
    if let Some(pair) = pair_receipt {
        receipt.insert("pair".into(), pair);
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
    if let Some(items) = arguments.get("pair").and_then(Value::as_array)
        && items.len() == 2
    {
        let mut shown_items = Vec::with_capacity(2);
        for item in items {
            let obj = item.as_object()?;
            let mut pane = Map::new();
            if let Some(html) =
                obj.get("html").and_then(Value::as_str).filter(|s| !s.trim().is_empty())
            {
                pane.insert("html".into(), json!(html));
            } else if let Some(path) =
                obj.get("path").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
            {
                pane.insert("path".into(), json!(path));
            } else {
                return None;
            }
            if let Some(label) =
                obj.get("label").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
            {
                pane.insert("label".into(), json!(label));
            }
            shown_items.push(Value::Object(pane));
        }
        out.insert("pair".into(), Value::Array(shown_items));
    } else if let Some(path) = receipt_path.or(arg_path) {
        out.insert("path".into(), json!(path));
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
    fn receipt_supports_paired_file_backed_cards_without_echoing_html() {
        let dir = tempfile::tempdir().unwrap();
        let before = dir.path().join("before.html");
        let after = dir.path().join("after.html");
        let before_html = "<!doctype html><title>Before</title><p>old</p>";
        let after_html = "<!doctype html><title>After</title><p>new</p>";
        std::fs::write(&before, before_html).unwrap();
        std::fs::write(&after, after_html).unwrap();

        let mut renders = HashSet::new();
        let pair_args = args(json!({
            "pair": [
                {"path": before.to_string_lossy(), "label": "Before"},
                {"path": after.to_string_lossy(), "label": "After"},
            ],
            "title": "Annotations Overlay",
        }));
        let out = receipt(&pair_args, &mut renders, None).unwrap();
        assert_eq!(out["rendered"], true);
        assert_eq!(out["bytes"], before_html.len() + after_html.len());
        assert_eq!(out["pair"].as_array().unwrap().len(), 2);
        assert_eq!(out["pair"][0]["label"], "Before");
        assert_eq!(out["pair"][1]["label"], "After");
        assert!(out["pair"][0].get("html").is_none());

        let meta = shown(&pair_args, Some(&out)).unwrap();
        assert_eq!(meta["pair"].as_array().unwrap().len(), 2);
        assert_eq!(meta["pair"][0]["path"], before.to_string_lossy().as_ref());
        assert_eq!(meta["pair"][1]["label"], "After");

        assert!(
            receipt(&args(json!({"pair": [{"html": "<p>only one</p>"}]})), &mut renders, None)
                .is_err()
        );
        assert!(
            receipt(
                &args(json!({
                    "html": "<p>top</p>",
                    "pair": [{"html": "<p>a</p>"}, {"html": "<p>b</p>"}]
                })),
                &mut renders,
                None,
            )
            .is_err()
        );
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
