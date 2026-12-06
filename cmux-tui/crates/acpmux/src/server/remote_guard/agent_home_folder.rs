//! A workspace's agent-home folder as the folder of a Web client's new chat (I17).
//!
//! A workspace with no folder starts its new chats in its own private agent-home folder,
//! `<agent-home base>/<workspace key>` (`trust::agent_home_root`; cmux-tui-core
//! `state/agent_start.rs` names it, the Mac app makes it as `AgentHome`). The Mac's own pane
//! makes it before `session/new`. A phone cannot make a folder on the Mac, and that folder is no
//! Web root (`web_roots`: it holds no project), so a phone's New Agent Chat in such a workspace
//! was refused, and the phone told the person to open a terminal tab first.
//!
//! So a Web `session/new` whose `cwd` is exactly such a folder gets it made here, with the app's
//! rules: every folder at or under the base is a real folder (never a symlink), the missing ones
//! are made owner-only (0700), the folder is this user's, its name is a workspace key
//! (1 to 128 of `[A-Za-z0-9_-]`), and it carries the made-by-cmux marker
//! (`trust::AGENT_HOME_MARKER`), so acpmux trusts it by construction as it does the app's. It is
//! then admitted outside the Web roots: an empty private folder cmux made for this chat opens
//! none of the person's files. Anything else is not such a folder and keeps every Web rule.

use std::path::{Path, PathBuf};

/// `cwd` made and in its canonical form when it names a workspace's agent-home folder
/// (`agent_home_folder`), None when it names any other folder (the Web rules decide it), or
/// the refusal when it names one that cannot be made safely (a symlink, another user's).
/// Only for a Web `session/new` (`new_web`); its `cwd` is read from `params`.
pub(super) async fn start_folder(
    new_web: bool,
    params: &serde_json::Value,
) -> Result<Option<String>, crate::rpc::RpcError> {
    let Some(cwd) = params.get("cwd").and_then(serde_json::Value::as_str).filter(|_| new_web)
    else {
        return Ok(None);
    };
    let Some(base) = crate::trust::agent_home_root() else { return Ok(None) };
    let path = std::path::PathBuf::from(cwd);
    let Some(key) = named_key(&path, &base).map(str::to_owned) else {
        return Ok(None);
    };
    let made = crate::heap_future::spawn_blocking(move || make(&base, &key))
        .await
        .map_err(|e| e.to_string())
        .and_then(|made| made);
    match made {
        Ok(folder) => Ok(Some(folder.to_string_lossy().into_owned())),
        Err(why) => {
            let mut refusal = super::folder_refused("cwd");
            refusal.message =
                format!("cwd is refused: the workspace's own folder could not be made: {why}");
            Err(refusal)
        }
    }
}

/// Marks `dir`, a scratch folder this daemon just made, as made by acpmux (`trust.rs`
/// `made_by_cmux`): the folder of a chat the person gave no folder is trusted as the app's
/// agent-home is. A marker already there is kept; anything else in its place (a link, a folder)
/// is no marker, so the folder is asked about as any other.
pub(super) fn mark_made_by_acpmux(dir: &std::path::Path) -> std::io::Result<()> {
    match crate::home_fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(dir.join(crate::trust::AGENT_HOME_MARKER))
    {
        Ok(_) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => Ok(()),
        Err(e) => Err(e),
    }
}

/// A workspace key that names a folder: 1 to 128 of `[A-Za-z0-9_-]` (the app's `AgentHome.isSafeID`,
/// cmux-tui-core `agent_start::safe_id`).
pub(super) fn safe_key(key: &str) -> bool {
    (1..=128).contains(&key.len())
        && key.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

/// The workspace key `cwd` names when it is a folder right under `base` (as given, or with the
/// base's leading folders resolved: `anchor` is the base's parent's parent, the data folder the
/// account names, which may be spelled through a symlink), else None. Does not make anything.
pub(super) fn named_key<'a>(cwd: &'a Path, base: &Path) -> Option<&'a str> {
    let key = cwd.file_name()?.to_str().filter(|key| safe_key(key))?;
    let parent = cwd.parent()?;
    if parent == base {
        return Some(key);
    }
    let resolved = canonical_base(base)?;
    (parent == resolved).then_some(key)
}

/// `base` with its data folder (two levels up) resolved, the folders cmux names kept as text.
fn canonical_base(base: &Path) -> Option<PathBuf> {
    let (next, agent_home) = (base.parent()?, base.file_name()?);
    let (data, next_name) = (next.parent()?, next.file_name()?);
    Some(std::fs::canonicalize(data).ok()?.join(next_name).join(agent_home))
}

/// No agent-home folder is made off Unix (no owner or mode to check): the Web rules stand.
#[cfg(not(unix))]
pub(super) fn make(_base: &Path, _key: &str) -> Result<PathBuf, String> {
    Err("agent-home folders are made only on macOS and Linux".into())
}

