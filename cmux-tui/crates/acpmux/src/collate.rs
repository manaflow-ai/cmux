//! Collation of agents' intents across every session on this machine (RFD collate-agent-intents,
//! slice 1): one `git fetch` or `git ls-remote` runs for many agents asking for the same thing, and
//! whole-tree searches and history scans take turns under a per-machine budget.
//!
//! Why: on 2026-11-30 a laptop running a few dozen agent sessions made 43 network git calls in
//! 30 s, ran `git log --all -- PATH` walks and tree-wide `ugrep` sweeps side by side (one left
//! running 23 h), and every agent did its own copy of the same work. Leo: "cmux needs to improve
//! and collate these too. if it's an agent app, it should be able to make agents' intents more
//! efficient".
//!
//! How it sees the calls: a session acpmux starts with the feature on gets
//! `$ACPMUX_HOME/collate-shims` first on its `PATH` ([`session_path`]), the way the exec router
//! puts its own shims there (`placement/exec_router.rs`). So every process of the session sees
//! them, whatever harness or script started it: Claude Code's and Codex's shells, a tool's
//! Python, a `make`. Each shim is a few lines of `sh` ([`shim_script`]). The `git` shim passes
//! straight to the real `git` unless one of its words is a subcommand collated here; the search
//! shims (`rg`, `ugrep`, `ug`, `find`) always ask [`shim_main`], which passes through anything
//! that is not a walk of a whole tree.
//!
//! The shim runs `acpmux run-vm --shim collate-PROGRAM -- ARGS` (the exec router's shim entry).
//!
//! What it does, by intent ([`classify`]):
//! - **Fetch** (`git fetch`): one fetch per repository at a time (an `flock` keyed by the
//!   repository's common git dir, so every worktree shares it). A caller that waited while the
//!   same fetch ran (same repository, remote, refspecs and options; `-q`/`-v`/`--progress`
//!   aside), or asks within [`FETCH_TTL_ENV`] seconds (default 0) of one that succeeded, takes
//!   its result: its exit, its output, and its `FETCH_HEAD` written back into the caller's own
//!   git dir, so `git fetch origin X && git rev-parse FETCH_HEAD` still means X. A fetch that
//!   began after the caller asked is shared even when it failed (it saw the remote later than the
//!   caller asked, so it is as fresh); an older failure is never reused.
//! - **List remote** (`git ls-remote`): the same, keyed by the URL when it is one, else by the
//!   repository and its arguments; output kept for [`LS_REMOTE_TTL_ENV`] seconds (default 0).
//!
//! Both windows default to 0: only a run that began after the caller asked answers it, so no
//! caller ever sees an older remote than its own call would have. Measured on a fleet Mac (10
//! agents, 4 rounds, the remote moving before each, `scripts/measure/collate-agents.py`): 80
//! network reads became 21 that way and every worktree ended on the newest commit; a 30 s window
//! made it 2, but left all 10 behind a remote that moved inside the window.
//! - **Scan** (a search over a whole checkout or more, a `git log`/`rev-list` over all of history
//!   or a path's history): at most [`SCAN_SLOTS_ENV`] (default a quarter of the cores, at least 2)
//!   run at once on this machine; the rest wait their turn, then run. The slot is an `flock` the
//!   program itself holds (its descriptor is inherited across `exec`), so it is released when the
//!   scan ends, however it ends, and no acpmux process stays behind. A scan also gets a CPU-time
//!   limit ([`SCAN_CPU_ENV`], default 1800 CPU-seconds), so a runaway walk ends instead of running
//!   for a day.
//! - **GitHub read** (slice 2, `gh.rs`; a `gh api` GET, or `gh pr|issue|run|repo|release`
//!   `view|list|checks|diff`, printed to a pipe, not a terminal): one in flight answers every
//!   identical one, keyed by the identity, the repository and the words; a plain `gh api` GET is
//!   kept with its `ETag` and asked again with `If-None-Match`, so a `304` (no rate limit spent)
//!   replays the kept body.
//! - **History walk** (slice 3): a `git log`/`rev-list`/`whatchanged` walk is cached by its exact
//!   words, repository configuration and every ref tip. A ref move changes the key, while
//!   repeated polls of an unchanged checkout reuse the completed walk and its scan slot.
//! - Anything else, and anything that writes, runs as asked. Only reads are ever shared.
//!
//! Every decision is a row in `<cache dir>/acpmux/collate/ledger.jsonl`, stamped with the session
//! that asked; `acpmux collate stats` counts requested against executed by kind, and `--by-session`
//! (slice 4) what each session ran, was saved, waited and spent in CPU. `acpmux info` carries the
//! session's own as `collate` while the feature is on. [`SETTING_SCAN_SLOTS`] and
//! [`SETTING_SCAN_CPU`] cap the scan budget from Settings; the environment variables beat them.
//!
//! Off by default; `agents.collate.enabled` turns it on. [`KILL_ENV`] `0` turns it off and `1`
//! on, over the setting, also for shims already on a running session's `PATH`. Fails open: any
//! error of its own runs the command as asked.

