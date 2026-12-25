//! The categories carried file by file: themes, the rest of the config
//! folder, harnesses, the Chief's profile and automations; and the browser
//! profile records.
//!
//! A file this build lacks is added; one it has with other bytes differs
//! (replaced only with consent). Links are never followed and machine-local
//! or secret files are never read: the Cloud secrets index and provider keys
//! audit (`cloud-secrets.json`, `keys.json`), the machine's own VM and
//! worktree state, an acpmux home's trust and sessions.

use std::collections::HashSet;
use std::fs::File;
use std::io::Read as _;
use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::install::Places;
use crate::plan::{Action, Category, Item, Step, Write};

/// Config folder items carried by [`Category::Config`] (CmuxNext
/// `ClassicFolderItemsMove`'s list, without the secrets, the machine's own
/// state, and what has its own category).
pub const CONFIG_ITEMS: &[&str] = &[
    "cmux.json",
    "turn-rules.json",
    "web-dev.json",
    "host-budget.json",
    "customize",
    "commands",
    "agent-pane",
    "diff",
    "routes",
    "skills",
];

/// The Chief profile's files in `<home>/optchat`.
pub const CHIEF_PROFILE_FILES: &[&str] = &[
    "person.md",
    "AGENTS.md",
    "avatar.png",
    "profile.json",
    "settings.json",
    "chief-settings.json",
    "engine.json",
];

/// A file bigger than this is not carried (themes and settings are small;
/// a big file is a cache or a log).
const MAX_FILE: u64 = 16 * 1024 * 1024;

/// Names never carried wherever they appear.
fn local(name: &str) -> bool {
    name.starts_with('.')
        || [".lock", ".sock", ".pid", ".log", "-wal", "-shm", ".bak", ".cmux-backup"]
            .iter()
            .any(|end| name.ends_with(end))
}

/// Regular files under `root` (or `root` itself), relative paths sorted.
pub fn walk(root: &Path) -> Vec<PathBuf> {
    walk_with_lens(root).into_iter().map(|(path, _)| path).collect()
}

fn walk_with_lens(root: &Path) -> Vec<(PathBuf, u64)> {
    let mut out = Vec::new();
    match std::fs::symlink_metadata(root) {
        Ok(meta) if meta.is_file() => out.push((PathBuf::new(), meta.len())),
        Ok(meta) if meta.is_dir() => collect(root, Path::new(""), 0, &mut out),
        _ => {}
    }
    out.sort_unstable_by(|(a, _), (b, _)| a.cmp(b));
    out
}

fn collect(root: &Path, relative: &Path, depth: usize, out: &mut Vec<(PathBuf, u64)>) {
    if depth > 8 {
        return;
    }
    let dir =
        if relative.as_os_str().is_empty() { root.to_path_buf() } else { root.join(relative) };
    let Ok(entries) = std::fs::read_dir(&dir) else { return };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if local(&name) {
            continue;
        }
        let Ok(kind) = entry.file_type() else { continue };
        let path = relative.join(&name);
        if kind.is_dir() {
            collect(root, &path, depth + 1, out);
        } else if kind.is_file()
            && let Ok(meta) = entry.metadata()
            && meta.len() <= MAX_FILE
        {
            out.push((path, meta.len()));
        }
    }
}

/// Streams `source` and `target` in 64 KiB chunks, stopping at the first differing byte.
fn same_contents(source: &Path, target: &Path, expected_len: u64) -> bool {
    let (Ok(mut a), Ok(mut b)) = (File::open(source), File::open(target)) else {
        return false;
    };
    let chunk_size = usize::try_from(expected_len).unwrap_or(64 * 1024).clamp(1, 64 * 1024);
    let mut buf_a = vec![0u8; chunk_size];
    let mut buf_b = vec![0u8; chunk_size];
    loop {
        let na = match read_chunk(&mut a, &mut buf_a) {
            Ok(n) => n,
            Err(_) => return false,
        };
        let nb = match read_chunk(&mut b, &mut buf_b) {
            Ok(n) => n,
            Err(_) => return false,
        };
        if na != nb || buf_a.get(..na) != buf_b.get(..nb) {
            return false;
        }
        if na == 0 {
            return true;
        }
    }
}

