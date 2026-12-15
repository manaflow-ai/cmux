//! What runs on this machine: a program's `--version`, a profile's `auth.check`,
//! and how two versions compare. Blocking; the service calls these off the
//! async threads.

use std::collections::BTreeMap;
use std::io::Read;
use std::process::{Command, Stdio};
use std::sync::LazyLock;
use std::time::{Duration, Instant};
use wait_timeout::ChildExt;

// timeout: harness diagnostics are health-only; after this bound the child process group is
// cleaned up and the check reports an unknown/problem row. Agent starts do not depend on it.
const TIMEOUT: Duration = Duration::from_secs(10);

impl super::HarnessHealth {
    pub(super) fn refresh_outdated(&mut self) {
        let before = self.version.as_deref();
        let after = self.latest.as_deref();
        self.outdated =
            advanced(before, after) && compatible_update(self.package.as_deref(), before, after);
    }
}

pub(super) fn installed_program(s: &super::Subject) -> Option<String> {
    use std::path::Path;
    let mut found = if Path::new(&s.program).is_absolute() {
        Path::new(&s.program).is_file().then(|| s.program.clone())
    } else {
        crate::config::which(&s.program)
    };
    // pi-acp speaks the protocol, but invokes pi from its PATH. Never probe the
    // adapter as if it were the CLI or update a guessed target for an override.
    if s.family == "pi"
        && found.as_deref().is_some_and(|p| Path::new(p).file_name().is_some_and(|n| n == "pi-acp"))
        && !s.unresolved.iter().any(|key| matches!(key.as_str(), "PATH" | "PI_ACP_PI_COMMAND"))
    {
        let env = crate::login_env::effective_for(Some("pi"), &s.env);
        if !env.contains_key("PI_ACP_PI_COMMAND") {
            found = match s.env.get("PATH") {
                Some(path) => crate::config::which_in(path.as_ref(), "pi"),
                None => crate::config::which("pi"),
            };
        }
    }
    found
}

/// Runs `argv` with the login environment plus `env`, no input and a timeout.
/// Returns its exit status and output, or why it did not finish. The pipes
/// are read as the program writes, and a timeout ends its whole process
/// group, so a child that keeps the output open cannot hold the check.
pub(super) fn run(
    argv: &[String],
    env: &BTreeMap<String, String>,
    limit: Duration,
) -> Result<(bool, String), String> {
    run_for(argv, env, limit, None)
}