use std::path::{Path, PathBuf};
use std::time::Duration;

use serde_json::{Value, json};

mod gh;
mod intent;
mod shared;

pub use gh::*;
#[cfg(test)]
use intent::stdin_is_data;
pub use intent::*;
pub use shared::*;

/// The subcommand for `stats` and `install`.
pub const SUBCOMMAND: &str = "collate";
/// A shim runs `acpmux run-vm --shim collate-PROGRAM -- ARGS`: the exec router's shim entry, which
/// hands a program with this prefix to [`shim_main`].
pub const SHIM_PREFIX: &str = "collate-";
/// The setting that turns it on (off unless explicitly `true`).
pub const SETTING_ENABLED: &str = "agents.collate.enabled";
/// The switch, over the setting: `0` (or `false`, `off`, `no`) off, `1` (or `true`, `on`, `yes`) on.
pub const KILL_ENV: &str = "ACPMUX_COLLATE";
/// Set on every command collation decided, so a nested call through a shim runs as asked.
pub const DONE_ENV: &str = "CMUX_COLLATED";
/// Seconds a successful fetch is shared with a later caller (`0`: only one that began after it asked).
pub const FETCH_TTL_ENV: &str = "ACPMUX_COLLATE_FETCH_TTL_S";
/// Milliseconds a fetch or list waits, from its own ask, before it runs, so callers asking at
/// nearly the same moment share it (`0`: none).
pub const GATHER_ENV: &str = "ACPMUX_COLLATE_GATHER_MS";
/// Seconds a successful `ls-remote` answer is kept.
pub const LS_REMOTE_TTL_ENV: &str = "ACPMUX_COLLATE_LS_REMOTE_TTL_S";
/// The setting for how many scans may run at once on this machine (unset or 0: the default).
pub const SETTING_SCAN_SLOTS: &str = "agents.collate.scanSlots";
/// The setting for the CPU-seconds one scan may use (0: no limit).
pub const SETTING_SCAN_CPU: &str = "agents.collate.scanCpuSeconds";
/// How many scans may run at once on this machine (over [`SETTING_SCAN_SLOTS`]).
pub const SCAN_SLOTS_ENV: &str = "ACPMUX_COLLATE_SCAN_SLOTS";
/// The CPU-seconds one scan may use (`0`: no limit; over [`SETTING_SCAN_CPU`]).
pub const SCAN_CPU_ENV: &str = "ACPMUX_COLLATE_SCAN_CPU_S";
/// The shim folder's name under `$ACPMUX_HOME`.
pub const SHIM_DIR: &str = "collate-shims";
/// The shim folder a shim was written in, which it hands acpmux: the folder it leaves off `PATH`
/// whatever `ACPMUX_HOME` the caller has.
pub const SHIM_DIR_ENV: &str = "CMUX_COLLATE_SHIM_DIR";
/// The programs that get a shim.
pub const SHIMMED: &[&str] = &["git", "gh", "rg", "ugrep", "ug", "find"];
/// The `git` subcommands the `git` shim hands to acpmux; every other `git` call never starts it.
pub const GIT_WORDS: &[&str] = &["fetch", "ls-remote", "log", "rev-list", "whatchanged"];

