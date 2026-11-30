//! What a web page's glass gets of the wallpaper behind it:
//! CmuxNextDesign/GlassLens/GlassBackdropPayload.swift (`changes`, `script`). `css` stays with
//! the web theme's colour writer.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Number, Value};

/// The wallpaper's rect in page points (Swift `GlassBackdropRect`).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GlassBackdropRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// One state of the page's backdrop (Swift `GlassBackdropPayload`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GlassBackdropPayload {
    #[serde(default)]
    pub key: Option<String>,
    #[serde(default)]
    pub rect: Option<GlassBackdropRect>,
    pub blur: f64,
    pub tint: String,
}

impl Default for GlassBackdropPayload {
    /// `none` (GlassBackdropPayload.swift:26).
    fn default() -> Self {
        GlassBackdropPayload { key: None, rect: None, blur: 0.0, tint: "transparent".into() }
    }
}

/// A double as `JSONSerialization` writes it: whole numbers without a fraction. A non-finite
/// one (which Swift's `isValidJSONObject` refuses, so no script goes) writes null.
fn number(value: f64) -> Value {
    if value.is_finite() && value.fract() == 0.0 && value.abs() < 9.0e15 {
        Value::Number(Number::from(value as i64))
    } else {
        Number::from_f64(value).map_or(Value::Null, Value::Number)
    }
}

impl GlassBackdropPayload {
    /// `changes(since:image:)` (GlassBackdropPayload.swift:30-40): the fields that differ from
    /// what the page has, all of them when it has none; none when nothing moved.
    pub fn changes(
        &self,
        sent: Option<&GlassBackdropPayload>,
        image: Option<&str>,
    ) -> Option<Map<String, Value>> {
        let mut fields = Map::new();
        if sent.is_none_or(|s| s.key != self.key) {
            fields.insert("key".into(), self.key.clone().map_or(Value::Null, Value::String));
            let image = self.key.as_ref().and(image);
            fields.insert(
                "image".into(),
                image.map_or(Value::Null, |i| Value::String(i.to_string())),
            );
        }
        if sent.is_none_or(|s| s.rect != self.rect) {
            let rect = self.rect.map_or(Value::Null, |r| {
                let mut m = Map::new();
                m.insert("x".into(), number(r.x));
                m.insert("y".into(), number(r.y));
                m.insert("width".into(), number(r.width));
                m.insert("height".into(), number(r.height));
                Value::Object(m)
            });
            fields.insert("rect".into(), rect);
        }
        if sent.is_none_or(|s| s.blur != self.blur) {
            fields.insert("blur".into(), number(self.blur));
        }
        if sent.is_none_or(|s| s.tint != self.tint) {
            fields.insert("tint".into(), Value::String(self.tint.clone()));
        }
        (!fields.is_empty()).then_some(fields)
    }

    /// `script(_:)` (GlassBackdropPayload.swift:43-48): the page call carrying `fields`; slashes
    /// stay unescaped, as `.withoutEscapingSlashes` writes them. Keys are in name order.
    pub fn script(fields: &Map<String, Value>) -> String {
        let json = Value::Object(fields.clone()).to_string();
        format!(
            "window.cmuxTheme && window.cmuxTheme.backdrop && window.cmuxTheme.backdrop({json});"
        )
    }
}
