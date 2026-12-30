//! A proven peer's (the owner's own daemon's) `session/new` folder (`remote_guard.rs`): a
//! missing one inside a root is made without ever following a link, and a refused one says
//! what `mkdir -p` would make of it and which folder inside the roots to use instead. A
//! folder that was removed on purpose (a cleaned-up worktree with its archive record) is
//! never made again for a chat that still names it.

use super::{canonical_dir, folder_refused, fs_spelling};
use crate::rpc::RpcError;
use serde_json::Value;
use std::path::{Component, Path, PathBuf};

/// Where a proven peer's chat with no folder runs.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum PeerFolder {
    /// `~/chats/<name>`, which lasts across reboots.
    Chats(String),
    /// `<peer scratch root>/<name>` in the temporary folder.
    Temp(String),
}

/// The folder for a chat `name`: a Cloud peer (`vm_boundary::asked`) keeps its own name below
/// `~/chats`; any other peer of a Cloud machine (a paired device, held in the sandbox) gets a
/// fresh name there (`scratch::device_chat_name`), never the one it asked for, so it can never
/// name, and write in, the folder of a chat that runs with full access. On any other machine it
/// stays in the temporary folder.
pub(super) fn peer_folder(name: String, cloud_peer: bool, cloud_vm: bool) -> PeerFolder {
    if cloud_peer {
        // Daemon starts use numeric surface ids. Keep a peer's numeric session
        // name in its own namespace so the two paths cannot share a chat.
        let numeric = name.parse::<u64>().is_ok();
        PeerFolder::Chats(if numeric { format!("peer-{name}") } else { name })
    } else if cloud_vm {
        PeerFolder::Chats(crate::hub::worktree_care::scratch::device_chat_name())
    } else {
        PeerFolder::Temp(name)
    }
}

/// A proven peer's missing `cwd` that lies inside a root once its nearest existing folder is
/// resolved: made (owner-only) when `make`, and returned canonical; `Ok(None)` when it would
/// be made but `make` is off. `Err(None)`: it would lie outside every root, so nothing is
/// made; `Err(Some(_))`: it is no absolute path, or the make failed.
pub(super) async fn make_inside_root(
    cwd: &str,
    roots: &[PathBuf],
    make: bool,
) -> Result<Option<String>, Option<RpcError>> {
    let path = Path::new(cwd);
    if !path.is_absolute() {
        return Err(Some(folder_refused("cwd")));
    }
    let inside = |p: &Path| roots.iter().any(|root| p.starts_with(root));
    let mut base = None;
    for ancestor in path.ancestors().skip(1) {
        if let Some(found) = fs_spelling(&ancestor.to_string_lossy()).await
            && found.is_dir()
        {
            base = Some((ancestor, found));
            break;
        }
    }
    let Some((ancestor, found)) = base else { return Err(None) };
    let rest = path.strip_prefix(ancestor).map_err(|_| None)?.to_path_buf();
    // Only plain names below the folder that exists: a `..` or `.` there is not followed.
    if !rest.components().all(|c| matches!(c, std::path::Component::Normal(_))) {
        return Err(None);
    }
    let target = found.join(&rest);
    if !inside(&target) {
        return Err(None);
    }
    // Each folder the make would add, in the caller's spelling and in the found one.
    let (mut asked, mut real, mut added) = (ancestor.to_path_buf(), found.clone(), Vec::new());
    for name in rest.iter() {
        asked.push(name);
        real.push(name);
        added.push(asked.clone());
        if real != asked {
            added.push(real.clone());
        }
    }
    for spelling in added {
        if removed_on_purpose(&spelling).await {
            return Err(Some(removed_refused(&spelling)));
        }
    }
    if !make {
        return Ok(None);
    }
    let made = tokio::task::spawn_blocking(move || make_below(&found, &rest)).await;
    if !matches!(made, Ok(Ok(()))) {
        return Err(Some(folder_refused("cwd")));
    }
    // Resolved again: the folder made is the one checked.
    let canonical =
        canonical_dir(&target.to_string_lossy()).await.ok_or(Some(folder_refused("cwd")))?;
    if inside(Path::new(&canonical)) { Ok(Some(canonical)) } else { Err(None) }
}

