//! Ghostty's own config, mapped onto the cmux settings it has an equivalent
//! for. The terminal already reads Ghostty's files; these are the values
//! cmux's own settings would otherwise override (the font, the theme, the
//! cursor, the window's opacity).
//!
//! Files, first found: `$XDG_CONFIG_HOME/ghostty/config[.ghostty]`, else
//! `~/.config/ghostty/config[.ghostty]`, then
//! `~/Library/Application Support/com.mitchellh.ghostty/config[.ghostty]`;
//! `config-file = [?]path` includes are followed (relative to the including
//! file, at most 8 deep, each file once). Later lines win, as in Ghostty.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use serde::Serialize;
use serde_json::{Map, Value};

/// One mapped setting and the Ghostty line it came from.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Mapped {
    /// The cmux setting key (`terminal.fontSize`).
    pub setting: String,
    pub value: Value,
    /// `font-size = 14`.
    pub from: String,
}

/// The Ghostty config files of this Mac, in load order.
pub fn sources(user_home: &Path, xdg_config_home: Option<&Path>) -> Vec<PathBuf> {
    let xdg = xdg_config_home.map(Path::to_path_buf).unwrap_or_else(|| user_home.join(".config"));
    let mut found = Vec::new();
    for dir in [
        xdg.join("ghostty"),
        user_home.join("Library").join("Application Support").join("com.mitchellh.ghostty"),
    ] {
        for name in ["config", "config.ghostty"] {
            let file = dir.join(name);
            if file.is_file() && !found.contains(&file) {
                found.push(file);
            }
        }
    }
    found
}

/// Every `key = value` line of `files` and their includes, in order.
pub fn read_lines(files: &[PathBuf]) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let mut seen = BTreeSet::new();
    for file in files {
        read_file(file, 0, &mut seen, &mut out);
    }
    out
}

fn read_file(
    file: &Path,
    depth: usize,
    seen: &mut BTreeSet<PathBuf>,
    out: &mut Vec<(String, String)>,
) {
    if depth > 8 || !seen.insert(file.to_path_buf()) {
        return;
    }
    let Ok(text) = std::fs::read_to_string(file) else { return };
    let base = file.parent();
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((raw_key, raw_value)) = line.split_once('=') else { continue };
        let key = raw_key.trim();
        let value = unquote(raw_value.trim());
        if key == "config-file" {
            let include = Path::new(value.strip_prefix('?').unwrap_or(value));
            let resolved = if include.is_absolute() {
                include.to_path_buf()
            } else if let Some(parent) = base {
                parent.join(include)
            } else {
                include.to_path_buf()
            };
            read_file(&resolved, depth.saturating_add(1), seen, out);
        } else {
            out.push((key.to_owned(), value.to_owned()));
        }
    }
}

fn unquote(value: &str) -> &str {
    value.strip_prefix('"').and_then(|rest| rest.strip_suffix('"')).unwrap_or(value)
}

const SETTING_KEYS: [&str; 6] = [
    "terminal.fontFamily",
    "terminal.fontSize",
    "appearance.theme",
    "terminal.cursorStyle",
    "terminal.cursorBlink",
    "appearance.surfaces.terminal.opacity",
];

enum PendingValue<'a> {
    Str(&'a str),
    Float(f64),
}

impl PendingValue<'_> {
    fn into_value(self) -> Value {
        match self {
            Self::Str(s) => Value::String(s.to_owned()),
            Self::Float(n) => number(n),
        }
    }
}

/// The cmux settings `lines` map to; the last line of a key wins.
pub fn map(lines: &[(String, String)]) -> Vec<Mapped> {
    let mut slots: [Option<(usize, PendingValue<'_>)>; 6] = [None, None, None, None, None, None];
    for (idx, (key, raw)) in lines.iter().enumerate() {
        match key.as_str() {
            "font-family" if !raw.is_empty() => {
                slots[0] = Some((idx, PendingValue::Str(raw.as_str())));
            }
            "font-size" => {
                if let Ok(size) = raw.parse::<f64>()
                    && (4.0..=96.0).contains(&size)
                {
                    slots[1] = Some((idx, PendingValue::Float(size)));
                }
            }
            // A plain theme name; `light:A,dark:B` pairs have no single cmux value.
            "theme" if !raw.is_empty() && !raw.contains(':') && !raw.contains(',') => {
                slots[2] = Some((idx, PendingValue::Str(raw.as_str())));
            }
            "cursor-style" => {
                let style = match raw.as_str() {
                    "block" => Some("block"),
                    "bar" => Some("bar"),
                    "underline" => Some("underline"),
                    "block_hollow" => Some("block_hollow"),
                    _ => None,
                };
                if let Some(style) = style {
                    slots[3] = Some((idx, PendingValue::Str(style)));
                }
            }
            "cursor-style-blink" => match raw.as_str() {
                "true" => slots[4] = Some((idx, PendingValue::Str("on"))),
                "false" => slots[4] = Some((idx, PendingValue::Str("off"))),
                _ => {}
            },
            "background-opacity" => {
                if let Ok(opacity) = raw.parse::<f64>()
                    && (0.0..=1.0).contains(&opacity)
                {
                    slots[5] = Some((idx, PendingValue::Float(opacity)));
                }
            }
            _ => {}
        }
    }

    let mut winners: Vec<(usize, usize, PendingValue<'_>)> = Vec::with_capacity(6);
    for (slot_idx, entry) in slots.into_iter().enumerate() {
        if let Some((line_idx, value)) = entry {
            winners.push((line_idx, slot_idx, value));
        }
    }
    winners.sort_unstable_by_key(|(line_idx, _, _)| *line_idx);

    let mut out = Vec::with_capacity(winners.len());
    for (line_idx, slot_idx, pending) in winners {
        let Some(setting) = SETTING_KEYS.get(slot_idx).copied() else { continue };
        let Some((key, raw)) = lines.get(line_idx) else { continue };
        let mut from = String::with_capacity(key.len().saturating_add(raw.len()).saturating_add(3));
        from.push_str(key);
        from.push_str(" = ");
        from.push_str(raw);
        out.push(Mapped { setting: setting.to_owned(), value: pending.into_value(), from });
    }
    out
}

fn number(value: f64) -> Value {
    if value.fract() == 0.0 && value.abs() < 1e15 {
        // Whole numbers as integers, as the settings file writes them.
        #[allow(
            clippy::cast_possible_truncation,
            reason = "checked integral and |value| < 1e15, well within i64 range"
        )]
        Value::from(value as i64)
    } else {
        serde_json::Number::from_f64(value).map_or(Value::Null, Value::Number)
    }
}

/// The mapped settings as `key -> value`.
pub fn wanted(mapped: &[Mapped]) -> Map<String, Value> {
    mapped.iter().map(|mapped| (mapped.setting.clone(), mapped.value.clone())).collect()
}

#[cfg(test)]
#[path = "ghostty_tests.rs"]
mod tests;