/// `run` with the login allow-list of the harness `family` (an auth check).
pub(super) fn run_for(
    argv: &[String],
    env: &BTreeMap<String, String>,
    limit: Duration,
    family: Option<&str>,
) -> Result<(bool, String), String> {
    // A sign-in check (`family` set) reads the user's credentials: none while
    // agent launches are off (cx-9ettq). `--version` checks still run.
    if family.is_some() && crate::launch_policy::agent_launch_disabled() {
        return Err(crate::launch_policy::DISABLED_MESSAGE.to_owned());
    }
    let (program, args) = argv.split_first().ok_or("no command")?;
    // A check runs unattended: no Touch ID or keychain credential helper (LAUNCH-NO-CREDENTIAL-PROMPTS).
    let env = &crate::unattended_credentials::guarded(env);
    let build = || {
        let mut cmd = Command::new(program);
        // The daemon starter's turn values are not this command's (config::TURN_SCOPED_ENV).
        for k in crate::config::inherited_caller_scoped_keys() {
            cmd.env_remove(k);
        }
        crate::login_env::apply_std_for(&mut cmd, family, Some(env));
        crate::config::scrub_nested_claude_env_for(&mut cmd, family);
        // A sign-in check never sees another harness's login (`agent/foreign_login.rs`).
        // What the check runs, by its command line or its label's canonical family.
        if let Some(family) = family {
            let runs = crate::agent::foreign_login::classify_command(argv, family);
            crate::agent::foreign_login::remove_foreign(&runs, Some(env), |key| {
                cmd.env_remove(key);
            });
        }
        cmd.envs(env).args(args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        cmd
    };
    // As an agent spawn: the login values this check's env plan takes (`login_env::ChildEnv`).
    let mut cmd = match family {
        Some(family) => {
            let mut plan = crate::login_env::ChildEnv {
                family,
                profile: Some(env),
                remote: false,
                explicit: None,
            };
            crate::login_env::build_ready_blocking(
                &mut plan,
                || Ok(build()),
                crate::agent::explicit_env,
                |e| e,
            )?
        }
        None => build(),
    };
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
    // A background check's or auto-update's run: at background priority (`background_cli`).
    if crate::background_cli::on_background_thread() {
        crate::background_cli::lower_at_exec_std(&mut cmd);
    }
    let mut child = cmd.spawn().map_err(|e| format!("{program}: {e}"))?;
    let (tx, rx) = std::sync::mpsc::channel();
    // Indexed so stdout reads first however the pipes close: a version on stdout wins over a
    // number in a stderr warning (OpenClaw's Node notice named Node's own version, 2026-12-14).
    for (index, pipe) in [
        child.stdout.take().map(|p| Box::new(p) as Box<dyn Read + Send>),
        child.stderr.take().map(|p| Box::new(p) as Box<dyn Read + Send>),
    ]
    .into_iter()
    .enumerate()
    .filter_map(|(index, pipe)| pipe.map(|pipe| (index, pipe)))
    {
        let tx = tx.clone();
        std::thread::spawn(move || {
            let mut pipe = pipe;
            let mut out = Vec::new();
            // Keep the first 64 KiB, and keep reading so the program never waits on a full pipe.
            let _ = (&mut pipe).take(64 * 1024).read_to_end(&mut out);
            let _ = std::io::copy(&mut pipe, &mut std::io::sink());
            let _ = tx.send((index, out));
        });
    }
    drop(tx);
    let started = Instant::now();
    let did_not_finish = || format!("`{}` did not finish in {}s", argv.join(" "), limit.as_secs());
    // Woken by the child's exit (SIGCHLD), not a polling tick.
    let status = match child.wait_timeout(limit) {
        Ok(Some(status)) => status,
        Ok(None) => {
            end_group(&mut child);
            return Err(did_not_finish());
        }
        Err(e) => return Err(e.to_string()),
    };
    let mut parts: [Option<Vec<u8>>; 2] = [None, None];
    for _ in 0..2 {
        match rx.recv_timeout(limit.saturating_sub(started.elapsed())) {
            Ok((index, part)) => parts[index] = Some(part),
            // Both pipes closed.
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
            // Something it started still holds the output.
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                end_group(&mut child);
                return Err(did_not_finish());
            }
        }
    }
    let mut text = Vec::new();
    for part in parts.into_iter().flatten() {
        // Each pipe is its own stream: end a control the first left open (ST) so it does not hide
        // the second's lines from the cleaned answer.
        if !text.is_empty() {
            text.extend_from_slice(b"\x1b\\\n");
        }
        text.extend(part);
    }
    Ok((status.success(), String::from_utf8_lossy(&text).into_owned()))
}

/// Ends `child` and everything in its process group.
fn end_group(child: &mut std::process::Child) {
    #[cfg(unix)]
    if let Ok(pid) = libc::pid_t::try_from(child.id()) {
        // SAFETY: signals the group this module made for the child.
        unsafe { libc::killpg(pid, libc::SIGKILL) };
    }
    let _ = child.kill();
    let _ = child.wait();
}

static VERSION: LazyLock<regex::Regex> = LazyLock::new(|| {
    regex::Regex::new(r"\d+\.\d+(?:\.\d+)?(?:-[0-9A-Za-z.]+)?").expect("version pattern") // crash-allow: constant pattern
});

/// The first version number in a `--version` answer (`codex-acp 0.3.1`,
/// `2.0.5 (Claude Code)`, `v1.2.3`).
pub fn parse_version(text: &str) -> Option<String> {
    VERSION.find(text).map(|m| m.as_str().to_owned())
}

/// `path --version`: the version, or why there is none.
pub fn installed_version(path: &str) -> Result<String, String> {
    version_probe(path, false)
}

/// Diagnostics tolerate a version printed on a failing exit. A fresh install must run.
pub(crate) fn verified_install_version(path: &str) -> Result<String, String> {
    version_probe(path, true)
}

fn version_probe(path: &str, require_success: bool) -> Result<String, String> {
    let (ok, text) = run(&[path.to_owned(), "--version".into()], &BTreeMap::new(), TIMEOUT)?;
    match parse_version(&text).filter(|_| ok || !require_success) {
        Some(v) => Ok(v),
        None if ok => Err(format!("`{path} --version` printed no version")),
        None => {
            let first = crate::stderr::clean_stderr_lines(&text)
                .into_iter()
                .find(|line| !line.is_empty())
                .unwrap_or_default();
            Err(format!("`{path} --version` failed: {first}"))
        }
    }
}

/// A profile's `auth.check` command, with the profile's `env`: exit 0 means
/// signed in.
pub fn auth_check(
    argv: &[String],
    env: &BTreeMap<String, String>,
    family: &str,
) -> Result<(bool, String), String> {
    run_for(argv, env, TIMEOUT, Some(family))
}

