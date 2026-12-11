//! One top-level section of config.json, read alone. A whole [`Config::load`]
//! also finds every harness on PATH and in the cached ACP Registry (a `stat` per harness per PATH
//! entry) and joins every profile file: 0.4 to 0.7 s on a Mac with a long PATH (`sample` of the
//! daemon, 2026-12-02). A start or a send that needs one setting reads it here: a chat's agent
//! start read `session.cpuClass` through a whole load (`cpu_class.rs`), and every
//! `acpmux send` read `machineWake` through one (`cli/run/standard.rs`), each before any work.
//! Neither section comes from anything but the file, so the value is the one a whole load gives.

use crate::config::Config;
use serde::de::DeserializeOwned;
use std::collections::BTreeMap;
use std::path::Path;

impl Config {
    /// config.json's `key` section at `path`: the default when the file or the key is missing, none
    /// when the file does not read or the section does not parse.
    pub(crate) fn section_at<T: DeserializeOwned + Default>(path: &Path, key: &str) -> Option<T> {
        let bytes = match crate::state_read_cache::read(path) {
            Ok(bytes) => bytes,
            Err(e)
                if e.downcast_ref::<std::io::Error>()
                    .is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound) =>
            {
                return Some(T::default());
            }
            Err(_) => return None,
        };
        let text = std::str::from_utf8(&bytes).ok()?;
        let mut sections: BTreeMap<String, Box<serde_json::value::RawValue>> =
            serde_json::from_str(text).ok()?;
        match sections.remove(key) {
            None => Some(T::default()),
            Some(raw) => serde_json::from_str(raw.get()).ok(),
        }
    }

    /// [`Config::section_at`] of this home's config.json.
    pub(crate) fn section<T: DeserializeOwned + Default>(key: &str) -> Option<T> {
        Self::section_at(&Self::path(), key)
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "file_section_tests.rs"]
mod tests;
