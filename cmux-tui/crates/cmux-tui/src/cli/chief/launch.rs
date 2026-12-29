//! `cmux chief` with no app running: start the Chief home's conversation
//! owner (a headless cmux-tui session daemon, `ensure_owner` as `server
//! ensure` does) and its brain (`optchat-chief host`), the way the app's
//! Home does (HomeBrainHost.swift), so the app that opens Home later finds
//! the same owner and brain and starts no second one.
//!
//! One brain per home: the brain holds `state/host.lock`; while it is held,
//! nothing is started and no new agent token is minted (that would cut the
//! running brain off until it reconnects). Nothing starts for an explicit
//! `--socket` or `--session`: the CLI then only connects.

use std::fs::OpenOptions;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Instant;

use serde_json::{Value, json};

use super::home::ChiefHome;
use super::link::{Link, LinkError};
use super::messages::messages;
use crate::local_owner::{
    ENSURE_DEADLINE, EnsureError, Ensured, OwnerSpec, RestoreProgress, ensure_owner,
};

/// The app's Chief conversation create request (HomeChiefName.swift and
/// optchat-chief daemon.rs): the same key and fields, so whoever creates it
/// first, the others find or replay one conversation.
const CREATE_KEY: &str = "home-chief";
const CHIEF_TITLE: &str = "Chief";

/// Starts what `home` lacks; the owner socket to connect to.
pub(super) fn ensure(home: &ChiefHome) -> Result<PathBuf, String> {
    let m = messages();
    let socket = home.socket().map_err(|e| e.to_string())?;
    let session = home.session();
    std::fs::create_dir_all(home.state_dir()).map_err(|e| e.to_string())?;
    // Asked for the Chief again: the app may restart its brain again.
    let _ = std::fs::remove_file(home.shutdown_marker());
    let spec = OwnerSpec {
        session: session.clone(),
        socket: socket.clone(),
        socket_is_derived: true,
        state: Some(home.state_dir()),
        term: None,
        initial_host_colors: None,
        terminal_reap_grace: Some(std::time::Duration::from_secs(30)),
        exit_with_pid: None,
        install_key: None,
        // An owner this call starts serves chief.engine.* and chief.stop
        // through the home's brain.
        chief_tools_socket: Some(home.root.join("optchat/tools.sock")),
        // ...and runs the brains of the home's other Chiefs.
        chief_brains: brains_value(home),
        websocket: None,
        carried_env: Vec::new(),
        take_over_from: None,
    };
    let progress = RestoreProgress::silent();
    match ensure_owner(&spec, Some(&session), Instant::now() + ENSURE_DEADLINE, &progress) {
        Ok(Ensured::Running(_)) => {}
        Ok(Ensured::Started(owner)) => {
            eprintln!(
                "cmux: {}",
                m.started_daemon
                    .replace("{session}", &session)
                    .replace("{pid}", &owner.pid.to_string())
            );
        }
        Err(error) => return Err(m.daemon_failed.replace("{why}", ensure_error(&error))),
    }
    if brain_running(&home.host_lock()) {
        return Ok(socket);
    }
    let brain = brain_binary().ok_or_else(|| m.no_brain.to_owned())?;
    let mut link = Link::connect(&socket, true).map_err(|e| e.to_string())?;
    let user = full_name();
    ensure_conversation(&mut link, &user).map_err(|e| e.to_string())?;
    let token = link
        .command("conversation-agent-token", json!({"participant": "agent_mux"}))
        .map_err(|e| e.to_string())?;
    let token = token.get("token").and_then(Value::as_str).unwrap_or_default();
    write_token(&home.token_file(), token).map_err(|e| e.to_string())?;
    if home.app_acpmux.is_some() {
        // The app's daemon runs the Chief, as when the app's Home starts it;
        // the brain only waits for it (supervised), so it is started here.
        start_app_acpmux(home);
    }
    let pid = spawn_brain(&brain, home, &socket, &user).map_err(|e| e.to_string())?;
    match &home.app_acpmux {
        // The app's Home keeps a brain marked as on its acpmux, and restarts
        // any other (ChiefAppAcpmuxMove.plan).
        Some(app) => {
            if let Err(error) = std::fs::write(home.acpmux_mark(), acpmux_mark_text(pid, app)) {
                eprintln!("cmux: {}: {error}", home.acpmux_mark().display());
            }
        }
        // On the home's own daemon: an earlier mark would name another brain.
        None => {
            let _ = std::fs::remove_file(home.acpmux_mark());
        }
    }
    eprintln!(
        "cmux: {}",
        m.started_brain
            .replace("{home}", &home.root.display().to_string())
            .replace("{pid}", &pid.to_string())
    );
    Ok(socket)
}

