//! The cmux settings file, read only (the app's settings owner writes it):
//! `CMUX_NEXT_CONFIG_FILE`, else `~/.config/cmux/cmux-next.json` (in
//! `~/.config/cmux-next/` on macOS): `cmux_config::location`'s `config_path`,
//! read with `cmux_config::jsonc`, the settings owner's own reader. Classic is
//! imported by the app only after the person consents. Read at each use,
//! so a settings change applies to the next new chat.
//!
//! [`read_for`] is what a chat started in a folder reads: the user's file with the folder's
//! project layer over it (`<project>/.cmux/cmux-next.json`, `cmux_config::project`), only when
//! that project folder is trusted, only for the per-project keys, and never over a value MDM
//! forces. A key a chat reads at its start reads it through `read_for(cwd)`, and joins
//! `cmux_config::project::PROJECT_KEYS`.

use cmux_config::{jsonc, location};
use serde_json::Value;
use std::ffi::OsString;
use std::path::{Path, PathBuf};

/// The override the app and tests set.
pub use cmux_config::CONFIG_OVERRIDE;

/// What the settings file holds now.
pub enum Settings {
    /// No settings file: every key has its default.
    Missing,
    /// The file, parsed.
    Parsed(Value),
    /// A file that exists but cannot be read or parsed: a key whose default
    /// widens what runs without asking must not take that default.
    Unreadable(String),
}

impl Settings {
    /// A missing file uses every key's default. An unreadable file may contain explicit opt-outs.
    pub(crate) fn into_document_or_default(self) -> Option<Value> {
        match self {
            Self::Missing => Some(Value::Object(Default::default())),
            Self::Parsed(doc) => Some(doc),
            Self::Unreadable(_) => None,
        }
    }
}

/// The single NEXT settings file `read` looks at. The settings watcher
/// (`hub/settings_watch.rs`) watches it.
pub fn paths() -> Vec<PathBuf> {
    location::migrate_legacy_once();
    vec![resolved_path()]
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

/// The settings file as it is now: parsed again only when its file changed ([`Parsed`]).
pub fn read() -> Settings {
    let path = resolved_path();
    let stamp = match std::fs::metadata(&path) {
        Ok(meta) => Stamp::of(&meta),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Settings::Missing,
        Err(error) => return Settings::Unreadable(format!("{}: {error}", path.display())),
    };
    if let Some(doc) = PARSED.lock().unwrap_or_else(|e| e.into_inner()).get(&path, stamp) {
        return Settings::Parsed(doc);
    }
    let text = match std::fs::read_to_string(&path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Settings::Missing,
        Err(error) => return Settings::Unreadable(format!("{}: {error}", path.display())),
    };
    PARSES.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let Some(doc) = document(&text) else {
        return Settings::Unreadable(format!("{}: not valid JSONC", path.display()));
    };
    PARSED.lock().unwrap_or_else(|e| e.into_inner()).put(path, stamp, &doc);
    Settings::Parsed(doc)
}

/// The settings file's last parse, kept while the file is unchanged. Every reader reads it at each
/// use (a chat's start, its launch env): the usage pass alone read and parsed it six times per chat
/// on each pass, most of a core on a daemon with 646 chats (NIGHTLY 4619889819901, 2026-11-28).
static PARSED: std::sync::Mutex<Parsed> = std::sync::Mutex::new(Parsed(None));

/// Parses of the settings file, for tests.
pub(crate) static PARSES: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// The file's identity and size and times: a write in place changes its size or its times, an
/// atomic replace its inode.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Stamp {
    len: u64,
    modified: Option<std::time::SystemTime>,
    #[cfg(unix)]
    ino: (u64, u64),
    #[cfg(unix)]
    changed: (i64, i64),
}

impl Stamp {
    fn of(meta: &std::fs::Metadata) -> Self {
        #[cfg(unix)]
        use std::os::unix::fs::MetadataExt;
        Stamp {
            len: meta.len(),
            modified: meta.modified().ok(),
            #[cfg(unix)]
            ino: (meta.dev(), meta.ino()),
            #[cfg(unix)]
            changed: (meta.ctime(), meta.ctime_nsec()),
        }
    }

