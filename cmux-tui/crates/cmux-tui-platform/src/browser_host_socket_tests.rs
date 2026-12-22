use super::*;
use std::collections::BTreeMap;

fn env(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<OsString> {
    let map: BTreeMap<String, String> =
        pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect();
    move |key| map.get(key).map(OsString::from)
}

/// The daemon derives its host from the socket path it was given
/// (`bh-<12 hex of sha256(path)>` beside it).
#[test]
fn for_daemon_is_bh_digest_beside_the_daemon_socket() {
    let host = for_daemon(Path::new("/tmp/cmux-tui-501/cmux-app.sock"));
    let leaf = host.parent().unwrap().file_name().unwrap().to_str().unwrap().to_owned();
    assert_eq!(host.file_name().unwrap(), SOCKET_FILE);
    assert_eq!(host.parent().unwrap().parent().unwrap(), Path::new("/tmp/cmux-tui-501"));
    assert!(leaf.starts_with("bh-") && leaf.len() == 15, "{leaf}");
}

/// The Slack-zip session, 2026-12-04: a Chief subagent's env named its
/// daemon through the Chief link (`state/app-daemon.sock` -> the app's
/// `cmux-app.sock`) and also carried a `CMUX_BROWSER_HOST_SOCKET` pinned to
/// the per-user default by an acpmux started inside an agent session. The
/// client took the pin: a stray host with no app, so `tabs.list({all:true})`
/// was empty and `--engine cef` said "the cmux app is not connected". The
/// daemon's own host (the one the app's provider dials) must win.
#[test]
fn a_named_daemon_through_a_link_wins_over_a_stale_pinned_host() {
    let dir = tempfile::tempdir().unwrap();
    let runtime = dir.path().join("rt");
    std::fs::create_dir_all(&runtime).unwrap();
    let app_daemon = runtime.join("cmux-app.sock");
    std::fs::write(&app_daemon, b"").unwrap();
    let daemon_host = for_daemon(&app_daemon);
    std::fs::create_dir_all(daemon_host.parent().unwrap()).unwrap();
    std::fs::write(&daemon_host, b"").unwrap();
    let state = dir.path().join("chief/state");
    std::fs::create_dir_all(&state).unwrap();
    let link = state.join("app-daemon.sock");
    std::os::unix::fs::symlink(&app_daemon, &link).unwrap();
    let stale = dir.path().join("T").join(user_dir()).join(SOCKET_FILE);
    let link_s = link.to_str().unwrap();
    let (socket, source) = resolve(env(&[
        ("CMUX_TUI_SOCKET", link_s),
        ("CMUX_MUX_SOCKET", link_s),
        ("CMUX_BROWSER_HOST_SOCKET", stale.to_str().unwrap()),
    ]));
    assert_eq!(socket, daemon_host);
    assert_eq!(source, Source::Daemon(link.clone()));

    // The link follows the app: a new target is a new host at once.
    let other = runtime.join("cmux-app-x.sock");
    std::fs::write(&other, b"").unwrap();
    let other_host = for_daemon(&other);
    std::fs::create_dir_all(other_host.parent().unwrap()).unwrap();
    std::fs::write(&other_host, b"").unwrap();
    std::fs::remove_file(&link).unwrap();
    std::os::unix::fs::symlink(&other, &link).unwrap();
    let (socket, _) = resolve(env(&[("CMUX_TUI_SOCKET", link_s)]));
    assert_eq!(socket, other_host);
}

/// A relative link target is read against the link's folder, and a
/// non-link path is used as given (never canonicalized: `/var` is
/// `/private/var` on a Mac, and the daemon hashed the path it was given).
#[test]
fn daemon_target_follows_one_link_without_canonicalizing() {
    let dir = tempfile::tempdir().unwrap();
    let real = dir.path().join("d.sock");
    std::fs::write(&real, b"").unwrap();
    assert_eq!(daemon_target(&real), real);
    let link = dir.path().join("l.sock");
    std::os::unix::fs::symlink("d.sock", &link).unwrap();
    assert_eq!(daemon_target(&link), real);
    let missing = dir.path().join("none.sock");
    assert_eq!(daemon_target(&missing), missing);
}

/// The daemon's own terminals name its host in both variables: the same
/// socket. A test harness outside any daemon names its own host. A daemon
/// without a host (no host binary, nothing at its `bh-` socket) leaves the
/// named one, and with nothing named the per-user default.
#[test]
fn the_named_host_serves_where_no_daemon_host_exists() {
    let dir = tempfile::tempdir().unwrap();
    let daemon = dir.path().join("cmux-app.sock");
    let named = dir.path().join("own/browser-host.sock");
    let named_s = named.to_str().unwrap();
    let (socket, source) = resolve(env(&[("CMUX_BROWSER_HOST_SOCKET", named_s)]));
    assert_eq!((socket, source), (named.clone(), Source::Named));
    let (socket, source) = resolve(env(&[
        ("CMUX_TUI_SOCKET", daemon.to_str().unwrap()),
        ("CMUX_BROWSER_HOST_SOCKET", named_s),
    ]));
    assert_eq!((socket, source), (named.clone(), Source::Named), "daemon without a host");
    // A harness run from a cmux terminal (tests/browser-parity/run.mjs keeps
    // CMUX_TUI_SOCKET) names its own host: it stays, even when the daemon
    // runs one.
    let daemon_host = for_daemon(&daemon);
    std::fs::create_dir_all(daemon_host.parent().unwrap()).unwrap();
    std::fs::write(&daemon_host, b"").unwrap();
    let (socket, source) = resolve(env(&[
        ("CMUX_TUI_SOCKET", daemon.to_str().unwrap()),
        ("CMUX_BROWSER_HOST_SOCKET", named_s),
    ]));
    assert_eq!((socket, source), (named.clone(), Source::Named), "a harness's own host");
    // No daemon host: even a default-shaped pin is the answer.
    let lone = dir.path().join("lone.sock");
    let pin = dir.path().join("T").join(user_dir()).join(SOCKET_FILE);
    let (socket, _) = resolve(env(&[
        ("CMUX_TUI_SOCKET", lone.to_str().unwrap()),
        ("CMUX_BROWSER_HOST_SOCKET", pin.to_str().unwrap()),
    ]));
    assert_eq!(socket, pin, "a daemon without a host keeps the pin");
    let own = for_daemon(&daemon);
    let (socket, source) = resolve(env(&[
        ("CMUX_TUI_SOCKET", daemon.to_str().unwrap()),
        ("CMUX_BROWSER_HOST_SOCKET", own.to_str().unwrap()),
    ]));
    assert_eq!((socket, source), (own, Source::Named), "a daemon terminal names its own host");
    let (socket, source) = resolve(env(&[("XDG_RUNTIME_DIR", "/run/user/1")]));
    assert_eq!(
        (socket, source),
        (PathBuf::from("/run/user/1/cmux/browser-host.sock"), Source::Default)
    );
}

/// A daemon named with no host named: its `bh-` socket when it serves one.
/// A daemon with no browser host (none installed beside it) leaves the
/// per-user default, as before (review of #74406: such a client waited 10 s on
/// a socket nobody binds). A Chief link serves one before its host is up.
#[test]
fn a_named_daemon_alone_is_its_host_when_it_serves_one() {
    let dir = tempfile::tempdir().unwrap();
    let daemon = dir.path().join("cmux-app.sock");
    std::fs::write(&daemon, b"").unwrap();
    let daemon_s = daemon.to_str().unwrap();
    let (socket, source) =
        resolve(env(&[("CMUX_MUX_SOCKET", daemon_s), ("XDG_RUNTIME_DIR", "/run/user/1")]));
    assert_eq!(
        (socket, source),
        (PathBuf::from("/run/user/1/cmux/browser-host.sock"), Source::Default)
    );
    let host = for_daemon(&daemon);
    std::fs::create_dir_all(host.parent().unwrap()).unwrap();
    std::fs::write(&host, b"").unwrap();
    let (socket, source) = resolve(env(&[("CMUX_MUX_SOCKET", daemon_s)]));
    assert_eq!((socket, source), (host, Source::Daemon(daemon.clone())));
    // A Chief link whose app has no host up yet: wait for that one.
    let other = dir.path().join("cmux-app-2.sock");
    std::fs::write(&other, b"").unwrap();
    let link = dir.path().join("app-daemon.sock");
    std::os::unix::fs::symlink(&other, &link).unwrap();
    let (socket, source) = resolve(env(&[("CMUX_TUI_SOCKET", link.to_str().unwrap())]));
    assert_eq!((socket, source), (for_daemon(&other), Source::Daemon(link)));
}

/// The Slack-zip environment during an app relaunch: the Chief link
/// dangles and a stale per-user pin is named. The daemon (link) source wins,
/// so a client with the app fallback (the MCP server) takes it and none
/// starts a host with no app on the pin (review of #74406).
#[test]
fn a_dangling_chief_link_beats_a_stale_pin() {
    let dir = tempfile::tempdir().unwrap();
    let link = dir.path().join("app-daemon.sock");
    std::os::unix::fs::symlink(dir.path().join("gone.sock"), &link).unwrap();
    let pin = dir.path().join("T").join(user_dir()).join(SOCKET_FILE);
    let (socket, source) = resolve(env(&[
        ("CMUX_TUI_SOCKET", link.to_str().unwrap()),
        ("CMUX_BROWSER_HOST_SOCKET", pin.to_str().unwrap()),
    ]));
    assert_eq!(socket, for_daemon(&dir.path().join("gone.sock")));
    assert_eq!(source, Source::Daemon(link.clone()));
    assert!(!daemon_target(&link).exists());
    // Another user's folder, or a folder only named `cmux`, is no pin of ours.
    let named = dir.path().join("parity/cmux/browser-host.sock");
    let (socket, _) = resolve(env(&[
        ("CMUX_TUI_SOCKET", link.to_str().unwrap()),
        ("CMUX_BROWSER_HOST_SOCKET", named.to_str().unwrap()),
    ]));
    assert_eq!(socket, named);
}

/// A replacement daemon may have started in a different app's terminal.
/// Its host is a real per-app socket, not a default-shaped pin.
#[test]
fn a_chief_keeps_its_browser_route_while_the_app_restarts() {
    let dir = tempfile::tempdir().unwrap();
    let link = dir.path().join("app-daemon.sock");
    let target = dir.path().join("isolated.sock");
    let unrelated = for_daemon(&dir.path().join("nightly.sock"));
    let pairs = [
        ("CMUX_TUI_SOCKET", link.to_str().unwrap()),
        ("CMUX_APP_DAEMON_SOCKET", link.to_str().unwrap()),
        ("CMUX_CHIEF_OWNER_SOCKET", "/a/optchat/owner.sock"),
        ("CMUX_BROWSER_HOST_SOCKET", unrelated.to_str().unwrap()),
    ];
    let lookup = env(&pairs);
    // A missing link must not route to the user's other build.
    assert_eq!(resolve(&lookup), (for_daemon(&link), Source::Daemon(link.clone())));
    std::os::unix::fs::symlink(&target, &link).unwrap();
    assert_eq!(resolve(&lookup), (for_daemon(&target), Source::Daemon(link.clone())));
    std::fs::write(&target, b"").unwrap();
    assert_eq!(resolve(&lookup), (for_daemon(&target), Source::Daemon(link.clone())));
}