const DEFAULT_FETCH_TTL_S: u64 = 0;
const DEFAULT_LS_REMOTE_TTL_S: u64 = 0;
/// Agents polling together ask within tens of milliseconds of each other; a network read takes
/// hundreds.
const DEFAULT_GATHER_MS: u64 = 100;
const DEFAULT_SCAN_CPU_S: u64 = 1800;
/// The longest a caller waits for another's fetch or list before it runs its own beside it.
const LOCK_WAIT: Duration = Duration::from_secs(900);
/// The longest a scan waits for a slot before it runs anyway (fail open).
const SLOT_WAIT: Duration = Duration::from_secs(30);
/// The most output one shared result keeps; a bigger one is not shared.
const MAX_KEPT: usize = 4 << 20;
/// A depth limit at or under this keeps a search light.
const SHALLOW_DEPTH: u64 = 3;
/// A `git log -n N` at or under this is no history scan.
const SHORT_LOG: u64 = 1000;
/// The ledger is moved aside past this size.
const LEDGER_MAX: u64 = 8 << 20;

/// Whether the feature is on for `doc` and the switch's value `env`.
pub(crate) fn enabled_with(doc: Option<&Value>, env: Option<&str>) -> bool {
    match env.map(|v| v.trim().to_ascii_lowercase()).as_deref() {
        Some("0" | "false" | "off" | "no") => return false,
        Some("1" | "true" | "on" | "yes") => return true,
        _ => {}
    }
    doc.and_then(|d| crate::user_settings::value(d, SETTING_ENABLED))
        .and_then(|v| v.as_bool())
        .unwrap_or(false)
}

/// Whether the feature is on now.
pub fn enabled() -> bool {
    let env = std::env::var(KILL_ENV).ok();
    if let Some(v) = env.as_deref()
        && matches!(
            v.trim().to_ascii_lowercase().as_str(),
            "0" | "false" | "off" | "no" | "1" | "true" | "on" | "yes"
        )
    {
        return enabled_with(None, Some(v));
    }
    let doc = match crate::user_settings::read() {
        crate::user_settings::Settings::Parsed(doc) => Some(doc),
        _ => None,
    };
    enabled_with(doc.as_ref(), env.as_deref())
}

/// The shim folder: `$ACPMUX_HOME/collate-shims`.
pub fn shim_dir() -> PathBuf {
    crate::config::home().join(SHIM_DIR)
}

fn sh_word(s: &str) -> String {
    format!("'{}'", s.replace('\'', r"'\''"))
}

/// The shim for `program`: `acpmux collate` (`bin`, absolute) when collation may apply, else the
/// real program with `dir` left off `PATH`.
pub fn shim_script(bin: &Path, dir: &Path, program: &str) -> String {
    let bin = sh_word(&bin.to_string_lossy());
    let dir_w = sh_word(&dir.to_string_lossy());
    let prog = sh_word(program);
    let gate = format!(
        "[ -z \"${{{DONE_ENV}:-}}\" ] && [ \"${{{KILL_ENV}:-}}\" != 0 ] && [ \"${{{KILL_ENV}:-}}\" != off ] && [ \"${{{KILL_ENV}:-}}\" != false ]"
    );
    let shim_prog = sh_word(&format!("{SHIM_PREFIX}{program}"));
    let to_acpmux =
        format!("{SHIM_DIR_ENV}={dir_w} exec {bin} run-vm --shim {shim_prog} -- \"$@\"");
    let decide = if program == "git" {
        let words = GIT_WORDS.join("|");
        format!(
            "if {gate}; then\n\
             \x20 for _a in \"$@\"; do\n\
             \x20   case $_a in {words}) {to_acpmux};; esac\n\
             \x20 done\n\
             fi\n"
        )
    } else if program == "gh" {
        let groups = GH_GROUPS.join("|");
        let reads = GH_READS.join("|");
        format!(
            "if {gate}; then\n\
             \x20 case ${{1:-}} in\n\
             \x20   api) {to_acpmux};;\n\
             \x20   {groups}) case ${{2:-}} in {reads}) {to_acpmux};; esac;;\n\
             \x20 esac\n\
             fi\n"
        )
    } else {
        format!("if {gate}; then\n\x20 {to_acpmux}\nfi\n")
    };
    format!(
        "#!/bin/sh\n\
         # acpmux collate shim for {program} (written by acpmux; `acpmux collate stats` counts what\n\
         # it shared). ACPMUX_COLLATE=0 turns it into a plain pass-through.\n\
         {decide}\
         _d={dir_w}\n\
         _p=\n\
         _ifs=$IFS\n\
         set -f\n\
         IFS=:\n\
         for _e in $PATH; do\n\
         \x20 [ \"$_e\" = \"$_d\" ] || _p=\"${{_p:+$_p:}}$_e\"\n\
         done\n\
         IFS=$_ifs\n\
         set +f\n\
         PATH=$_p\n\
         export PATH\n\
         exec {prog} \"$@\"\n"
    )
}