    /// Changed long enough ago that a second write could not share its times: a file written
    /// within a clock tick of its last write may keep its size and times (git's "racily clean").
    /// The later of its modification and change times: a time set back (`cp -p`, `touch -r`)
    /// leaves the change time fresh.
    fn settled(&self) -> bool {
        #[cfg(unix)]
        let changed = u64::try_from(self.changed.0).ok().map(|secs| {
            std::time::UNIX_EPOCH
                + std::time::Duration::new(secs, u32::try_from(self.changed.1).unwrap_or(0))
        });
        #[cfg(not(unix))]
        let changed = None;
        let latest = self.modified.max(changed);
        latest
            .and_then(|m| std::time::SystemTime::now().duration_since(m).ok())
            .is_some_and(|age| age > std::time::Duration::from_secs(2))
    }
}

struct Parsed(Option<(PathBuf, Stamp, Value)>);

impl Parsed {
    fn get(&self, path: &Path, stamp: Stamp) -> Option<Value> {
        let (at, kept, doc) = self.0.as_ref()?;
        (at == path && *kept == stamp).then(|| doc.clone())
    }

    fn put(&mut self, path: PathBuf, stamp: Stamp, doc: &Value) {
        self.0 = stamp.settled().then(|| (path, stamp, doc.clone()));
    }
}

/// The NEXT settings file passed to a server that cmux starts.
pub fn resolved_path() -> PathBuf {
    path_from(|name| std::env::var_os(name).filter(|v| !v.is_empty()), dirs::home_dir)
}

/// The settings a chat started in `cwd` reads: [`read`] with the per-project keys of `cwd`'s
/// trusted project over it (see the module doc). A user file that does not parse stays
/// unreadable: a project file never makes it readable.
pub fn read_for(cwd: &Path) -> Settings {
    let user = read();
    let Some(layer) = trusted_project(cwd) else { return user };
    if layer.values.is_empty() {
        return user;
    }
    let forced =
        cmux_config::managed::default_reader(|name| std::env::var(name).ok()).read().forced;
    overlay(user, &layer, &|key: &str| forced.contains_key(key))
}

/// `cwd`'s project layer when its project folder is trusted (`trust::get`'s level; a damaged
/// trust record is no answer). None: no project file, or the folder is not trusted.
fn trusted_project(cwd: &Path) -> Option<cmux_config::project::ProjectLayer> {
    let home = dirs::home_dir();
    let folder = cmux_config::project::find(cwd, home.as_deref())?;
    let paths = crate::trust::Paths::current()?;
    let reply = crate::trust::get(&paths, &folder.to_string_lossy()).ok()?;
    (reply["level"] == "trusted")
        .then(|| cmux_config::project::ProjectLayer::read(&folder, cmux_config::Schema::embedded()))
}

/// `user` with `layer`'s values over it, except the keys `managed` says a managed layer sets.
/// A flat key in the user's file (`"agents.promptCache": ...`) gives way to the project's value.
pub fn overlay(
    user: Settings,
    layer: &cmux_config::project::ProjectLayer,
    managed: &dyn Fn(&str) -> bool,
) -> Settings {
    let mut doc = match user {
        Settings::Parsed(doc) if doc.is_object() => doc,
        Settings::Missing => Value::Object(Default::default()),
        other => return other,
    };
    for (key, value) in layer.values.iter().filter(|(key, _)| !managed(key)) {
        if let Some(members) = doc.as_object_mut() {
            members.remove(key);
        }
        doc = cmux_config::value::with_value(
            &doc,
            value.clone(),
            &cmux_config::keypath::key_path(key),
        );
    }
    Settings::Parsed(doc)
}

/// The settings file's text, or `None` when there is none to read.
pub fn text() -> Option<String> {
    match read() {
        Settings::Parsed(doc) => Some(doc.to_string()),
        Settings::Missing | Settings::Unreadable(_) => None,
    }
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

#[cfg(all(test, acpmux_tests_rest))]
#[test]
fn missing_settings_use_defaults_but_unreadable_settings_do_not() {
    let disabled = serde_json::json!({"agents.chats.coldArchive": false});
    assert_eq!(Settings::Missing.into_document_or_default(), Some(serde_json::json!({})));
    assert_eq!(Settings::Parsed(disabled.clone()).into_document_or_default(), Some(disabled));
    assert_eq!(Settings::Unreadable("invalid JSONC".into()).into_document_or_default(), None);
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "user_settings_tests.rs"]
mod tests;