/// Where worktree cleanup keeps what it removed: `~/archive/<time>-<name>[-...]/manifest.json`,
/// whose `path` names the folder removed (leo-workspace's worktree and disk reclaimers).
const REMOVED_RECORDS: &str = "archive";

/// Whether `path` was removed on purpose: an archive record names it. Such a folder comes back
/// only as the restore its record describes, never as an empty folder a stale chat asks for
/// (it brought back cleaned-up worktrees, which the cleanup then archived again on every pass).
async fn removed_on_purpose(path: &Path) -> bool {
    let (Some(home), Some(leaf)) = (dirs::home_dir(), path.file_name()) else { return false };
    let Ok(mut entries) = tokio::fs::read_dir(home.join(REMOVED_RECORDS)).await else {
        return false;
    };
    let tag = format!("-{}", leaf.to_string_lossy());
    let want = path.to_string_lossy();
    while let Ok(Some(entry)) = entries.next_entry().await {
        if !entry.file_name().to_string_lossy().contains(&tag) {
            continue;
        }
        let Ok(text) = tokio::fs::read(entry.path().join("manifest.json")).await else { continue };
        let named = serde_json::from_slice::<Value>(&text)
            .ok()
            .and_then(|m| m.get("path").and_then(Value::as_str).map(str::to_owned));
        if named.is_some_and(|named| named.trim_end_matches('/') == want.trim_end_matches('/')) {
            return true;
        }
    }
    false
}

/// `folder_refused` for a folder `removed_on_purpose`: `data.cause` `removed`, and the path.
fn removed_refused(path: &Path) -> RpcError {
    let shown = path.to_string_lossy().into_owned();
    let mut e = folder_refused("cwd");
    e.message = format!(
        "cwd is refused: {shown} was removed (its archive record is in ~/{REMOVED_RECORDS}); start the chat in an existing folder"
    );
    if let Some(data) = e.data.as_mut() {
        data["cause"] = Value::from("removed");
        data["cwd"] = Value::from(shown);
    }
    e
}

/// Make each name of `rest` below `base` (canonical), one folder at a time through
/// descriptors that never follow a link, from `/` down: a link (dangling or not) or a file
/// anywhere on the way, `base`'s own folders included, fails the make, so no folder is ever
/// made outside `base` even when one of them is swapped for a link meanwhile.
#[cfg(unix)]
fn make_below(base: &Path, rest: &Path) -> std::io::Result<()> {
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::os::unix::ffi::OsStrExt;
    let open = |at: libc::c_int, name: &std::ffi::CStr| {
        let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
        // SAFETY: `name` is a NUL-terminated path and `at` a descriptor this function holds
        // (or AT_FDCWD); the returned descriptor is owned by the OwnedFd below.
        let fd = unsafe { libc::openat(at, name.as_ptr(), flags) };
        if fd < 0 {
            Err(std::io::Error::last_os_error())
        } else {
            // SAFETY: `fd` was just opened and nothing else owns it.
            Ok(unsafe { OwnedFd::from_raw_fd(fd) })
        }
    };
    let c = |bytes: &[u8]| {
        std::ffi::CString::new(bytes).map_err(|_| std::io::Error::other("a NUL in the path"))
    };
    let mut dir = open(libc::AT_FDCWD, &c(b"/")?)?;
    for part in base.components().filter(|p| matches!(p, std::path::Component::Normal(_))) {
        dir = open(dir.as_raw_fd(), &c(part.as_os_str().as_bytes())?)?;
    }
    for part in rest.components() {
        let name = c(part.as_os_str().as_bytes())?;
        // SAFETY: as above; mkdirat never follows a link in the last component.
        if unsafe { libc::mkdirat(dir.as_raw_fd(), name.as_ptr(), 0o700) } != 0 {
            let e = std::io::Error::last_os_error();
            if e.kind() != std::io::ErrorKind::AlreadyExists {
                return Err(e);
            }
        }
        dir = open(dir.as_raw_fd(), &name)?;
    }
    Ok(())
}

