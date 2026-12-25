//! The env that pins every `cmux` call of the Chief (its turns, its agents
//! and the acpmux daemon it starts) to this app's own daemon session.
//!
//! The `cmux` CLI picks its session from `--socket`, then `--session`, then
//! `CMUX_TUI_SOCKET` (`CMUX_MUX_SOCKET`), then the app it thinks it belongs
//! to. That last guess reads `CMUX_SOCKET_PATH` without a tag as the
//! untagged app: hmchief7's Chief created its workspace in the user's
//! release app (session `cmux-app`), and the tagged sidebar stayed empty.
//! So the host names the exact socket of the app's daemon and puts the
//! bundled CLI, the one built with this app, first on PATH. That socket is
//! `CMUX_APP_DAEMON_SOCKET` when the app sets it (a host shared by builds,
//! whose `--daemon-socket` is the Chief's own conversation owner), else
//! `--daemon-socket` (on a remote brain host, that host's own daemon).
//!
//! Without the app (`cmux chief` started the brain), the app's links do not
//! exist. The CLI then uses `CMUX_CHIEF_OWNER_SOCKET`, the Chief's own owner
//! daemon, and an app-only command says that it needs the cmux app: one rule
//! with the CLI, schemas/chief-cmux-target/vectors.json (E17).

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

/// The Chief's own owner daemon, where `cmux` calls go while the app's
/// control socket or daemon does not exist (a Chief that `cmux chief`
/// started without the app; schemas/chief-cmux-target/vectors.json).
pub const OWNER_KEY: &str = "CMUX_CHIEF_OWNER_SOCKET";

/// The host knows its owner even when a replacement acpmux was
/// launched under another app's XDG_RUNTIME_DIR or TMPDIR. Publish the
/// link while holding host.lock, in this Chief's private optchat folder.
#[cfg(unix)]
pub(crate) fn publish_owner(root: &Path, owner: &Path) -> std::io::Result<()> {
    use std::io::{Error, ErrorKind};
    use std::os::unix::fs::MetadataExt;
    let private = std::fs::symlink_metadata(root)?;
    if !private.is_dir() || private.mode() & 0o077 != 0 {
        return Err(Error::new(
            ErrorKind::PermissionDenied,
            "Chief owner directory must be private",
        ));
    }
    let link = root.join("owner.sock");
    if !owner.is_absolute() || owner == link {
        return Err(Error::new(
            ErrorKind::InvalidInput,
            "invalid Chief owner socket",
        ));
    }
    if let Ok(meta) = std::fs::symlink_metadata(&link) {
        if !meta.is_symlink() {
            return Err(Error::new(
                ErrorKind::AlreadyExists,
                "Chief owner link is not a symlink",
            ));
        }
        if std::fs::read_link(&link)? == owner {
            return Ok(());
        }
    }
    let temp = root.join(format!("owner.sock.{}.tmp", std::process::id()));
    std::os::unix::fs::symlink(owner, &temp)?;
    if let Err(e) = std::fs::rename(&temp, &link) {
        let _ = std::fs::remove_file(&temp);
        return Err(e);
    }
    Ok(())
}

/// The CLI a `cmux` shim (dev reload or Homebrew) runs, as in the app's own
/// terminals: a login shell puts the shims ahead of the bundled CLI again.
pub const BUNDLED_CLI_KEY: &str = "CMUX_BUNDLED_CLI_PATH";

/// The socket variables the `cmux` CLI reads, first wins.
pub const SOCKET_KEYS: [&str; 2] = ["CMUX_TUI_SOCKET", "CMUX_MUX_SOCKET"];

/// The app's daemon when the host's `--daemon-socket` is not it.
pub const APP_DAEMON_KEY: &str = "CMUX_APP_DAEMON_SOCKET";

/// The cmux app control socket of a host that has no app of its own (the
/// Cloud Chief VM): a diagnostics-only relay to the user's Mac app. The
/// turns' tools get it as `CMUX_SOCKET_PATH`; app actions are denied at the
/// relay, and subagent workspaces stay on the VM's own daemon/cloud install.
pub const REMOTE_APP_KEY: &str = "CMUX_CHIEF_APP_SOCKET";

/// Set to `1` in a turn's env: its `cmux` app requests name the Home chat as
/// their caller, so the app opens a tab with no target beside the Chief's chat
/// (the app does not know a turn's agent session). Not in `PINNED_KEYS`: a
/// subagent places beside its own chat.
pub const HOME_CHAT_KEY: &str = "CMUX_CALLER_HOME_CHAT";

