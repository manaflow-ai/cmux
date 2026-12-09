//! `render`: a page the cmux NEXT chat draws live in the transcript.
//!
//! The tool reaches no owner. The chat reads the call's own input (`html`,
//! `title`) and draws it inline in the turn's reply, running, in a
//! sandboxed frame of its own site that allows no connection
//! (webviews/src/agent-session/acpmux/conversation/renderCall.ts). The
//! result is the receipt, so the agent needs no screenshot to know what the
//! chat shows. A client other than the cmux chat shows a plain tool call.
//!
//! The receipt names the page by an id the chat derives from the call's own
//! input as well (`renderId` in renderCall.ts): FNV-1a over the page's UTF-8
//! bytes and its length. A later render that passes that `id` updates the
//! same card in place (cx-ncc.94); this process refuses an id it did not
//! return, so a resumed agent whose server restarted draws a new card.

use std::collections::HashSet;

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
            "required": ["html"],
            "properties": {
                "html": {"type": "string", "minLength": 1, "description": "At most 1 MiB of UTF-8."},
                "title": {"type": "string", "maxLength": MAX_TITLE_CHARS},
                "id": {"type": "string", "description": "The id an earlier render in this session returned: this page replaces it, drawn at this call. After the cmux server restarts (a resumed chat) an earlier id is refused; leave id out then."}
            }
        },
        "annotations": {"readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false},
    })
}

/// The page payload attached to a code-mode `cmux_exec` call log entry (`shown`) so the chat
/// transcript can draw the render card above the turn's answer even when `render` ran inside
/// `cmux_exec` rather than as a top-level MCP tool (matching `acpmux_wrap_up`'s `shown` box).
pub(super) fn shown(arguments: &Map<String, Value>) -> Option<Value> {
    let html = arguments
        .get("html")
        .and_then(Value::as_str)
        .filter(|html| !html.trim().is_empty() && html.len() <= MAX_HTML_BYTES)?;
    let mut map = Map::new();
    map.insert("html".into(), json!(html));
    if let Some(title) = arguments
        .get("title")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|title| !title.is_empty() && title.chars().count() <= MAX_TITLE_CHARS)
    {
        map.insert("title".into(), json!(title));
    }
    if let Some(id) = arguments.get("id").and_then(Value::as_str).filter(|id| !id.is_empty()) {
        map.insert("id".into(), json!(id));
    }
    Some(Value::Object(map))
}

/// The receipt for a page the chat can show, or why it cannot.
/// `renders` holds the ids this server returned; the page's own id joins it.
pub(super) fn receipt(
    arguments: &Map<String, Value>,
    renders: &mut HashSet<String>,
) -> Result<Value, String> {
    if let Some(name) =
        arguments.keys().find(|name| !matches!(name.as_str(), "html" | "title" | "id"))
    {
        return Err(format!("render has no argument {name:?}"));
    }
    let html = arguments
        .get("html")
        .and_then(Value::as_str)
        .filter(|html| !html.trim().is_empty())
        .ok_or("render needs html: a non-empty HTML page")?;
    if html.len() > MAX_HTML_BYTES {
        return Err(format!("render html is larger than {} KiB", MAX_HTML_BYTES >> 10));
    }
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
    let message = if updated.is_some() {
        "The cmux chat shows this page inline in your reply, running, in place of the page with this id; the earlier page stays a previous version in the side panel."
    } else {
        "The cmux chat shows this page inline in your reply, running. Pass this id to render to update the page in place."
    };
    Ok(json!({
        "rendered": true,
        "id": id,
        "updated": updated.is_some(),
        "bytes": html.len(),
        "title": title,
        "message": message,
    }))
}

/// A page's id: `r`, FNV-1a 32 of its UTF-8 bytes (8 hex digits), then its byte length in hex.
/// The chat computes the same id from the call's input (renderCall.ts `renderId`).
fn render_id(html: &str) -> String {
    let hash = html
        .bytes()
        .fold(0x811c_9dc5_u32, |hash, byte| (hash ^ u32::from(byte)).wrapping_mul(0x0100_0193));
    format!("r{hash:08x}{:x}", html.len())
}
