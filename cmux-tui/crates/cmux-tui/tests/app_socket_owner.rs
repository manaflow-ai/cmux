//! `--socket` naming an app's session daemon reaches that app for an app command: the CLI finds the
//! daemon's app by itself, so one `--socket` serves `ext shot --no-reload` (daemon reads, then the
//! app's `window screenshot`). Before, a `cmux` in no app bundle (a copied binary, ssh in) refused
//! the app half with `socket.wrong_kind` (cmux-lawrence-2, 2026-12-03). A daemon no app owns is still
//! `socket.wrong_kind`.
#![cfg(target_os = "macos")]

use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

use cmux_agent_pane_policy::build_identity::{self, BuildIdentity};
use serde_json::{Value, json};

/// A short HOME (socket paths have a 104-byte limit), removed with its sockets on drop.
struct Home(PathBuf);

impl Drop for Home {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn short_home() -> Home {
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos() % 1_000_000_000;
    let dir = Path::new("/tmp").join(format!("cso-{}-{stamp}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    Home(dir)
}

/// NIGHTLY's sockets for `home`: its app control socket (the moved path the app uses now) and its
/// session daemon's socket (`DaemonLauncher`: the user temp dir, scoped by this HOME).
fn nightly_sockets(home: &Path) -> (PathBuf, PathBuf) {
    let nightly = BuildIdentity::new(Some("com.cmuxterm.app.nightly"), None);
    let old = nightly.control_socket(home).expect("NIGHTLY has a control socket");
    let app = match old.strip_prefix("/tmp") {
        Ok(name) => build_identity::socket_state_dir(home).join(name),
        Err(_) => old,
    };
    let temp = Command::new("getconf").arg("DARWIN_USER_TEMP_DIR").output().unwrap();
    let temp = PathBuf::from(String::from_utf8(temp.stdout).unwrap().trim());
    let scope = cmux_daemon_launch_core::runtime_scope::scope(
        home.to_str(),
        cmux_daemon_launch_core::runtime_scope::account_home().as_deref(),
    );
    let session = nightly.app_session().expect("NIGHTLY has a daemon session");
    let daemon = cmux_tui_core::server::try_default_socket_path_in_base_scoped(
        &session,
        &temp,
        scope.as_deref(),
    )
    .unwrap();
    (app, daemon)
}

fn bind(path: &Path) -> UnixListener {
    let parent = path.parent().unwrap();
    std::fs::create_dir_all(parent).unwrap();
    std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700)).unwrap();
    let _ = std::fs::remove_file(path);
    UnixListener::bind(path).unwrap()
}

/// A session daemon: it refuses a JSON line it does not know with a plain-text line.
fn serve_daemon(listener: UnixListener) {
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { return };
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut writer = stream;
            let mut line = String::new();
            while reader.read_line(&mut line).unwrap_or(0) > 0 {
                let _ = writeln!(writer, "ERR unknown command");
                line.clear();
            }
        }
    });
}

/// The app: every method answers, `system.ping` with `pong`; each method it was asked is sent on `asked`.
fn serve_app(listener: UnixListener, asked: std::sync::mpsc::Sender<String>) {
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { return };
            let asked = asked.clone();
            std::thread::spawn(move || {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut writer = stream;
                let mut line = String::new();
                while reader.read_line(&mut line).unwrap_or(0) > 0 {
                    let request: Value = serde_json::from_str(&line).unwrap_or_default();
                    let method = request["method"].as_str().unwrap_or_default().to_owned();
                    let _ = asked.send(method.clone());
                    let reply = json!({ "id": request["id"], "ok": true,
                        "result": { "pong": true, "method": method } });
                    let _ = writeln!(writer, "{reply}");
                    line.clear();
                }
            });
        }
    });
}

/// `cmux --json --socket DAEMON app ping` as a `cmux` in no app bundle, with HOME `home`.
fn ping_through(daemon: &Path, home: &Path) -> Output {
    Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .env_clear()
        .env("HOME", home)
        .env("PATH", "/usr/bin:/bin")
        .arg("--json")
        .arg("--socket")
        .arg(daemon)
        .args(["app", "ping"])
        .stdin(Stdio::null())
        .output()
        .unwrap()
}

#[test]
fn a_daemon_socket_reaches_the_app_that_owns_it() {
    let home = short_home();
    let (app, daemon) = nightly_sockets(&home.0);
    let (asked, methods) = std::sync::mpsc::channel();
    serve_app(bind(&app), asked);
    serve_daemon(bind(&daemon));

    let output = ping_through(&daemon, &home.0);
    let _ = std::fs::remove_file(&daemon);
    // Its scoped runtime folder in the user temp dir, only when empty.
    let _ = daemon.parent().map(std::fs::remove_dir);
    let (stdout, stderr) =
        (String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
    assert!(!stdout.contains("wrong_kind") && !stderr.contains("wrong_kind"), "{stdout}{stderr}");
    assert_eq!(output.status.code(), Some(0), "{stdout}{stderr}");
    assert!(stdout.contains("pong"), "{stdout}");
    assert!(methods.try_iter().any(|method| method == "system.ping"), "the app was never asked");
}

#[test]
fn a_daemon_no_app_owns_is_still_the_wrong_kind() {
    let home = short_home();
    // A daemon socket no build's app derives (another session name in this HOME).
    let daemon = home.0.join("other-daemon.sock");
    serve_daemon(bind(&daemon));

    let output = ping_through(&daemon, &home.0);
    let said = format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(output.status.code(), Some(3), "{said}");
    assert!(said.contains("socket.wrong_kind"), "{said}");
}
