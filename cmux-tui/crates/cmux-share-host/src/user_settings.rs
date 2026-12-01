//! The cmux settings file, read only (the app's settings owner writes it): what the share host
//! reads of it (`labs.machineJoin`, `devices.allowControlFromMyDevices`). Moved from acpmux's
//! `user_settings`.

use cmux_config::{jsonc, location};
use serde_json::Value;
use std::ffi::OsString;
use std::path::PathBuf;

/// What the settings file holds now.
pub enum Settings {
    /// No settings file: every key has its default.
    Missing,
    /// The file, parsed.
    Parsed(Value),
    /// A file that exists but cannot be read or parsed: a key whose default
    /// widens what runs without asking must not take that default. Why, for a log.
    Unreadable(#[allow(dead_code, reason = "why the file is unreadable, kept for a log")] String),
}

/// The path for an environment and a home lookup. With no home at all the
/// settings file stays relative to the working directory, as before.
fn path_from(
    var: impl Fn(&str) -> Option<OsString>,
    home_dir: impl Fn() -> Option<PathBuf>,
) -> PathBuf {
    let env = |name: &str| match name {
        "HOME" => Some(var("HOME").or_else(|| home_dir().map(OsString::from)).unwrap_or_default()),
        _ => var(name),
    };
    location::config_path_from(env)
}

/// The settings file as it is now.
pub fn read() -> Settings {
    let path = resolved_path();
    match std::fs::read_to_string(&path) {
        Ok(text) => match document(&text) {
            Some(doc) => Settings::Parsed(doc),
            None => Settings::Unreadable(format!("{}: not valid JSONC", path.display())),
        },
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Settings::Missing,
        Err(error) => Settings::Unreadable(format!("{}: {error}", path.display())),
    }
}

/// The NEXT settings file passed to a server that cmux starts.
pub fn resolved_path() -> PathBuf {
    path_from(|name| std::env::var_os(name).filter(|v| !v.is_empty()), dirs::home_dir)
}

/// The settings document (JSONC: `//` and `/* */` comments, trailing
/// commas and a BOM, as the app's settings owner reads it), or `None` when
/// it does not parse.
pub fn document(text: &str) -> Option<Value> {
    serde_json::from_str::<Value>(&jsonc::strip(text).ok()?).ok()
}

/// The value at a dotted settings key (`agents.defaultPermissionMode`), in
/// either form the settings owner writes: nested objects or one flat key.
pub fn value(doc: &Value, key: &str) -> Option<Value> {
    if let Some(v) = doc.get(key) {
        return Some(v.clone());
    }
    let pointer = format!("/{}", key.replace('.', "/"));
    doc.pointer(&pointer).cloned()
}