fn ensure_error(error: &EnsureError) -> &'static str {
    match error {
        EnsureError::Spawn(_) => "it could not be started",
        EnsureError::NotReady => "it did not become ready in time",
        EnsureError::RestoreTimeout => "it did not finish restoring its session in time",
        EnsureError::Busy => "it refused every connection at its connection limit",
        EnsureError::WrongOwner => "another program serves its socket",
        EnsureError::DifferentSession => "another session serves its socket",
        EnsureError::DifferentState => "its running owner serves a deleted or replaced home",
        EnsureError::InvalidIdentity | EnsureError::UnsupportedProtocol => {
            "it speaks another protocol version"
        }
    }
}

/// `CMUX_TUI_CHIEF_BRAINS` for an owner this call starts (cmux-tui-core
/// chief_brains): the same brain executable, this home, and this `cmux`'s
/// directory first on the brains' `PATH`.
fn brains_value(home: &ChiefHome) -> Option<String> {
    let executable = std::path::absolute(brain_binary()?).ok()?;
    let bin_dir = std::env::current_exe().ok().and_then(|exe| exe.parent().map(Path::to_path_buf));
    // The person's PATH (a login shell's): the brains find the harnesses
    // this terminal finds. Whoever first starts the owner sets it for every
    // brain until the owner restarts (a venv or direnv entry included); the
    // daemon keeps only absolute entries.
    let path = std::env::var("PATH").ok().filter(|p| !p.is_empty());
    let value = serde_json::json!({"executable": executable, "home": home.root,
        "app": {
            "bin_dir": bin_dir,
            "path": path,
            "memory_review": std::env::var("OPTCHAT_MEMORY_REVIEW").ok(),
            "memory_review_model": std::env::var("OPTCHAT_MEMORY_REVIEW_MODEL").ok(),
        }
    });
    Some(value.to_string())
}

/// Whether a brain holds the home's lock (`flock`, as optchat-chief's
/// lock.rs takes it). A missing or unlockable file means no brain.
pub(super) fn brain_running(lock: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::fd::AsRawFd;
        let Ok(file) = OpenOptions::new().read(true).open(lock) else { return false };
        // SAFETY: flock on a descriptor this function owns; it is released
        // when `file` drops.
        let taken = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        taken != 0
    }
    #[cfg(not(unix))]
    {
        let _ = lock;
        false
    }
}

/// `CMUX_CHIEF_BRAIN_BIN` (or the app's `CMUX_NEXT_MUX_HOST`), the
/// `optchat-chief` next to this `cmux` (an app bundle's `Resources/bin`),
/// else one on `PATH`.
pub(in crate::cli) fn brain_binary() -> Option<PathBuf> {
    for key in ["CMUX_CHIEF_BRAIN_BIN", "CMUX_NEXT_MUX_HOST"] {
        if let Some(path) = std::env::var_os(key).filter(|v| !v.is_empty()).map(PathBuf::from) {
            return path.is_file().then_some(path);
        }
    }
    sibling_or_path("optchat-chief")
}

fn sibling_or_path(name: &str) -> Option<PathBuf> {
    let beside = std::env::current_exe().ok().and_then(|exe| Some(exe.parent()?.join(name)));
    let on_path = std::env::var_os("PATH")
        .map(|paths| std::env::split_paths(&paths).map(|dir| dir.join(name)).collect::<Vec<_>>())
        .unwrap_or_default();
    beside.into_iter().chain(on_path).find(|path| path.is_file())
}

/// The Chief conversation exists, created with the app's request if not.
fn ensure_conversation(link: &mut Link, user: &str) -> Result<(), LinkError> {
    let listed = link.call("conversation.list", json!({}), None)?;
    let conversations = listed.as_array().cloned().unwrap_or_default();
    if super::link::select_chief(&conversations).is_some() {
        return Ok(());
    }
    link.command(
        "conversation-create",
        json!({
            "idempotency_key": CREATE_KEY,
            "actor": "user_local",
            "title": CHIEF_TITLE,
            "participants": [
                {"id": "user_local", "kind": "human", "display_name": user},
                {"id": "agent_mux", "kind": "agent", "display_name": CHIEF_TITLE,
                 "agent_class": "mux", "acp_session": "mux"},
            ],
        }),
    )
    .map(|_| ())
}