/// Writes every shim into `dir` for `bin`, leaving one that already reads the same alone.
pub fn install(dir: &Path, bin: &Path) -> std::io::Result<()> {
    crate::home_fs::create_dirs(dir)?;
    for program in SHIMMED {
        let path = dir.join(program);
        let want = shim_script(bin, dir, program);
        if std::fs::read_to_string(&path).is_ok_and(|have| have == want) {
            continue;
        }
        let tmp = dir.join(format!(".{program}.{}", std::process::id()));
        crate::home_fs::write(&tmp, &want)?;
        #[cfg(unix)]
        crate::home_fs::set_mode(&tmp, 0o755)?;
        crate::home_fs::rename(&tmp, &path)?;
    }
    Ok(())
}

/// The `PATH` a session acpmux starts gets: the collate shims first, when the feature is on and
/// the shims are written. `None` keeps the session's `PATH` as it was.
pub fn session_path(current: &str) -> Option<String> {
    if !enabled() {
        return None;
    }
    let dir = shim_dir();
    let bin = crate::cli_caller::own_bin().or_else(|| std::env::current_exe().ok())?;
    if let Err(e) = install(&dir, &bin) {
        tracing::warn!(error = %e, dir = %dir.display(), "collate: shims not written");
        return None;
    }
    Some(crate::placement::exec_router::prepend(current, &dir))
}

/// `acpmux run-vm --shim collate-PROGRAM -- ARGS`: what a shim runs. The exit code the caller reads.
/// It runs after the CLI's start has dropped this process's cmux launch credentials from the
/// environment (`cli/entry.rs`), so a program it passes through does not see them; `git`, `rg`,
/// `ugrep` and `find` read none of them.
pub fn shim_main(program: &str, args: &[String]) -> i32 {
    let path = std::env::var("PATH").unwrap_or_default();
    let mut path_env = crate::placement::exec_router::strip(&path, &shim_dir().to_string_lossy());
    if let Ok(written_in) = std::env::var(SHIM_DIR_ENV) {
        path_env = crate::placement::exec_router::strip(&path_env, &written_in);
    }
    // The real program, found on the PATH without the shims.
    let real = which(program, &path_env).unwrap_or_else(|| PathBuf::from(program));
    let real_s = real.to_string_lossy().into_owned();
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let dir = state_dir();
    let on = std::env::var_os(DONE_ENV).is_none() && enabled();
    let intent = if !on || dir.is_none() {
        Intent::Pass
    } else if program == "gh" {
        let git = which("git", &path_env).map(|p| p.to_string_lossy().into_owned());
        classify_gh(
            args,
            &cwd,
            &real_s,
            git.as_deref().unwrap_or("git"),
            &gh_identity(),
            stdout_is_tty(),
        )
    } else {
        classify(program, args, &cwd, &real_s)
    };
    let dir = dir.unwrap_or_default();
    if !matches!(intent, Intent::Pass) && crate::home_fs::create_dir_all(&dir, 0o700).is_err() {
        return pass(&real_s, args, &path_env);
    }
    match intent {
        Intent::Fetch {
            common,
            git_dir,
            key,
        } => fetch(
            &dir, &real_s, args, &cwd, &path_env, &common, &git_dir, &key,
        ),
        Intent::LsRemote { key } => ls_remote(&dir, &real_s, args, &cwd, &path_env, &key),
        Intent::HistoryScan { common, key } => {
            history(&dir, &real_s, args, &cwd, &path_env, &common, &key)
        }
        Intent::GhRead { key, revalidate } => {
            gh_read(&dir, &real_s, args, &cwd, &path_env, &key, revalidate)
        }
        Intent::Scan { what } => {
            let slots = scan_slots();
            let (slot, waited) = take_slot(&dir, slots, SLOT_WAIT);
            let outcome = if slot.is_some() { "ran" } else { "unbudgeted" };
            // The row is written when the scan ends, so it carries what the scan cost.
            let started = std::time::Instant::now();
            let cpu_before = children_cpu_ms();
            let code = run_scan(&real_s, args, &path_env, slot);
            record(
                &dir,
                with_cpu(
                    json!({"kind": "scan", "what": what, "program": program, "outcome": outcome,
                           "waitMs": waited.as_millis() as u64, "slots": slots,
                           "runMs": started.elapsed().as_millis() as u64, "exit": code}),
                    cpu_since(cpu_before),
                ),
            );
            code
        }
        _ => pass(&real_s, args, &path_env),
    }
}