#[cfg(not(unix))]
fn make_below(_base: &Path, _rest: &Path) -> std::io::Result<()> {
    Err(std::io::Error::other("folders are made for a peer on unix only"))
}

/// `folder_refused` for a `cwd` that names no directory, with `data.cause`: `missing` when
/// `mkdir -p` on this machine would make it (nothing is there, and its nearest existing
/// folder is a directory), else `unusable` (a file, a link, no absolute path).
pub(super) async fn cwd_refused(cwd: &str) -> RpcError {
    let mut e = folder_refused("cwd");
    let path = Path::new(cwd);
    let mut cause = "unusable";
    // `mkdir -p` reads a `..` after a name that is no folder as an error: no `.` or `..`.
    let plain = path.is_absolute()
        && path.components().all(|c| matches!(c, Component::RootDir | Component::Normal(_)));
    for (i, ancestor) in path.ancestors().enumerate().take_while(|_| plain) {
        match tokio::fs::symlink_metadata(ancestor).await {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Ok(_) if i > 0 && tokio::fs::metadata(ancestor).await.is_ok_and(|m| m.is_dir()) => {
                cause = "missing";
            }
            _ => {}
        }
        break;
    }
    if let Some(data) = e.data.as_mut() {
        data["cause"] = Value::from(cause);
    }
    e
}

/// `cwd` outside the roots, refused; for a proven peer (`told`: the configured roots) told the configured roots (`roots`, and
/// in the message) and `tryCwd`, a folder in the first one a start may use: `ROOT/<cwd's last
/// name>` when nothing is there yet or it is a real folder (no link), else `ROOT` itself.
pub(super) async fn outside_told(cwd: &str, told: &Option<Vec<PathBuf>>) -> RpcError {
    let mut e = super::outside_roots("cwd");
    // The Web is not told this machine's folders.
    let Some(roots) = told.as_deref() else { return e };
    let listed: Vec<String> = roots.iter().map(|r| r.to_string_lossy().into_owned()).collect();
    e.message.push_str(&if listed.is_empty() {
        "; this machine has no webRoots".to_owned()
    } else {
        format!("; this machine's webRoots: {}", listed.join(", "))
    });
    e.message.push_str(
        " (a git checkout on this machine works anywhere outside them, and so does a folder in \
         its home folder; with no folder at all, a scratch folder is made for the session)",
    );
    let mut pick = roots.first().cloned();
    if let (Some(root), Some(leaf)) = (roots.first(), Path::new(cwd).file_name()) {
        let candidate = root.join(leaf);
        let usable = match tokio::fs::symlink_metadata(&candidate).await {
            Ok(m) => m.is_dir(),
            Err(e) => e.kind() == std::io::ErrorKind::NotFound,
        };
        if usable {
            pick = Some(candidate);
        }
    }
    if let Some(data) = e.data.as_mut() {
        data["roots"] = Value::from(listed);
        if let Some(pick) = pick {
            data["tryCwd"] = Value::from(pick.to_string_lossy().into_owned());
        }
    }
    e
}