/// The socket `cmux` calls must reach: `CMUX_APP_DAEMON_SOCKET`, else the
/// host's `--daemon-socket`.
pub fn app_daemon_socket(
    daemon_socket: &str,
    inherited: &dyn Fn(&str) -> Option<String>,
) -> String {
    inherited(APP_DAEMON_KEY)
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| daemon_socket.to_owned())
}

/// The env keys a pinned env sets (the socket keys and PATH).
pub const PINNED_KEYS: [&str; 5] = [
    "CMUX_TUI_SOCKET",
    "CMUX_MUX_SOCKET",
    OWNER_KEY,
    BUNDLED_CLI_KEY,
    "PATH",
];

/// The directory of the `cmux` CLI bundled next to `exe` (the app's
/// Contents/Resources/bin), when there is one.
pub fn bundled_bin(exe: &Path) -> Option<PathBuf> {
    let dir = exe.parent()?;
    dir.join("cmux").is_file().then(|| dir.to_path_buf())
}

/// Pins `env` to the daemon at `daemon_socket`: both socket keys name it,
/// `owner_socket` is the daemon without the app, and `bundled_bin` (when
/// known) leads PATH, once, and is the CLI the shims run.
pub fn pin(
    env: &mut BTreeMap<String, String>,
    daemon_socket: &str,
    owner_socket: &str,
    bundled_bin: Option<&Path>,
) {
    for key in SOCKET_KEYS {
        env.insert(key.to_owned(), daemon_socket.to_owned());
    }
    env.insert(OWNER_KEY.to_owned(), owner_socket.to_owned());
    if let Some(bin) = bundled_bin {
        env.insert(
            BUNDLED_CLI_KEY.to_owned(),
            bin.join("cmux").display().to_string(),
        );
    }
    let path = env
        .get("PATH")
        .cloned()
        .unwrap_or_else(|| "/usr/bin:/bin".into());
    env.insert("PATH".to_owned(), path_with_first(&path, bundled_bin));
}

/// `path` with `first` in front and every other copy of it removed.
pub fn path_with_first(path: &str, first: Option<&Path>) -> String {
    let Some(first) = first.map(|p| p.display().to_string()) else {
        return path.to_owned();
    };
    let rest = path
        .split(':')
        .filter(|dir| !dir.is_empty() && *dir != first);
    std::iter::once(first.as_str())
        .chain(rest)
        .collect::<Vec<_>>()
        .join(":")
}

/// The pinned subset of `env` (the keys a child session must carry): with
/// the app's control and daemon links, so the child's `cmux` follows the
/// same rule (schemas/chief-cmux-target).
pub fn pinned_subset(env: &BTreeMap<String, String>) -> BTreeMap<String, String> {
    PINNED_KEYS
        .iter()
        .chain(["CMUX_SOCKET_PATH", APP_DAEMON_KEY, REMOTE_APP_KEY].iter())
        .filter_map(|key| env.get(*key).map(|v| ((*key).to_owned(), v.clone())))
        .collect()
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use std::os::unix::net::{UnixListener, UnixStream};

    #[test]
    fn private_owner_link_follows_only_this_hosts_owner() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("optchat");
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let link = root.join("owner.sock");
        for name in ["a.sock", "b.sock"] {
            let owner = dir.path().join(name);
            let listener = UnixListener::bind(&owner).unwrap();
            listener.set_nonblocking(true).unwrap();
            for _ in 0..2 {
                publish_owner(&root, &owner).unwrap();
            }
            let _client = UnixStream::connect(&link).unwrap();
            listener.accept().unwrap();
            assert_eq!(std::fs::read_link(&link).unwrap(), owner);
        }
        assert!(publish_owner(&root, &link).is_err());
        assert!(publish_owner(&root, Path::new("relative.sock")).is_err());
        std::fs::remove_file(&link).unwrap();
        std::fs::write(&link, b"keep").unwrap();
        assert!(publish_owner(&root, &dir.path().join("new")).is_err());
        assert_eq!(std::fs::read(&link).unwrap(), b"keep");
        std::fs::remove_file(&link).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert!(publish_owner(&root, &dir.path().join("new")).is_err());
        assert!(!link.is_symlink());
    }
}
