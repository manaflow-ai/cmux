//! Starting the Codex pool's keeper as no chat's process (`codex_pool.rs`).
//!
//! The first relay that finds no server starts one, and that server then serves every chat of
//! its launch. A keeper that stayed the relay's child would end with that one chat: a host ends
//! what runs under it, by parent, when its chat is hibernated, stopped or closed
//! (`agent_host/tree.rs` `descendants`; a session of its own changes no parent), and the idle
//! pass keeps a harness up while a process it does not know runs under it
//! (`hub/idle_census.rs`). So the relay runs `acpmux codex-pool-start SOCKET -- PROGRAM ARGS`,
//! which starts the keeper, prints its pid and exits: the keeper's parent is the system's from
//! then on, and it is under no chat's host. The relay reaps the starter and knows the keeper by
//! that pid until it listens.

use anyhow::{Context as _, Result, anyhow};
use std::collections::BTreeMap;
use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};
use std::time::Duration;

use super::SERVE_ARG;
use super::children::ended_within;

/// The keeper's starter: `acpmux codex-pool-start SOCKET -- PROGRAM ARGS`.
pub const START_ARG: &str = "codex-pool-start";
/// The longest the relay waits for the starter to name the keeper it started.
const STARTER_WAIT: Duration = Duration::from_secs(5); // timeout: starter must report the keeper or release the launch
/// Why the keeper outlives the [`cmux_process::Child`] of the starter that started it.
const KEEPER_OUTLIVES: &str =
    "the pool's keeper serves every chat of its launch and outlives the relay that asked for it";

/// Start the keeper of `socket` through its starter, with the server env only, in a session of
/// its own (and on Linux a scope of its own in the sessions slice): the keeper's pid. By the
/// time this returns the starter has ended, so the keeper is no process of this chat.
pub(super) fn start_keeper(
    socket: &Path,
    program: &str,
    launch: &[String],
    server_env: &BTreeMap<String, String>,
) -> Result<u32> {
    let me = crate::self_command::SelfCommand::current()?;
    let mut words: Vec<OsString> =
        vec![START_ARG.into(), socket.into(), "--".into(), program.into()];
    words.extend(launch.iter().map(OsString::from));
    let log = crate::home_fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(socket.with_extension("log"))?;
    // The keeper is shared by every chat of the host: a lane chat's HOME and LANE_* env are not its own.
    let mut server_env = server_env.clone();
    let (lane_keys, real_home) = crate::config::lane_env_reset(|k| server_env.get(k).cloned());
    if let Some(home) = real_home {
        server_env.insert("HOME".into(), home.to_string_lossy().into_owned());
    }
    for k in lane_keys {
        server_env.remove(*k);
    }
    let server_env = &server_env;
    let home = server_env.get("HOME").map(PathBuf::from).filter(|h| h.is_dir());
    let build = |argv: Vec<OsString>| -> Result<cmux_process::Command> {
        let (first, rest) = argv.split_first().ok_or_else(|| anyhow!("empty command"))?;
        let mut cmd = cmux_process::Command::new(first);
        cmd.args(rest)
            .env_clear()
            .envs(server_env)
            .current_dir(home.clone().unwrap_or_else(|| PathBuf::from("/")))
            .stdin(cmux_process::Stdio::null())
            .stdout(cmux_process::Stdio::piped())
            .stderr(log.try_clone()?)
            .new_session();
        Ok(cmd)
    };
    let own = me.args(&words);
    let own: Vec<OsString> = std::iter::once(me.exe.clone().into_os_string()).chain(own).collect();
    #[cfg(target_os = "linux")]
    if let Some(runner) = crate::session_scope::scope_runner() {
        let unit = format!(
            "acpmux-codex-pool-{}-{}",
            socket.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default(),
            std::process::id()
        );
        let mut argv: Vec<OsString> = vec![
            runner.into(),
            "--user".into(),
            "--scope".into(),
            "--quiet".into(),
            "--collect".into(),
            format!("--slice={}", crate::session_scope::SESSIONS_SLICE).into(),
            format!("--unit={unit}").into(),
            "--".into(),
        ];
        argv.extend(own.iter().cloned());
        // `systemd-run --scope` execs the starter in the new scope, and the keeper it starts
        // stays there. No scope (no user manager) names no keeper: start it without one.
        if let Ok(keeper) = build(argv).and_then(|mut cmd| started(&mut cmd)) {
            return Ok(keeper);
        }
        // In this chat's scope it would end with this chat: the chat runs its own instead.
        anyhow::ensure!(
            cmux_process::chat_scope::of(std::process::id()).is_none(),
            "the shared Codex app-server got no scope of its own"
        );
    }
    started(&mut build(own)?)
}

/// Run the starter `cmd` to its end and read the keeper's pid from what it printed. A starter
/// still running at [`STARTER_WAIT`] is ended and reaped by its drop.
pub(super) fn started(cmd: &mut cmux_process::Command) -> Result<u32> {
    let mut starter = cmd.spawn().context("start the shared Codex app-server")?;
    anyhow::ensure!(
        ended_within(&mut starter, STARTER_WAIT) == Some(true),
        "the shared Codex app-server's starter did not end within {} s",
        STARTER_WAIT.as_secs()
    );
    let mut said = String::new();
    if let Some(out) = starter.stdout.take() {
        // One line, so the read ends with it and never waits on another holder of the pipe.
        std::io::BufRead::read_line(&mut std::io::BufReader::new(out), &mut said)?;
    }
    said.trim()
        .parse()
        .map_err(|_| anyhow!("the shared Codex app-server's starter named no keeper"))
}

/// Whether the keeper `pid` still runs (signal 0). The keeper is no child of the relay, so the
/// relay cannot wait on it: this is how it hears that a keeper ended before it listened. One
/// that ended and was not reaped yet (a zombie) reads as ended too.
pub(super) fn runs(pid: u32) -> bool {
    cmux_process::pid::running(pid)
}

/// `acpmux codex-pool-start SOCKET -- PROGRAM ARGS`: start `acpmux codex-pool-serve` with the
/// same words, this process's env and folder and the socket's log, in a session of its own;
/// print its pid and exit.
pub(super) fn start_main(args: &[OsString]) -> Result<()> {
    use std::io::Write as _;
    let socket = PathBuf::from(
        args.first().ok_or_else(|| anyhow!("usage: acpmux {START_ARG} SOCKET -- PROGRAM ARGS"))?,
    );
    let log = crate::home_fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(socket.with_extension("log"))?;
    let words: Vec<&OsStr> = std::iter::once(OsStr::new(SERVE_ARG))
        .chain(args.iter().map(OsString::as_os_str))
        .collect();
    let mut keeper = crate::self_command::SelfCommand::current()?
        .process_command(&words)
        .stdin(cmux_process::Stdio::null())
        .stdout(log.try_clone()?)
        .stderr(log)
        .new_session()
        .spawn()
        .context("start the shared Codex app-server's keeper")?;
    keeper.detach(KEEPER_OUTLIVES);
    writeln!(std::io::stdout(), "{}", keeper.id())?;
    Ok(())
}
