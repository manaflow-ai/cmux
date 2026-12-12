//! What the `ip_*` tools (`iphone_tools.rs`) return about a screen: the screenshot file the app
//! saved as an MCP image one pixel per point, and an accessibility tree as an outline.

use cmux_json::JsonSet as _;
use serde_json::{Value, json};

pub(super) fn format_number(number: f64) -> String {
    if number.fract() == 0.0 && number.abs() < 1e15 {
        format!("{}", number as i64)
    } else {
        format!("{number}")
    }
}

/// The answer's fields (`action.run`'s `result`).
pub(super) fn result_of(value: Value) -> Value {
    match value {
        Value::Object(mut fields) => match fields.remove("result") {
            Some(result) if result.is_object() => result,
            _ => Value::Object(fields),
        },
        other => other,
    }
}

/// A field the app sends as JSON text (`devices`, `tree`), as JSON.
pub(super) fn parsed(result: &mut Value, field: &str) {
    if let Some(text) = result.get(field).and_then(Value::as_str)
        && let Ok(value) = serde_json::from_str::<Value>(text)
    {
        result.set(field, value);
    }
}

/// Points per image pixel of a phone screenshot `w` x `h` pixels: the app's `scale` when it
/// says, else the iPhone's (2x below 900 px on the short side, 3x up to 1400, iPads 2x).
fn screen_scale(result: &Value, w: u32, h: u32) -> f64 {
    if let Some(scale) = result.get("scale").and_then(Value::as_f64).filter(|s| *s >= 1.0) {
        return scale;
    }
    let short = w.min(h);
    if short > 900 && short <= 1400 { 3.0 } else { 2.0 }
}

/// A text block and an image block, with no structured content: `cmux_exec` moves the image to
/// a placeholder (code_mode `script_answer`), as it does a Computer Use screenshot.
pub(super) fn with_image(value: &Value, image: Option<Value>) -> Value {
    let mut content = vec![json!({"type": "text", "text": value.to_string()})];
    content.extend(image);
    json!({"content": content, "isError": false})
}

/// The screenshot file the app saved, as an MCP image (PNG): one pixel per point unless `full`.
/// `None` and a note when it cannot be read here (a server on another machine than the app).
pub(super) fn image_of(result: &mut Value, full: bool) -> Option<Value> {
    use base64::Engine as _;
    let path = result.get("path").and_then(Value::as_str)?.to_owned();
    let bytes = match std::fs::read(&path) {
        Ok(bytes) => bytes,
        Err(_) => {
            result.set("note", json!("the screenshot is saved on the Mac running cmux at path"));
            return None;
        }
    };
    let (w, h) = png_size(&bytes).unwrap_or((0, 0));
    let (data, out_w, out_h) = if full || w == 0 {
        (bytes, w, h)
    } else {
        let scale = screen_scale(result, w, h);
        let edge = (f64::from(w.max(h)) / scale).round() as u32;
        match acpmux::model_copies::downscale_unmarked(std::io::Cursor::new(&bytes), edge.max(1)) {
            Some((scaled, out_w, out_h)) => (scaled, out_w, out_h),
            None => (bytes, w, h),
        }
    };
    if out_w > 0 {
        result.set("width", json!(out_w));
        result.set("height", json!(out_h));
        result.set("pixels", json!({"width": w, "height": h}));
    }
    Some(json!({
        "type": "image",
        "data": base64::engine::general_purpose::STANDARD.encode(&data),
        "mimeType": "image/png",
    }))
}

fn png_size(bytes: &[u8]) -> Option<(u32, u32)> {
    let reader = png::Decoder::new(std::io::Cursor::new(bytes)).read_info().ok()?;
    Some((reader.info().width, reader.info().height))
}

/// The tree as one line per element: `- [id] Role "label" = value (x,y wxh)`, indented by depth.
pub(super) fn outline(tree: &Value) -> String {
    fn walk(element: &Value, depth: usize, out: &mut String, lines: &mut usize) {
        if *lines >= 2000 || depth > 64 {
            return;
        }
        *lines += 1;
        let field = |name: &str| element.get(name).and_then(Value::as_str).unwrap_or_default();
        out.push_str(&"  ".repeat(depth));
        out.push_str("- ");
        let id = element.get("id").map(|id| match id {
            Value::String(id) => id.clone(),
            other => other.to_string(),
        });
        if let Some(id) = id.filter(|id| !id.is_empty()) {
            out.push_str(&format!("[{id}] "));
        }
        out.push_str(field("role"));
        if !field("label").is_empty() {
            out.push_str(&format!(" {:?}", field("label")));
        }
        if !field("identifier").is_empty() {
            out.push_str(&format!(" #{}", field("identifier")));
        }
        if !field("value").is_empty() {
            out.push_str(&format!(" = {:?}", field("value")));
        }
        let frame = &element["frame"];
        if let (Some(x), Some(y), Some(w), Some(h)) = (
            frame["x"].as_f64(),
            frame["y"].as_f64(),
            frame["width"].as_f64(),
            frame["height"].as_f64(),
        ) {
            out.push_str(&format!(
                " ({},{} {}x{})",
                format_number(x.round()),
                format_number(y.round()),
                format_number(w.round()),
                format_number(h.round())
            ));
        }
        out.push('\n');
        for child in element["children"].as_array().into_iter().flatten() {
            walk(child, depth + 1, out, lines);
        }
    }
    let mut out = String::new();
    let mut lines = 0;
    walk(tree, 0, &mut out, &mut lines);
    out
}
