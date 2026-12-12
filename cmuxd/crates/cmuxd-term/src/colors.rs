//! Backend-agnostic terminal color defaults, PTY overrides, and v12 wire serialization.
//!
//! Keeps `ghostty-vt` types strictly isolated inside `cmuxd-term` while matching
//! `cmux-tui-core/src/server/terminal_colors.rs` and `surface/options.rs` bit-for-bit.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

/// 24-bit sRGB color.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Rgb {
    pub r: u8,
    pub g: u8,
    pub b: u8,
}

impl Rgb {
    pub const fn new(r: u8, g: u8, b: u8) -> Self {
        Self { r, g, b }
    }

    pub fn to_hex(self) -> String {
        format!("#{:02x}{:02x}{:02x}", self.r, self.g, self.b)
    }

    pub fn parse_hex(raw: &str) -> Result<Self, String> {
        let hex = raw
            .strip_prefix('#')
            .ok_or_else(|| format!("color must start with '#': {raw:?}"))?;
        if hex.len() != 6 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(format!("invalid #rrggbb color: {raw:?}"));
        }
        let r = u8::from_str_radix(&hex[0..2], 16).map_err(|e| e.to_string())?;
        let g = u8::from_str_radix(&hex[2..4], 16).map_err(|e| e.to_string())?;
        let b = u8::from_str_radix(&hex[4..6], 16).map_err(|e| e.to_string())?;
        Ok(Self { r, g, b })
    }
}

/// Cursor geometry exposed on the wire (`"block" | "underline" | "bar"`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CursorStyle {
    Block,
    Underline,
    Bar,
}

impl CursorStyle {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Block => "block",
            Self::Underline => "underline",
            Self::Bar => "bar",
        }
    }

    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw {
            "block" => Ok(Self::Block),
            "underline" => Ok(Self::Underline),
            "bar" => Ok(Self::Bar),
            other => Err(format!("invalid cursor_style {other:?}")),
        }
    }
}

/// Shared embedder default colors configured via `set-default-colors`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DefaultColors {
    pub fg: Option<Rgb>,
    pub bg: Option<Rgb>,
    pub cursor: Option<Rgb>,
    pub selection_bg: Option<Rgb>,
    pub selection_fg: Option<Rgb>,
    pub cursor_style: Option<CursorStyle>,
    pub cursor_blink: Option<bool>,
    pub palette: [Option<Rgb>; 256],
}

impl Default for DefaultColors {
    fn default() -> Self {
        Self {
            fg: None,
            bg: None,
            cursor: None,
            selection_bg: None,
            selection_fg: None,
            cursor_style: None,
            cursor_blink: None,
            palette: [None; 256],
        }
    }
}

impl DefaultColors {
    /// Apply a `set-default-colors` JSON request (`complete: true` resets omitted fields).
    pub fn apply_v12_update(&mut self, msg: &Value) -> Result<(), String> {
        let complete = msg
            .get("complete")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let mut next = if complete { Self::default() } else { *self };

        if let Some(v) = msg.get("fg") {
            next.fg = parse_optional_rgb(v)?;
        }
        if let Some(v) = msg.get("bg") {
            next.bg = parse_optional_rgb(v)?;
        }
        if let Some(v) = msg.get("cursor") {
            next.cursor = parse_optional_rgb(v)?;
        }
        if let Some(v) = msg.get("selection_bg") {
            next.selection_bg = parse_optional_rgb(v)?;
        }
        if let Some(v) = msg.get("selection_fg") {
            next.selection_fg = parse_optional_rgb(v)?;
        }
        if let Some(v) = msg.get("cursor_style") {
            next.cursor_style = match v {
                Value::Null => None,
                Value::String(s) => Some(CursorStyle::parse(s)?),
                _ => return Err("cursor_style must be string or null".into()),
            };
        }
        if let Some(v) = msg.get("cursor_blink") {
            next.cursor_blink = match v {
                Value::Null => None,
                Value::Bool(b) => Some(*b),
                _ => return Err("cursor_blink must be bool or null".into()),
            };
        }
        if let Some(pal) = msg.get("palette").and_then(Value::as_object) {
            for (k, v) in pal {
                let idx: usize = k
                    .parse()
                    .map_err(|_| format!("invalid palette index {k:?}"))?;
                if idx >= 256 {
                    return Err(format!("palette index out of range: {idx}"));
                }
                next.palette[idx] = parse_optional_rgb(v)?;
            }
        }
        *self = next;
        Ok(())
    }
}

fn parse_optional_rgb(v: &Value) -> Result<Option<Rgb>, String> {
    match v {
        Value::Null => Ok(None),
        Value::String(s) => Ok(Some(Rgb::parse_hex(s)?)),
        _ => Err("color value must be #rrggbb string or null".into()),
    }
}

/// Effective colors + sparse PTY-authored overrides exposed to attached terminal viewers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TerminalColors {
    pub fg: Option<Rgb>,
    pub bg: Option<Rgb>,
    pub cursor: Option<Rgb>,
    pub fg_override: Option<Rgb>,
    pub bg_override: Option<Rgb>,
    pub cursor_override: Option<Rgb>,
    pub selection_bg: Option<Rgb>,
    pub selection_fg: Option<Rgb>,
    pub cursor_style: Option<CursorStyle>,
    pub cursor_blink: Option<bool>,
    /// Sparse palette containing ONLY entries actively authored by the PTY via OSC 4.
    pub palette: [Option<Rgb>; 256],
}

impl Default for TerminalColors {
    fn default() -> Self {
        Self {
            fg: None,
            bg: None,
            cursor: None,
            fg_override: None,
            bg_override: None,
            cursor_override: None,
            selection_bg: None,
            selection_fg: None,
            cursor_style: None,
            cursor_blink: None,
            palette: [None; 256],
        }
    }
}

impl TerminalColors {
    /// Strip cursor style/blink for non-forced live palette updates so palette OSCs
    /// never clobber the attached frontend's cursor state.
    pub fn without_cursor(mut self) -> Self {
        self.cursor_style = None;
        self.cursor_blink = None;
        self
    }

    /// Serialize to exact v12 wire JSON (`terminal_colors.rs`).
    pub fn to_v12_json(&self, include_overrides: bool) -> Value {
        let mut palette = Map::new();
        for (idx, color) in self.palette.iter().enumerate() {
            if let Some(rgb) = color {
                palette.insert(idx.to_string(), Value::String(rgb.to_hex()));
            }
        }
        let mut obj = json!({
            "fg": self.fg.map(Rgb::to_hex),
            "bg": self.bg.map(Rgb::to_hex),
            "cursor": self.cursor.map(Rgb::to_hex),
            "selection_bg": self.selection_bg.map(Rgb::to_hex),
            "selection_fg": self.selection_fg.map(Rgb::to_hex),
            "palette": palette,
            "cursor_style": self.cursor_style.map(CursorStyle::as_str),
            "cursor_blink": self.cursor_blink,
        });
        if include_overrides && let Some(map) = obj.as_object_mut() {
            map.insert(
                "overrides".into(),
                json!({
                    "fg": self.fg_override.map(Rgb::to_hex),
                    "bg": self.bg_override.map(Rgb::to_hex),
                    "cursor": self.cursor_override.map(Rgb::to_hex),
                }),
            );
        }
        obj
    }
}