/// Whether `canonical` (an existing folder, already resolved) lies in a git checkout that the
/// owner's own daemon may start a chat in outside the roots: its nearest folder holding
/// `.git` (a folder, or a linked worktree's file) is neither the home directory nor an
/// ancestor of it, so a home kept as a dotfiles repo opens none of home (`~/.ssh`). The
/// owner reached this account over ssh; a checkout of theirs on it is theirs to work in
/// ("start there", Leo, 2026-11-10: remote is "something that I do certainly care about").
pub(super) async fn owner_checkout(canonical: &Path) -> bool {
    let home = match dirs::home_dir() {
        Some(h) => fs_spelling(&h.to_string_lossy()).await.unwrap_or(h),
        None => return false,
    };
    checkout_outside_home(canonical, &home).await
}

async fn checkout_outside_home(canonical: &Path, home: &Path) -> bool {
    for dir in canonical.ancestors() {
        if tokio::fs::symlink_metadata(dir.join(".git")).await.is_ok() {
            return !home.starts_with(dir);
        }
    }
    false
}

/// Whether `canonical` (an existing folder, already resolved) is a folder of the owner's home
/// that the owner's own daemon may start a chat in outside the roots: the folder their app's
/// chooser shows for that machine (its tabs' and chats' folders) and the one a person picks
/// on their own second Mac joined by sign-in (remote-machine-parity, cmuxterm-hq#21222: "A
/// machine joined by sign-in gets a workspace, folder chooser, ports and files"). Never home
/// itself or anything above it, no hidden folder on the way (`~/.ssh`, `~/.config`), and
/// nothing under `~/Library` (keychains, app data). A Web client and a forward for one or for
/// a paired device never get here (the caller holds them to the roots).
///
/// Home is the OS account's (the account database's, the folder the app's chooser and its
/// `NSHomeDirectory` show), never `$HOME`: a daemon started with another HOME (a tag's env, a
/// CI step's own HOME) still means the person's home, and an env var cannot widen it (parity
/// run 45917772761 refused `/Users/runner/_work/_temp/parity/work/picked-folder` because the
/// daemon's `$HOME` was the step's `pair-home`).
pub(super) async fn owner_home_folder(canonical: &Path) -> bool {
    let home = match crate::machine_consent::account_home() {
        Ok(h) => fs_spelling(&h.to_string_lossy()).await.unwrap_or(h),
        Err(_) => return false,
    };
    folder_inside_home(canonical, &home)
}

fn folder_inside_home(canonical: &Path, home: &Path) -> bool {
    let Ok(rest) = canonical.strip_prefix(home) else { return false };
    let mut parts = rest.components().peekable();
    if parts.peek().is_none() {
        return false;
    }
    let mut first = true;
    for part in parts {
        let Component::Normal(name) = part else { return false };
        let name = name.to_string_lossy();
        if name.starts_with('.') || (first && name.eq_ignore_ascii_case("Library")) {
            return false;
        }
        first = false;
    }
    true
}

/// `webRoots` from config.json, under `web_roots`' guards, in config order.
pub(super) async fn configured_web_roots(hub: &std::sync::Arc<crate::hub::Hub>) -> Vec<PathBuf> {
    let raw = hub.config.read().await.web_roots.clone();
    guarded_roots(raw).await
}

/// Each folder of `raw` in the filesystem's own spelling, once, without `/`, the home
/// directory or any ancestor of it.
pub(super) async fn guarded_roots(raw: Vec<String>) -> Vec<PathBuf> {
    let home = match dirs::home_dir() {
        Some(h) => fs_spelling(&h.to_string_lossy()).await.unwrap_or(h),
        None => std::path::PathBuf::from("/"),
    };
    let mut roots = Vec::new();
    for r in raw {
        if let Some(root) = fs_spelling(&r).await
            && !home.starts_with(&root)
            && !roots.contains(&root)
        {
            roots.push(root);
        }
    }
    roots
}

#[cfg(all(test, acpmux_tests_server, unix))]
mod tests {
    use super::*;