/// Makes workspace `key`'s folder under `base` (see the module comment) and returns it in its
/// canonical form, or why it could not be made.
#[cfg(unix)]
pub(super) fn make(base: &Path, key: &str) -> Result<PathBuf, String> {
    use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
    if !safe_key(key) {
        return Err(format!("workspace key {key:?} names no folder"));
    }
    let base =
        canonical_base(base).ok_or_else(|| format!("{} has no data folder", base.display()))?;
    let data =
        base.parent().and_then(Path::parent).ok_or("the agent-home base has no data folder")?;
    // SAFETY: getuid takes no arguments, cannot fail and touches no memory of ours.
    let uid = unsafe { libc::getuid() };
    let mut current = data.to_path_buf();
    let parts = [
        base.parent().and_then(Path::file_name),
        base.file_name(),
        Some(std::ffi::OsStr::new(key)),
    ];
    for part in parts {
        let part = part.ok_or("the agent-home base has no name")?;
        current.push(part);
        match std::fs::symlink_metadata(&current) {
            Ok(meta) if meta.file_type().is_dir() => {}
            Ok(meta) if meta.file_type().is_symlink() => {
                return Err(format!("{} is a symlink", current.display()));
            }
            Ok(_) => return Err(format!("{} is not a folder", current.display())),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                let mut builder = std::fs::DirBuilder::new();
                builder.mode(0o700);
                match builder.create(&current) {
                    Ok(()) => {}
                    Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
                    Err(error) => return Err(format!("{}: {error}", current.display())),
                }
                let meta = std::fs::symlink_metadata(&current)
                    .map_err(|error| format!("{}: {error}", current.display()))?;
                if !meta.file_type().is_dir() {
                    return Err(format!("{} is not a folder", current.display()));
                }
            }
            Err(error) => return Err(format!("{}: {error}", current.display())),
        }
    }
    // The workspace's folder: this user's, and owner-only.
    let meta = std::fs::symlink_metadata(&current)
        .map_err(|error| format!("{}: {error}", current.display()))?;
    if meta.uid() != uid {
        return Err(format!("{} belongs to uid {}, not {uid}", current.display(), meta.uid()));
    }
    if meta.mode() & 0o077 != 0 {
        std::fs::set_permissions(&current, std::fs::Permissions::from_mode(0o700))
            .map_err(|error| format!("{}: {error}", current.display()))?;
    }
    // Its own spelling on disk: no component was swapped for a link after the walk.
    let canonical = std::fs::canonicalize(&current)
        .map_err(|error| format!("{}: {error}", current.display()))?;
    if canonical != current {
        return Err(format!("{} is spelled {} on disk", current.display(), canonical.display()));
    }
    mark_made_by_acpmux(&current).map_err(|error| format!("{}: {error}", current.display()))?;
    Ok(current)
}

#[cfg(all(test, acpmux_tests_server, unix))]
mod tests {
    use super::*;

    fn scratch(label: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("agent-home-folder-{label}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("data")).unwrap();
        std::fs::canonicalize(&dir).unwrap()
    }

    #[test]
    fn a_workspace_key_right_under_the_base_names_its_folder_and_nothing_else_does() {
        let dir = scratch("named");
        let base = dir.join("data/cmux-next/agent-home");
        assert_eq!(named_key(&base.join("ws-key_1"), &base), Some("ws-key_1"));
        for cwd in [
            base.clone(),
            base.join("a/b"),
            base.join(".trash-pending"),
            base.join("a b"),
            base.join(".."),
            dir.join("data/cmux-next/other/key"),
            PathBuf::from("/Users/me/project"),
        ] {
            assert_eq!(named_key(&cwd, &base), None, "{}", cwd.display());
        }
        assert_eq!(named_key(&base.join("k".repeat(129)), &base), None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_folder_is_made_private_marked_and_canonical_and_made_again_is_the_same() {
        let dir = scratch("make");
        let base = dir.join("data/cmux-next/agent-home");
        let made = make(&base, "0b8c6f3e-workspace").unwrap();
        assert_eq!(made, base.join("0b8c6f3e-workspace"));
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&made).unwrap().permissions().mode() & 0o777, 0o700);
        assert!(made.join(crate::trust::AGENT_HOME_MARKER).is_file());
        std::fs::write(made.join("notes.md"), "kept").unwrap();
        assert_eq!(make(&base, "0b8c6f3e-workspace").unwrap(), made);
        assert_eq!(
            std::fs::read_to_string(made.join("notes.md")).unwrap(),
            "kept",
            "a second start keeps the chat's files"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_symlink_at_or_under_the_base_makes_nothing() {
        let dir = scratch("link");
        let outside = dir.join("outside");
        std::fs::create_dir_all(&outside).unwrap();
        std::fs::create_dir_all(dir.join("data/cmux-next")).unwrap();
        std::os::unix::fs::symlink(&outside, dir.join("data/cmux-next/agent-home")).unwrap();
        let base = dir.join("data/cmux-next/agent-home");
        assert!(make(&base, "w").unwrap_err().contains("symlink"));
        assert!(!outside.join("w").exists());
        std::fs::remove_file(dir.join("data/cmux-next/agent-home")).unwrap();
        std::fs::create_dir_all(&base).unwrap();
        std::os::unix::fs::symlink(&outside, base.join("w")).unwrap();
        assert!(make(&base, "w").unwrap_err().contains("symlink"));
        assert!(!outside.join(crate::trust::AGENT_HOME_MARKER).exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_base_spelled_through_a_linked_data_folder_still_names_the_folder() {
        let dir = scratch("anchor");
        std::os::unix::fs::symlink(dir.join("data"), dir.join("linked-data")).unwrap();
        let spelled = dir.join("linked-data/cmux-next/agent-home");
        let made = make(&spelled, "w").unwrap();
        assert_eq!(made, dir.join("data/cmux-next/agent-home/w"));
        assert_eq!(named_key(&made, &spelled), Some("w"));
        assert_eq!(named_key(&spelled.join("w"), &spelled), Some("w"));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