fn read_chunk(file: &mut File, buf: &mut [u8]) -> std::io::Result<usize> {
    let mut filled = 0usize;
    while filled < buf.len() {
        let Some(tail) = buf.get_mut(filled..) else { break };
        match file.read(tail) {
            Ok(0) => break,
            Ok(n) => filled += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    Ok(filled)
}

/// The item for one file: add, same or differs.
pub fn compare(category: Category, id: String, source: &Path, target: &Path) -> Item {
    compare_with_len(category, id, source, None, target)
}

fn compare_with_len(
    category: Category,
    id: String,
    source: &Path,
    source_len: Option<u64>,
    target: &Path,
) -> Item {
    let action = match std::fs::symlink_metadata(target) {
        Err(_) => Action::Add,
        Ok(meta) if !meta.is_file() => {
            let mut item = Item::file(category, id, source, target, Action::Skip);
            item.note = Some("this build has something else at this path".into());
            item.write = Write::None;
            return item;
        }
        Ok(target_meta) => {
            let src_len = source_len.or_else(|| {
                std::fs::metadata(source).ok().filter(|m| m.is_file()).map(|m| m.len())
            });
            match src_len {
                Some(len) if len != target_meta.len() => Action::Differs,
                Some(0) => Action::Same,
                Some(len) if same_contents(source, target, len) => Action::Same,
                _ => Action::Differs,
            }
        }
    };
    let mut item = Item::file(category, id, source, target, action);
    if action == Action::Same {
        item.write = Write::None;
    }
    item
}

/// Every file under `from/<name>` as items under `to/<name>`, ids `<prefix><name>/<rel>`.
fn tree(category: Category, from: &Path, to: &Path, name: &str, prefix: &str) -> Vec<Item> {
    let (source_root, target_root) = (from.join(name), to.join(name));
    walk_with_lens(&source_root)
        .into_iter()
        .map(|(relative, len)| {
            let (source, target) = if relative.as_os_str().is_empty() {
                (source_root.clone(), target_root.clone())
            } else {
                (source_root.join(&relative), target_root.join(&relative))
            };
            let id = if relative.as_os_str().is_empty() {
                format!("{prefix}{name}")
            } else {
                format!("{prefix}{name}/{}", relative.display())
            };
            compare_with_len(category, id, &source, Some(len), &target)
        })
        .collect()
}

pub fn plan_themes(from: &Path, to: &Path) -> Vec<Item> {
    tree(Category::Themes, from, to, "themes", "")
}

pub fn plan_config(from: &Path, to: &Path) -> Vec<Item> {
    CONFIG_ITEMS.iter().flat_map(|name| tree(Category::Config, from, to, name, "")).collect()
}

/// Harness profiles in the config folder and a DEV build's acpmux home
/// (`harnesses/`, `presets/`); never its trust, sessions or run state.
pub fn plan_harnesses(from: &Places, to: &Places) -> Vec<Item> {
    let mut items = Vec::new();
    if !crate::plan::same_path(&from.config_dir, &to.config_dir) {
        items.extend(tree(Category::Harnesses, &from.config_dir, &to.config_dir, "harnesses", ""));
    }
    if !crate::plan::same_path(&from.acpmux_home, &to.acpmux_home) {
        for name in ["harnesses", "presets"] {
            items.extend(tree(
                Category::Harnesses,
                &from.acpmux_home,
                &to.acpmux_home,
                name,
                "acpmux/",
            ));
        }
    }
    items
}

pub fn plan_chief_profile(from: &Path, to: &Path) -> Vec<Item> {
    let (from, to) = (from.join("optchat"), to.join("optchat"));
    CHIEF_PROFILE_FILES
        .iter()
        .filter_map(|name| {
            let source = from.join(name);
            let meta = std::fs::metadata(&source).ok().filter(|m| m.is_file())?;
            Some(compare_with_len(
                Category::ChiefProfile,
                format!("optchat/{name}"),
                &source,
                Some(meta.len()),
                &to.join(name),
            ))
        })
        .collect()
}

/// Each automation's definition (`automations/<id>/automation.json`), never
/// its run state or logs. A new one comes over turned off, so it never runs
/// in two builds at once.
pub fn plan_automations(from: &Path, to: &Path) -> Vec<Item> {
    let (from, to) = (from.join("automations"), to.join("automations"));
    let Ok(entries) = std::fs::read_dir(&from) else { return Vec::new() };
    let mut ids: Vec<String> = entries
        .flatten()
        .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_dir()))
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .filter(|id| !id.starts_with('.'))
        .collect();
    ids.sort_unstable();
    ids.into_iter()
        .filter_map(|id| {
            let source = from.join(&id).join("automation.json");
            let meta = std::fs::metadata(&source).ok().filter(|m| m.is_file())?;
            let target = to.join(&id).join("automation.json");
            let mut item = compare_with_len(
                Category::Automations,
                format!("automations/{id}"),
                &source,
                Some(meta.len()),
                &target,
            );
            if item.action == Action::Add {
                item.write = Write::CopyDisabled;
                item.note = Some(
                    "comes over turned off: turn it on here and off in the other build".into(),
                );
            } else if item.action == Action::Differs {
                item.write = Write::CopyDisabled;
            }
            Some(item)
        })
        .collect()
}

