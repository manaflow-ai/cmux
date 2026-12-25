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
use serde_json::{Map, Value, json};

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
    let base = file.parent().map(Path::to_path_buf).unwrap_or_default();
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else { continue };
        let (key, value) = (key.trim().to_owned(), unquote(value.trim()).to_owned());
        if key == "config-file" {
            let path = value.strip_prefix('?').unwrap_or(&value);
            let path = PathBuf::from(path);
            let path = if path.is_absolute() { path } else { base.join(path) };
            read_file(&path, depth + 1, seen, out);
        } else {
            out.push((key, value));
        }
    }
}

fn unquote(value: &str) -> &str {
    value.strip_prefix('"').and_then(|rest| rest.strip_suffix('"')).unwrap_or(value)
}

/// The cmux settings `lines` map to; the last line of a key wins.
pub fn map(lines: &[(String, String)]) -> Vec<Mapped> {
    let mut by_setting: Vec<Mapped> = Vec::new();
    let mut put = |setting: &str, value: Value, key: &str, raw: &str| {
        by_setting.retain(|mapped| mapped.setting != setting);
        by_setting.push(Mapped { setting: setting.into(), value, from: format!("{key} = {raw}") });
    };
    for (key, raw) in lines {
        match key.as_str() {
            "font-family" if !raw.is_empty() => put("terminal.fontFamily", json!(raw), key, raw),
            "font-size" => {
                if let Ok(size) = raw.parse::<f64>()
                    && (4.0..=96.0).contains(&size)
                {
                    put("terminal.fontSize", number(size), key, raw);
                }
            }
            // A plain theme name; `light:A,dark:B` pairs have no single cmux value.
            "theme" if !raw.is_empty() && !raw.contains(':') && !raw.contains(',') => {
                put("appearance.theme", json!(raw), key, raw);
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
                    put("terminal.cursorStyle", json!(style), key, raw);
                }
            }
            "cursor-style-blink" => match raw.as_str() {
                "true" => put("terminal.cursorBlink", json!("on"), key, raw),
                "false" => put("terminal.cursorBlink", json!("off"), key, raw),
                _ => {}
            },
            "background-opacity" => {
                if let Ok(opacity) = raw.parse::<f64>()
                    && (0.0..=1.0).contains(&opacity)
                {
                    put("appearance.surfaces.terminal.opacity", number(opacity), key, raw);
                }
            }
            _ => {}
        }
    }
    by_setting
}

fn number(value: f64) -> Value {
    if value.fract() == 0.0 && value.abs() < 1e15 {
        // Whole numbers as integers, as the settings file writes them.
        json!(value as i64)
    } else {
        json!(value)
    }
}

/// The mapped settings as `key -> value`.
pub fn wanted(mapped: &[Mapped]) -> Map<String, Value> {
    mapped.iter().map(|mapped| (mapped.setting.clone(), mapped.value.clone())).collect()
}

#[cfg(test)]
#[path = "ghostty_tests.rs"]
mod tests;