/// `codex login status` with the harness's `env`: Some(true) signed in (exit
/// 0), Some(false) only for Codex's own "Not logged in"; None for any other
/// failure (a custom provider, a bad config, an older CLI, no `codex` here),
/// which says nothing about a sign-in.
pub fn codex_login_status(env: &BTreeMap<String, String>) -> Option<bool> {
    codex_login_status_argv(&["codex", "login", "status"].map(String::from), env)
}

/// `codex_login_status` running `argv`: the configured codex binary and its
/// global options, then `login status`.
pub fn codex_login_status_argv(argv: &[String], env: &BTreeMap<String, String>) -> Option<bool> {
    match run_for(argv, env, TIMEOUT, Some("codex")) {
        Ok((true, _)) => Some(true),
        Ok((false, text)) if text.to_ascii_lowercase().contains("not logged in") => Some(false),
        _ => None,
    }
}

/// Whether `latest` is newer than `installed`, by their numeric parts. A
/// version that does not parse is never called outdated.
pub fn is_newer(latest: &str, installed: &str) -> bool {
    compare_versions(latest, installed) == Some(std::cmp::Ordering::Greater)
}

pub(crate) fn advanced(before: Option<&str>, after: Option<&str>) -> bool {
    before.zip(after).is_some_and(|(old, new)| is_newer(new, old))
}

/// OpenCode 2 migrates the shared database. Do not offer a change of generation
/// as ordinary maintenance, even when an old cache supplied the update plan.
pub(super) fn compatible_update(
    package: Option<&str>,
    before: Option<&str>,
    after: Option<&str>,
) -> bool {
    if !matches!(package, Some("opencode-ai" | "@opencode/cli" | "opencode")) {
        return true;
    }
    let major = |v: &str| v.trim().trim_start_matches('v').split('.').next()?.parse::<u64>().ok();
    before.and_then(major).zip(after.and_then(major)).is_some_and(|(a, b)| a == b)
}

/// Numeric version ordering, retaining the difference between equality and
/// a version that cannot be compared. Missing evidence is not equality.
/// A placeholder version (`0.0.0`, `0.0.0-next`: a dev or nightly build, as
/// `opencode2 v0.0.0-next-17403`) cannot be compared: it says nothing about
/// which release it is ahead of or behind (msg 42278).
pub fn compare_versions(left: &str, right: &str) -> Option<std::cmp::Ordering> {
    fn parts(v: &str) -> Option<Vec<u64>> {
        let core = v.trim().trim_start_matches('v').split(['-', '+', ' ']).next()?;
        let parts: Vec<u64> = core.split('.').map(|p| p.parse().ok()).collect::<Option<_>>()?;
        parts.iter().any(|&p| p != 0).then_some(parts)
    }
    let (mut a, mut b) = (parts(left)?, parts(right)?);
    let n = a.len().max(b.len());
    a.resize(n, 0);
    b.resize(n, 0);
    Some(a.cmp(&b))
}

#[cfg(all(test, acpmux_tests_rest, unix))]
mod pipe_tests {
    /// A control one pipe leaves open never hides the other pipe's lines.
    #[test]
    fn a_control_left_open_on_stdout_does_not_hide_stderr() {
        let script = "printf '\\033Psecret'; printf 'error: not found\\n' >&2; exit 1";
        let (ok, text) = super::run(
            &["/bin/sh".to_owned(), "-c".to_owned(), script.to_owned()],
            &std::collections::BTreeMap::new(),
            std::time::Duration::from_secs(10),
        )
        .unwrap();
        assert!(!ok);
        let lines: Vec<String> = crate::stderr::clean_stderr_lines(&text)
            .into_iter()
            .filter(|l| !l.is_empty())
            .collect();
        assert_eq!(lines, vec!["error: not found"], "{text:?}");
    }

    /// OpenClaw 2026.12.11 prints its version on stdout and a Node security warning naming Node's
    /// own version on stderr ("Node.js 26.9.0 is below…"). The stream that closed first was read
    /// first, so health took Node's 26.9.0 as OpenClaw's and offered an Update forever (the
    /// person's Nightly, 2026-12-14). stdout is read first however the pipes close.
    #[test]
    fn a_version_on_stdout_wins_over_a_number_in_a_stderr_warning_that_closed_first() {
        let script = "printf 'openclaw: SECURITY WARNING: Node.js 26.9.0 is below the patch level\\n' >&2; \
                      exec 2>&-; sleep 0.3; printf 'OpenClaw 2026.12.11 (15f856a)\\n'";
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("openclaw");
        std::fs::write(&path, format!("#!/bin/sh\n{script}\n")).unwrap();
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        let version = super::installed_version(path.to_str().unwrap()).unwrap();
        assert_eq!(version, "2026.12.11");
    }
}