/// One browser profile record.
#[derive(Clone, Debug, PartialEq)]
pub struct Profile {
    pub id: String,
    pub name: String,
    pub color: Option<String>,
    pub icon: Option<String>,
}

/// The records in `profiles.json` (an array, or an object with `profiles`).
pub fn read_profiles(file: &Path) -> Vec<Profile> {
    let Ok(text) = std::fs::read_to_string(file) else { return Vec::new() };
    let Ok(value) = serde_json::from_str::<Value>(&text) else { return Vec::new() };
    let list: &[Value] = match &value {
        Value::Array(list) => list.as_slice(),
        Value::Object(object) => {
            object.get("profiles").and_then(Value::as_array).map_or(&[], Vec::as_slice)
        }
        _ => &[],
    };
    let text = |entry: &Value, key: &str| entry.get(key).and_then(Value::as_str).map(str::to_owned);
    list.iter()
        .filter_map(|entry| {
            Some(Profile {
                id: text(entry, "id")?,
                name: text(entry, "name").or_else(|| text(entry, "displayName"))?,
                color: text(entry, "color"),
                icon: text(entry, "icon"),
            })
        })
        .collect()
}

fn profiles_of(places: &Places) -> Vec<Profile> {
    places
        .bundle_support
        .as_ref()
        .map(|dir| read_profiles(&dir.join("BrowserProfiles").join("profiles.json")))
        .unwrap_or_default()
}

/// A step per source profile this build has no profile of the same name
/// for. The default profile always exists.
pub fn plan_browser_profiles(from: &Places, to: &Places) -> Vec<Step> {
    let have: HashSet<String> =
        profiles_of(to).into_iter().map(|profile| profile.name.to_lowercase()).collect();
    profiles_of(from)
        .into_iter()
        .filter(|profile| profile.id != "default" && !have.contains(&profile.name.to_lowercase()))
        .map(|profile| Step::BrowserProfile {
            id: profile.id,
            name: profile.name,
            color: profile.color,
            icon: profile.icon,
        })
        .collect()
}

#[cfg(test)]
#[path = "files_tests.rs"]
mod tests;