/// `acpmux collate stats [--by-session] [--session ID] [--since-s N] [--json]` or `acpmux collate install` (write the shims,
/// print their folder, to put first on a `PATH` by hand).
pub fn cli_main(words: &[String]) -> anyhow::Result<()> {
    match words.first().map(String::as_str) {
        Some("stats") | None => {
            let json_out = words.iter().any(|w| w == "--json");
            let value_of = |flag: &str| {
                words
                    .iter()
                    .position(|w| w == flag)
                    .and_then(|i| words.get(i + 1))
            };
            let since = value_of("--since-s").and_then(|v| v.parse().ok());
            let session = value_of("--session").map(String::as_str);
            if session.is_some() || words.iter().any(|w| w == "--by-session") {
                return stats_by_session_main(since, session, json_out);
            }
            stats_main(since, json_out)
        }
        Some("install") => {
            let dir = shim_dir();
            let bin = crate::cli_caller::own_bin()
                .or_else(|| std::env::current_exe().ok())
                .unwrap_or_else(|| "acpmux".into());
            install(&dir, &bin).map_err(|e| {
                anyhow::anyhow!("collate: shims not written in {}: {e}", dir.display())
            })?;
            println!("{}", dir.display());
            Ok(())
        }
        Some(other) => {
            anyhow::bail!("collate: unknown {other:?}; the forms are `stats` and `install`")
        }
    }
}

/// `program` on `path`, the first executable file of that name.
fn which(program: &str, path: &str) -> Option<PathBuf> {
    if program.contains('/') {
        return Some(PathBuf::from(program));
    }
    // Never a collate shim, whichever acpmux home wrote it: a shim that found itself would run
    // itself again, forever.
    path.split(':')
        .filter(|d| !d.is_empty() && Path::new(d).file_name().is_none_or(|n| n != SHIM_DIR))
        .map(|d| Path::new(d).join(program))
        .find(|p| {
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::metadata(p)
                    .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
            }
            #[cfg(not(unix))]
            {
                p.is_file()
            }
        })
}

/// Runs `program args` as asked: on Unix this process becomes it (`exec_replace`, exactly this
/// environment with `path_env` as `PATH`), so stdin, the terminal and signals are the program's.
fn pass(program: &str, args: &[String], path_env: &str) -> i32 {
    #[cfg(unix)]
    {
        let real = which(program, path_env).unwrap_or_else(|| PathBuf::from(program));
        let env = std::env::vars_os()
            .filter(|(k, _)| k != "PATH")
            .chain([("PATH".into(), path_env.into())]);
        let e = cmux_process::exec_replace(
            &real,
            args,
            env.collect::<Vec<(std::ffi::OsString, std::ffi::OsString)>>(),
        );
        eprintln!("{program}: {e}");
        127
    }
    #[cfg(not(unix))]
    {
        match cmux_process::Command::new(program)
            .args(args)
            .env("PATH", path_env)
            .status()
        {
            Ok(s) => s.code().unwrap_or(1),
            Err(_) => 127,
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "collate_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "collate_gh_tests.rs"]
mod gh_tests;