/// Created 0600 from the start, so the token is never readable by others.
fn write_token(path: &Path, token: &str) -> std::io::Result<()> {
    use std::io::Write;
    let _ = std::fs::remove_file(path);
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path)?.write_all(token.as_bytes())
}

/// The brain detached in its own session, its output appended to
/// `host.log`, with the app's environment for it.
fn spawn_brain(brain: &Path, home: &ChiefHome, socket: &Path, user: &str) -> std::io::Result<u32> {
    let log = OpenOptions::new().create(true).append(true).open(home.host_log())?;
    // The account's home (the user database), not the caller's HOME: a job
    // runner's own HOME made the brain miss the person's harness settings
    // (the daemon's brains do the same, c47dd2fd0112).
    let user_home = cmux_tui_core::chief_brains::account_home()
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(PathBuf::from))
        .unwrap_or_default();
    let search_path = brain_search_path(&user_home, true)?;
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    let mut command = Command::new(brain);
    command
        .arg("host")
        .arg("--daemon-socket")
        .arg(socket)
        .arg("--mux-home")
        .arg(&home.root)
        .env_clear()
        // The harness logins and settings (never logged), then the brain's
        // own values, which win.
        .envs(std::env::vars_os().filter(|(name, _)| name.to_str().is_some_and(brain_env_allowed)))
        .env("PATH", search_path)
        .env("HOME", &user_home)
        .env("MUX_AGENT_TOKEN_FILE", home.token_file())
        .env("MUX_HOST_LOG", home.host_log())
        .env("MUX_USER_NAME", user)
        .env("MUX_CHIEF_TITLE", CHIEF_TITLE)
        .env("CMUX_SOCKET_PATH", home.root.join("state/app.sock"))
        .env("CMUX_APP_DAEMON_SOCKET", home.root.join("state/app-daemon.sock"))
        .stdin(Stdio::null())
        .stdout(log.try_clone()?)
        .stderr(log);
    for (key, value) in brain_acpmux_env(home, uid) {
        match value {
            Some(value) => command.env(key, value),
            None => command.env_remove(key),
        };
    }
    if let Some(acpmux) = sibling_or_path("acpmux") {
        command.env("ACPMUX_BIN", acpmux);
    }
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        // SAFETY: setsid(2) is async-signal-safe and touches no Rust state in
        // the post-fork child: the brain outlives this CLI and its terminal.
        unsafe {
            command.pre_exec(|| {
                libc::setsid();
                Ok(())
            });
        }
    }
    let mut child = command.spawn()?;
    let pid = child.id();
    // It serves more than the chat whose agent may have started it.
    if let Err(e) = cmux_process::chat_scope::move_out(pid, "cmux-chief-brain") {
        eprintln!("cmux chief: the brain stays in the scope of the chat that started it: {e}");
    }
    // Reap it if it exits while this CLI still runs (a second brain exits 0).
    let _ = std::thread::Builder::new().name("chief-brain-reaper".into()).spawn(move || {
        let _ = child.wait();
    });
    Ok(pid)
}

/// The brain's `PATH`: this `cmux`'s folder, the person's tool folders, the
/// system's, then (`with_caller`) the caller's `PATH`.
fn brain_search_path(user_home: &Path, with_caller: bool) -> std::io::Result<std::ffi::OsString> {
    let mut path_dirs: Vec<PathBuf> = std::env::current_exe()
        .ok()
        .and_then(|e| e.parent().map(Path::to_path_buf))
        .into_iter()
        .collect();
    path_dirs
        .extend(["bin", ".local/bin", ".bun/bin", ".cargo/bin"].iter().map(|d| user_home.join(d)));
    path_dirs.extend(
        ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            .map(PathBuf::from),
    );
    // The caller's PATH after the bundled and usual tool directories.
    if let Some(path) = std::env::var_os("PATH").filter(|_| with_caller) {
        path_dirs.extend(std::env::split_paths(&path));
    }
    std::env::join_paths(path_dirs).map_err(std::io::Error::other)
}