    #[test]
    fn a_folder_is_made_below_its_base_and_never_through_a_link_on_the_way() {
        let dir = std::env::temp_dir().join(format!("make-below-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let (root, outside) = (dir.join("root"), dir.join("outside"));
        std::fs::create_dir_all(&root).unwrap();
        std::fs::create_dir_all(&outside).unwrap();
        let root = std::fs::canonicalize(&root).unwrap();
        make_below(&root, Path::new("a/b")).unwrap();
        assert!(root.join("a/b").is_dir());
        // A folder inside the base swapped for a link after the base was checked: the walk
        // from `/` does not follow it, so nothing is made in `outside/b`.
        std::fs::create_dir_all(outside.join("b")).unwrap();
        std::fs::remove_dir_all(root.join("a")).unwrap();
        std::os::unix::fs::symlink(&outside, root.join("a")).unwrap();
        assert!(make_below(&root.join("a/b"), Path::new("child")).is_err());
        assert!(make_below(&root, Path::new("a/b/child")).is_err());
        assert!(!outside.join("b/child").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_home_folder_counts_unless_it_is_home_hidden_library_or_outside() {
        let home = Path::new("/Users/me");
        assert!(folder_inside_home(&home.join("work/picked-folder"), home));
        assert!(folder_inside_home(&home.join("Projects"), home));
        assert!(folder_inside_home(&home.join("_work/_temp/x"), home));
        assert!(!folder_inside_home(home, home), "home itself");
        assert!(!folder_inside_home(Path::new("/Users"), home), "above home");
        assert!(!folder_inside_home(Path::new("/"), home));
        assert!(!folder_inside_home(Path::new("/tmp/x"), home), "outside home");
        assert!(
            !folder_inside_home(Path::new("/Users/meow/x"), home),
            "a sibling sharing a prefix"
        );
        assert!(!folder_inside_home(&home.join(".ssh"), home));
        assert!(!folder_inside_home(&home.join("src/.git/hooks"), home), "hidden on the way");
        assert!(!folder_inside_home(&home.join("Library"), home));
        assert!(!folder_inside_home(&home.join("Library/Keychains"), home));
        assert!(
            !folder_inside_home(&home.join("library/Keychains"), home),
            "APFS is case-insensitive"
        );
        assert!(!folder_inside_home(&home.join("LIBRARY"), home));
        assert!(folder_inside_home(&home.join("src/Library"), home), "only home's own Library");
    }

    #[tokio::test]
    async fn a_checkout_counts_unless_its_top_is_home_or_above_it() {
        let dir = std::env::temp_dir().join(format!("owner-checkout-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let home = dir.join("home");
        for d in ["home/.ssh", "home/src/app/.git", "home/src/app/lib", "home/src/notes"] {
            std::fs::create_dir_all(dir.join(d)).unwrap();
        }
        // A linked worktree's `.git` is a file.
        std::fs::create_dir_all(dir.join("wt")).unwrap();
        std::fs::write(dir.join("wt/.git"), "gitdir: /elsewhere\n").unwrap();
        let app = home.join("src/app");
        assert!(checkout_outside_home(&app, &home).await);
        assert!(checkout_outside_home(&app.join("lib"), &home).await);
        assert!(checkout_outside_home(&dir.join("wt"), &home).await);
        assert!(!checkout_outside_home(&home.join("src/notes"), &home).await);
        assert!(!checkout_outside_home(&home, &home).await);
        // Home kept as a dotfiles repo: its folders are no checkout of their own.
        std::fs::create_dir_all(home.join(".git")).unwrap();
        assert!(!checkout_outside_home(&home.join(".ssh"), &home).await);
        assert!(!checkout_outside_home(&home.join("src/notes"), &home).await);
        assert!(checkout_outside_home(&app, &home).await, "its own .git is nearer");
        // A repo above home (`/` as one) opens nothing.
        std::fs::create_dir_all(dir.join(".git")).unwrap();
        std::fs::remove_dir_all(home.join(".git")).unwrap();
        assert!(!checkout_outside_home(&home.join(".ssh"), &home).await);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
