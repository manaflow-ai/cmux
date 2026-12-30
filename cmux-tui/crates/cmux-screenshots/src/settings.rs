//! The settings files tools keep their save folder in (Swift `ScreenshotSettingsFileFormat`).

/// A settings file's format.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SettingsFormat {
    /// `key=value` lines (Flameshot's `flameshot.ini`); sections are ignored.
    Ini,
    /// A JSON object (Kap's `config.json`).
    Json,
}

impl SettingsFormat {
    /// The format of a C ABI raw value (1 ini, 2 json).
    pub const fn from_raw(raw: u32) -> Option<Self> {
        match raw {
            1 => Some(Self::Ini),
            2 => Some(Self::Json),
            _ => None,
        }
    }

    /// The string value of `key` in `text`, or None when missing, empty (ini) or not a string (json).
    pub fn value(self, key: &str, text: &str) -> Option<String> {
        match self {
            Self::Ini => {
                if text.is_ascii() {
                    return ini_value_ascii(key, text);
                }
                text.split(is_newline)
                    .filter(|line| !line.is_empty())
                    .find_map(|line| {
                        // Swift's split drops empty pieces: "=x" has no key, "k=" no value.
                        let line = line.trim_start_matches('=');
                        let (name, value) = line.split_once('=')?;
                        if value.is_empty() || name.trim_matches(is_space) != key {
                            return None;
                        }
                        Some(value.trim_matches(is_space))
                    })
                    .filter(|value| !value.is_empty())
                    .map(str::to_owned)
            }
            Self::Json => crate::json_wire::json_object_string_field(text, key),
        }
    }
}

fn trim_ascii_hws(s: &str) -> &str {
    let bytes = s.as_bytes();
    let mut start = 0;
    let mut end = bytes.len();
    while start < end && matches!(bytes.get(start), Some(b' ' | b'\t')) {
        start = start.saturating_add(1);
    }
    while let Some(prev) = end.checked_sub(1) {
        if prev >= start && matches!(bytes.get(prev), Some(b' ' | b'\t')) {
            end = prev;
        } else {
            break;
        }
    }
    s.get(start..end).unwrap_or("")
}

fn ini_value_ascii(key: &str, text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let start = i;
        while i < bytes.len() && !matches!(bytes.get(i), Some(b'\n' | b'\r' | 0x0B | 0x0C)) {
            i = i.saturating_add(1);
        }
        let line = text.get(start..i).unwrap_or("");
        i = i.saturating_add(1);
        if line.is_empty() {
            continue;
        }
        let line = line.trim_start_matches('=');
        let Some((name, value)) = line.split_once('=') else { continue };
        if value.is_empty() || trim_ascii_hws(name) != key {
            continue;
        }
        let trimmed = trim_ascii_hws(value);
        return (!trimmed.is_empty()).then(|| trimmed.to_owned());
    }
    None
}

/// Swift's `Character.isNewline`.
fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// Foundation's `.whitespaces`: tab and the space separators.
fn is_space(c: char) -> bool {
    c == '\t' || (c.is_whitespace() && !is_newline(c))
}

#[cfg(test)]
#[path = "settings_tests.rs"]
mod tests;