/// The brain's acpmux variables (None: removed), as the app's Home gives
/// them (cmux-home-rules `chief_brain::host::environment`): on the app's
/// acpmux the brain is supervised, waiting for that daemon and never starting
/// or stopping it; else the home's own daemon, which the brain starts.
pub(super) fn brain_acpmux_env(home: &ChiefHome, uid: u32) -> Vec<(&'static str, Option<String>)> {
    let path = |p: PathBuf| Some(p.display().to_string());
    let supervised = home.app_acpmux.is_some().then(|| "1".to_owned());
    vec![
        ("ACPMUX_HOME", path(home.acpmux_home())),
        ("ACPMUX_SOCKET", path(home.acpmux_socket(uid))),
        ("OPTCHAT_ACPMUX_SUPERVISED", supervised),
        // One Chief home's own daemon for its named Chiefs; never the app's.
        ("OPTCHAT_ACPMUX_SHARED", None),
    ]
}

/// `chief_home::acpmux::mark_text` (cmux-home-rules): pid, then the home.
fn acpmux_mark_text(pid: u32, app_acpmux: &Path) -> String {
    format!("{pid}\n{}\n", app_acpmux.display())
}

/// `acpmux daemon start` in the app's acpmux home: starts it unless one runs
/// and waits until it takes clients. A failure is reported; the supervised
/// brain then waits for the daemon the app starts.
fn start_app_acpmux(home: &ChiefHome) {
    let Some(acpmux) = sibling_or_path("acpmux") else {
        eprintln!("cmux: no acpmux next to cmux or on PATH; the Chief waits for the app's");
        return;
    };
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    let user_home = cmux_tui_core::chief_brains::account_home()
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(PathBuf::from))
        .unwrap_or_default();
    let _ = std::fs::create_dir_all(home.acpmux_home());
    let mut command = cmux_process::Command::new(&acpmux);
    command.env_clear();
    // The person's identity and locale only, with the brain's PATH: no
    // terminal's venv, `CMUX_*` or secrets reach the machine's daemon.
    for key in ["USER", "LOGNAME", "SHELL", "TMPDIR", "LANG"] {
        if let Some(value) = std::env::var_os(key) {
            command.env(key, value);
        }
    }
    if let Ok(path) = brain_search_path(&user_home, false) {
        command.env("PATH", path);
    }
    let status = command
        .args(["daemon", "start"])
        .current_dir(home.acpmux_home())
        .env("HOME", &user_home)
        .env("ACPMUX_HOME", home.acpmux_home())
        .env("ACPMUX_SOCKET", home.acpmux_socket(uid))
        // The built-in Chief presets' home, as the app starts it (#22900).
        .env("ACPMUX_CHIEF_MUX_HOME", &home.root)
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        .status();
    match status {
        Ok(status) if status.success() => {}
        Ok(status) => eprintln!("cmux: acpmux daemon start: {status}"),
        Err(error) => eprintln!("cmux: acpmux daemon start: {error}"),
    }
}

/// The environment a Chief brain gets from whoever starts it, the same
/// for the CLI and the app (HomeBrainHost.childEnvironment): the user's
/// identity and locale, the model harnesses' logins and settings, and the
/// brain's own `MUX_*`, `OPTCHAT_*` and `CMUX_*` settings. Nothing else
/// passes, so a shell's unrelated secrets stay out of the brain.
pub(super) fn brain_env_allowed(name: &str) -> bool {
    const NAMES: &[&str] = &[
        "HOME",
        "USER",
        "LOGNAME",
        "SHELL",
        "TMPDIR",
        "LANG",
        "TERM",
        "CLAUDE_CODE_OAUTH_TOKEN",
        "CLAUDE_CONFIG_DIR",
        "CODEX_HOME",
        "OPENAI_API_KEY",
        "OPENAI_BASE_URL",
        "SSH_AUTH_SOCK",
    ];
    const PREFIXES: &[&str] = &["LC_", "ANTHROPIC_", "MUX_", "OPTCHAT_", "CMUX_", "ACPMUX_"];
    NAMES.contains(&name) || PREFIXES.iter().any(|prefix| name.starts_with(prefix))
}

/// The user's full name (`id -F` on macOS), else the login name: the name
/// the app and the brain give `user_local`.
fn full_name() -> String {
    let out = Command::new("/usr/bin/id").arg("-F").output();
    if let Ok(out) = out
        && out.status.success()
    {
        let name = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        if !name.is_empty() {
            return name;
        }
    }
    std::env::var("USER").unwrap_or_else(|_| "user".into())
}
