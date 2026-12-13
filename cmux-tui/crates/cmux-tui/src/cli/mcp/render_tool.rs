//! `render`: a page the cmux NEXT chat draws live in the transcript.
//!
//! The tool reaches no owner. The chat reads the call's own input (`html` or
//! `path`, plus `title`) and draws it inline in the turn's reply when it can
//! run the page in a sandboxed frame of its own site that allows no connection;
//! otherwise it keeps the card fallback.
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
use std::path::Path;

use serde_json::{Map, Value, json};

pub(super) const NAME: &str = "render";
/// The largest page the tool takes, in UTF-8 bytes.
const MAX_HTML_BYTES: usize = 1 << 20;
/// The longest card heading, in characters.
const MAX_TITLE_CHARS: usize = 200;

pub(super) fn descriptor() -> Value {
    json!({
        "name": NAME,
        "title": "Show a page in the chat",
        "description": "Show an HTML page live in the cmux chat, inline in your reply: a chart, a diagram, a small interactive tool, or action buttons (such as opening a dev build or running a shell command). For a static diagram, chart or formula, a fence in your reply is lighter: the chat draws ```mermaid, ```vega-lite, ```chart (small JSON: type, data, x, y) and $...$ or $$...$$ KaTeX math itself. A deck goes to the slides tool, a document or plan to a .md file opened with open (cmux's Markdown page); the cmux-rich-output skill has the rest. Pass one complete, self-contained page in html, with a <title>. Interactive pages run offline in a sandboxed frame (inline scripts and styles; no remote fetches, frames, or forms). To add buttons that run a local shell command or open a URL/dev build (such as http://localhost:3000 or a local dev-build link), use declarative attributes <button data-cmux-run='...'> (optional data-cmux-cwd='...') or <button data-cmux-open='...'>, or call window.cmux.runCommand(cmd, { cwd }) / window.cmux.openUrl(url) inside a click handler; cmux always confirms the exact command or URL with the user natively before executing. To offer a follow-up the user can send, use <button data-cmux-draft='...'>: a click puts that text in an empty composer for the user to edit and send (it never replaces text the user typed). Design like a quiet native macOS app: the page draws inline in the reply with no frame or card around it and ships a complete light/dark base stylesheet, so never wrap the page in a rounded box, never paint an opaque background on html/body, and never repeat the title as an <h1>. Size the page by its content: never use 100vh, 100dvh or height: 100% on html, body or a full-page wrapper (the frame takes the page's height, so a viewport-height page grows without end); a page taller than about 2400px folds behind Expand, and one past 6000px opens in the side panel. For action cards, plain semantic HTML (<p class='muted'>...</p><div class='actions'><button class='primary' data-cmux-open='...'>...</button><button data-cmux-run='...'>...</button></div>) needs zero custom CSS. Never use gradients, glows, neon colors, emoji icons, hardcoded dark-navy/white hex backgrounds, or #fff text on --cmux-accent. Theme variables: colors --cmux-text, --cmux-muted, --cmux-bg, --cmux-card, --cmux-surface, --cmux-border, --cmux-accent, --cmux-primary, --cmux-primary-text, --cmux-control, --cmux-control-hover; status colors --cmux-ok, --cmux-warn, --cmux-danger and diff colors --cmux-added, --cmux-removed; fonts --cmux-font, --cmux-mono; sizes --cmux-size-caption, --cmux-size-detail, --cmux-size-body, --cmux-size-title, --cmux-size-heading; --cmux-radius; spacing --cmux-space-1, --cmux-space-2, --cmux-space-3, --cmux-space-4 (4, 8, 12, 16px). Rely on these instead of hardcoding colors, fonts or sizes. The page usually starts as soon as the chat draws it, with no Run step, so it must be safe to run unattended. The result's id names the page: pass it as id to replace that page (also to retry one that did not show): the new page draws where your new call is, and the earlier page is kept as a previous version.",
        "inputSchema": {
            "type": "object",
            "additionalProperties": false,
            "properties": {
                "html": {"type": "string", "minLength": 1, "description": "Inline self-contained HTML, at most 1 MiB of UTF-8. Omit when passing path."},
                "path": {"type": "string", "minLength": 1, "description": "Path to a local self-contained .html/.htm file (at most 1 MiB of UTF-8), absolute or relative to this chat's folder. File previews wait for Run. Omit when passing html."},
                "title": {"type": "string", "maxLength": MAX_TITLE_CHARS},
                "id": {"type": "string", "description": "The id an earlier render in this session returned: this page replaces it, drawn at this call. After the cmux server restarts (a resumed chat) an earlier id is refused; leave id out then."}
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
    let id = updated.clone().unwrap_or_else(|| {
        let own = render_id(html);
        renders.insert(own.clone());
        own
    });
    let message = if resolved_path.is_some() {
        "The file preview waits for Run in the chat. Pass this id to render to update the preview."
    } else if updated.is_some() {
        "This page replaces the page with this id in the chat; the earlier page stays a previous version in the side panel."
    } else {
        "The cmux chat shows this page in your reply. Pass this id to render to update the page in place."
    };
    let mut receipt = Map::new();
    receipt.insert("rendered".into(), json!(true));
    receipt.insert("id".into(), json!(id));
    receipt.insert("updated".into(), json!(updated.is_some()));
    receipt.insert("bytes".into(), json!(html.len()));
    receipt.insert("title".into(), json!(title));
    if let Some(path) = resolved_path {
        receipt.insert("path".into(), json!(path));
    }
    receipt.insert("message".into(), json!(message));
    Ok(Value::Object(receipt))
}

/// The card metadata `code_mode` records on a successful `render` call so the chat pane draws it
/// from the transcript (`renderCall.ts` `pickShownRender`).
pub(super) fn shown(arguments: &Map<String, Value>) -> Option<Value> {
    let mut out = Map::new();
    if let Some(html) =
        arguments.get("html").and_then(Value::as_str).filter(|s| !s.trim().is_empty())
    {
        out.insert("html".into(), json!(html));
    } else if let Some(path) =
        arguments.get("path").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
    {
        out.insert("path".into(), json!(path));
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
    }
    Some(Value::Object(out))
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
        let message = out.get("message").and_then(Value::as_str);
        assert!(message.is_some_and(|text| text.contains("waits for Run")));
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
        assert_eq!(updated.get("message").and_then(Value::as_str), message);

        // shown() preserves path metadata for code_mode transcript replay
        let meta = shown(&args(json!({"path": path_str, "title": "Live Card"}))).unwrap();
        assert_eq!(meta["path"], path_str);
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
}
