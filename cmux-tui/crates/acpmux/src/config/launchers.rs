//! Owns launcher probing and subrouter fallback profile verification.

use super::*;

/// Drop discovered launcher profiles whose binary cannot actually run the
/// harness: an older subrouter without `claude proxy`, one whose proxy
/// setup fails before Claude starts, or a configured CodeRouter route
/// (`claude-cr`) the installed CLI does not have. Runs once at daemon start, so a
/// `claude` session never fails over into a launcher that dies at once.
pub fn verify_launchers(cfg: &mut Config) {
    // A capture fixture's harnesses name no installed program, and nothing
    // of this host (`~/.subrouter`) is read (`harness_fixture.rs`).
    if crate::harness_fixture::active().is_some() {
        return;
    }
    let servers =
        dirs::home_dir().map(|home| home.join(".subrouter/codex/servers.json")).unwrap_or_default();
    let env_route =
        std::env::var("SUBROUTER_URL").ok().or_else(|| crate::login_env::var("SUBROUTER_URL"));
    let route = subrouter_route(env_route.as_deref(), &servers);
    let cache = home().join(CHECKS_FILE);
    verify_launchers_cached(cfg, route, &cache, &launcher_ok);
}

/// Successful checks of current launcher binaries, replaced once per verification pass.
const CHECKS_FILE: &str = "launcher-checks.json";

/// Probe changed launchers in parallel, then publish one combined cache. Each pass keeps only
/// successful current keys: updates and removed profiles cannot grow the file indefinitely.
/// Reading and rewriting the file inside each parallel probe lost other probes' successes.
fn verify_launchers_cached(
    cfg: &mut Config,
    route: Option<String>,
    cache: &std::path::Path,
    probe: &(dyn Fn(&[String]) -> std::result::Result<(), String> + Sync),
) {
    let previous: std::collections::BTreeSet<String> = std::fs::read(cache)
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default();
    let passed = std::sync::Mutex::new(std::collections::BTreeSet::new());
    verify_launchers_checked(cfg, route, &|argv| {
        let key = launcher_key(argv);
        if !key.as_ref().is_some_and(|key| previous.contains(key)) {
            probe(argv)?;
        }
        if let Some(key) = key {
            passed.lock().unwrap_or_else(std::sync::PoisonError::into_inner).insert(key);
        }
        Ok(())
    });
    let passed = passed.into_inner().unwrap_or_else(std::sync::PoisonError::into_inner);
    // A warm start with the same candidates needs no durable write.
    if passed != previous
        && let Ok(bytes) = serde_json::to_vec(&passed)
        && let Err(e) = write_atomic(cache, &bytes)
    {
        tracing::debug!("launcher checks not saved: {e:#}");
    }
}

/// What a launcher check is of: its argv and its binary's size and modification time. None when
/// the binary is not found: it is checked every time.
fn launcher_key(argv: &[String]) -> Option<String> {
    let bin = argv.first()?;
    let path = if bin.contains('/') { bin.clone() } else { which(bin)? };
    let meta = std::fs::metadata(&path).ok()?;
    let modified = meta.modified().ok()?.duration_since(std::time::UNIX_EPOCH).ok()?.as_nanos();
    Some(format!("{}\0{path}\0{}\0{modified}", argv.join("\u{1f}"), meta.len()))
}

/// The subrouter server Claude traffic goes to when `sr` has no `claude proxy`:
/// `SUBROUTER_URL`, else the default server in `sr`'s own list
/// (`~/.subrouter/codex/servers.json`, read only). Only an http(s) URL counts.
pub fn subrouter_route(env_url: Option<&str>, servers_json: &std::path::Path) -> Option<String> {
    let http = |url: &str| {
        let url = url.trim().trim_end_matches('/');
        (url.starts_with("http://") || url.starts_with("https://")).then(|| url.to_owned())
    };
    if let Some(url) = env_url.and_then(http) {
        return Some(url);
    }
    let value: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(servers_json).ok()?).ok()?;
    let default = value.get("default")?.as_str()?;
    value
        .get("servers")?
        .as_array()?
        .iter()
        .find(|server| server.get("name").and_then(|n| n.as_str()) == Some(default))?
        .get("url")?
        .as_str()
        .and_then(http)
}

/// `verify_launchers` with the subrouter route given: a proxy launcher that
/// fails becomes the `claude` profile routed through that server when there
/// is one and it is acpmux's own adapter (`claude-stdio`), else it is
/// marked unavailable.
pub fn verify_launchers_with(cfg: &mut Config, route: Option<String>) {
    verify_launchers_checked(cfg, route, &launcher_ok);
}

/// [`verify_launchers_with`], each launcher checked by `check`, all at once: one slow launcher
/// holds no other.
fn verify_launchers_checked(
    cfg: &mut Config,
    route: Option<String>,
    check: &(dyn Fn(&[String]) -> std::result::Result<(), String> + Sync),
) {
    let candidates: Vec<(String, Vec<String>)> = cfg
        .harnesses
        .iter()
        // fleet-only-ok: the base already checks these; this only drops the CodeRouter arm.
        .filter(|(_, p)| is_subrouter_proxy(&p.argv))
        .map(|(n, p)| (n.clone(), p.argv.clone()))
        .collect();
    let checked: Vec<_> = std::thread::scope(|scope| {
        let runs: Vec<_> =
            candidates.iter().map(|(_, argv)| scope.spawn(move || check(argv))).collect();
        runs.into_iter()
            .map(|run| run.join().unwrap_or_else(|_| Err("the launcher check panicked".into())))
            .collect()
    });
    for ((name, argv), result) in candidates.into_iter().zip(checked) {
        if let Err(reason) = result {
            // Only acpmux's own adapter takes over: claude-sr never becomes
            // an ACP adapter (`claude` imported from ~/.acpx, say).
            if is_subrouter_proxy(&argv)
                && let Some(url) = &route
                && let Some(claude) = cfg
                    .harnesses
                    .get("claude")
                    .filter(|c| c.kind == HarnessKind::ClaudeStdio)
                    .cloned()
            {
                tracing::info!(agent = %name, %url, "{reason}; routing Claude through the subrouter server");
                let mut env = claude.env.clone();
                env.insert("ANTHROPIC_BASE_URL".into(), url.clone());
                // The server picks the pooled account and ignores the client token.
                env.insert("ANTHROPIC_AUTH_TOKEN".into(), "subrouter".into());
                env.insert("ANTHROPIC_CUSTOM_HEADERS".into(), "X-Subrouter-Agent: claude".into());
                let previous = cfg.harnesses.get(&name).cloned();
                cfg.harnesses.insert(
                    name.clone(),
                    HarnessProfile {
                        kind: claude.kind,
                        argv: claude.argv.clone(),
                        env,
                        description: Some(format!("Claude through the subrouter server {url}")),
                        fallback: None,
                        family: previous
                            .as_ref()
                            .and_then(|p| p.family.clone())
                            .or(Some("claude".into())),
                        models: previous.as_ref().map(|p| p.models.clone()).unwrap_or_default(),
                        model: previous.as_ref().and_then(|p| p.model.clone()),
                        effort: previous.as_ref().and_then(|p| p.effort.clone()),
                        policy: previous.as_ref().and_then(|p| p.policy),
                    },
                );
                continue;
            }
            tracing::warn!(agent = %name, "launcher unavailable: {reason}");
            cfg.unavailable.insert(name.clone(), reason);
            for p in cfg.harnesses.values_mut() {
                if p.fallback.as_deref() == Some(name.as_str()) {
                    p.fallback = None;
                }
            }
        }
    }
}

/// `sr claude proxy` (the subrouter account pool).
pub fn is_subrouter_proxy(argv: &[String]) -> bool {
    argv.get(1).map(String::as_str) == Some("claude")
        && argv.get(2).map(String::as_str) == Some("proxy")
}

pub(crate) fn launcher_ok(argv: &[String]) -> std::result::Result<(), String> {
    let shown = argv[0].rsplit('/').next().unwrap_or(&argv[0]);
    let mut cmd = std::process::Command::new(&argv[0]);
    crate::login_env::apply_std(&mut cmd);
    cmd.args(&argv[1..])
        .arg("--version")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped());
    scrub_nested_claude_env(&mut cmd);
    let mut child = cmd.spawn().map_err(|e| format!("{}: {e}", argv[0]))?;
    // Woken by the child's exit (SIGCHLD), not a polling tick.
    use wait_timeout::ChildExt;
    match child.wait_timeout(std::time::Duration::from_secs(20)) {
        Ok(Some(_)) => {}
        Ok(None) => {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!("`{shown} --version` did not finish in 20s"));
        }
        Err(e) => return Err(e.to_string()),
    }
    let out = child.wait_with_output().map_err(|e| e.to_string())?;
    let text =
        format!("{}{}", String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr));
    // Each pipe is its own stream: a control one leaves open does not hide the other's lines.
    let mut cleaned = [&out.stdout, &out.stderr]
        .into_iter()
        .flat_map(|pipe| crate::stderr::clean_stderr_lines(&String::from_utf8_lossy(pipe)));
    // Warnings (a peer that could not be reached) are not failures.
    let first = cleaned.find(|l| !l.is_empty() && !l.starts_with("warning:")).unwrap_or_default();
    if !out.status.success()
        || first.starts_with("subrouter:")
        || text.to_lowercase().contains("unknown command")
    {
        return Err(format!(
            "`{shown} --version` failed: {}",
            if first.is_empty() { out.status.to_string() } else { first }
        ));
    }
    Ok(())
}

pub(crate) fn which(bin: &str) -> Option<String> {
    which_in(&crate::login_env::path().unwrap_or_default(), bin)
        .or_else(|| native_install(bin))
        .or_else(|| image_install(bin))
}

/// Where a Cloud machine's image puts its harnesses (`claude`, `codex`, ...): only a login shell
/// lists it on PATH, and the daemon's unit PATH does not. When the 3 s login-shell read timed out
/// on a just-booted machine, the daemon found no `claude`, and the start was refused as
/// `agent_session.harness_missing`: "Claude (`claude`) isn't installed on that machine"
/// (production probe 2026-11-26T15:20:44Z, vm_a6cbc8f2cc82f6433bcc). Checking the image's own
/// directory makes discovery stop depending on that read.
const IMAGE_BIN_DIR: &str = "/opt/cmux/current/bin";

/// `bin` in the Cloud image's harness directory ([`IMAGE_BIN_DIR`]), if it can run there.
fn image_install(bin: &str) -> Option<String> {
    image_install_in(std::path::Path::new(IMAGE_BIN_DIR), bin)
}

/// [`image_install`] under `dir`.
fn image_install_in(dir: &std::path::Path, bin: &str) -> Option<String> {
    if bin.is_empty() || bin.contains('/') {
        return None;
    }
    let candidate = dir.join(bin);
    crate::harness_install::is_executable(&candidate)
        .then(|| candidate.to_string_lossy().into_owned())
}

/// A program the daemon runs from config or a fleet tool by bare name (`sendRelay.argv`'s
/// `lane-gh`, `peerWake`, `cmux-ci`), as a path it can spawn. A systemd user daemon starts with
/// the system PATH, which lists no `~/.local/bin`, where lane VMs install those tools: every MCP
/// `send` on a lane VM failed with "cannot run the send relay \"lane-gh\": No such file or
/// directory" (gcp-agent-lane-13, 2026-11-21) while the same `lane-gh` ran from a shell. Looks in
/// the login PATH (or this process's), then `~/.local/bin` and `~/.cmux/bin`. A name with a `/`,
/// or one found nowhere, comes back as given, so the spawn's own error still names it.
pub(crate) fn user_program(program: &str) -> std::path::PathBuf {
    if program.contains('/') {
        return program.into();
    }
    let path = crate::login_env::path().unwrap_or_default();
    user_program_in(&path, dirs::home_dir().as_deref(), program)
}

/// [`user_program`] with its PATH and home given.
fn user_program_in(
    path: &std::ffi::OsStr,
    home: Option<&std::path::Path>,
    program: &str,
) -> std::path::PathBuf {
    if let Some(found) = which_in(path, program) {
        return found.into();
    }
    for dir in [".local/bin", ".cmux/bin"] {
        if let Some(candidate) = home.map(|h| h.join(dir).join(program))
            && crate::harness_install::is_executable(&candidate)
        {
            return candidate;
        }
    }
    program.into()
}

/// `bin` in the directories of `path`, in order.
pub(crate) fn which_in(path: &std::ffi::OsStr, bin: &str) -> Option<String> {
    for dir in std::env::split_paths(path) {
        let candidate = dir.join(bin);
        // As a shell's lookup: a file it could not run does not hide a runnable one later on PATH.
        if crate::harness_install::is_executable(&candidate) {
            return Some(candidate.to_string_lossy().into_owned());
        }
    }
    None
}

/// Where installers put a harness CLI, relative to home, whether or not the login PATH lists them.
/// Claude Code's, Codex's and Antigravity's (`agy`) own installers use `~/.local/bin`; OpenCode's (`opencode.ai/install`)
/// uses `~/.opencode/bin` and only adds it to `.zshrc`; bun, npm's user prefix, pnpm, Volta, Deno,
/// cargo and mise put global installs in their own directories. The login PATH misses all of them
/// when the login-shell read timed out (a slow `.zshrc`), or when the CLI was installed after the
/// daemon read that PATH. Leo, 2026-11-30: "opencode shows as unavailable for some reason evne though
/// i have it": the picker marked OpenCode not installed because `which("opencode")` found nothing.
/// Claude Code's `claude migrate-installer` (the "local" install) keeps its `claude` in `~/.claude/local`,
/// and fnm's `default` alias is a fixed folder; Node versions under nvm or fnm: [`NODE_VERSION_DIRS`].
const HOME_INSTALL_DIRS: &[&str] = &[
    ".local/bin",
    ".claude/local",
    ".opencode/bin",
    ".bun/bin",
    ".npm-global/bin",
    ".npm/bin",
    "Library/pnpm",
    ".local/share/pnpm",
    ".volta/bin",
    ".deno/bin",
    ".cargo/bin",
    ".local/share/mise/shims",
    ".asdf/shims",
    "go/bin",
    ".local/share/fnm/aliases/default/bin",
    "Library/Application Support/fnm/aliases/default/bin",
];

/// Node version managers keep a `bin` per installed Node, and `npm install -g` (Claude Code's, Codex's,
/// Gemini's npm installs) writes into that Node's: nvm `~/.nvm/versions/node/v22.11.0/bin`, fnm
/// `<fnm dir>/node-versions/v22.11.0/installation/bin`. (root under home, `bin` under each version).
/// Without them an agent installed under nvm or fnm showed Install in onboarding, Settings and the picker
/// whenever the login PATH read missed the version manager's shell hook.
const NODE_VERSION_DIRS: &[(&str, &str)] = &[
    (".nvm/versions/node", "bin"),
    (".local/share/fnm/node-versions", "installation/bin"),
    ("Library/Application Support/fnm/node-versions", "installation/bin"),
    (".fnm/node-versions", "installation/bin"),
];

/// Every Node's `bin` under `home`'s version managers ([`NODE_VERSION_DIRS`]), newest Node first.
fn node_version_bins(home: &std::path::Path) -> Vec<std::path::PathBuf> {
    let mut bins = Vec::new();
    for (root, bin) in NODE_VERSION_DIRS {
        let Ok(entries) = std::fs::read_dir(home.join(root)) else { continue };
        let mut versions: Vec<(Vec<u64>, std::path::PathBuf)> = entries
            .flatten()
            .map(|e| (node_version_key(&e.file_name().to_string_lossy()), e.path()))
            .collect();
        versions.sort_by(|a, b| b.0.cmp(&a.0));
        bins.extend(versions.into_iter().map(|(_, dir)| dir.join(bin)));
    }
    bins
}

/// `v22.11.0` as `[22, 11, 0]`, so `v22` sorts above `v9`.
fn node_version_key(name: &str) -> Vec<u64> {
    name.trim_start_matches('v').split('.').map(|part| part.parse().unwrap_or(0)).collect()
}

/// Package-manager directories outside home: Homebrew on Apple silicon and Intel, and Linuxbrew.
/// A launchd or systemd daemon's PATH lists none of them.
///
/// Linuxbrew only on Linux: on macOS `/home` is the automounter's `auto_home` map, so every look at
/// a missing `/home/linuxbrew/...` makes automountd exec `/usr/libexec/od_user_homes`, which asks
/// opendirectoryd for a user record, and a miss is never cached. One probe per harness binary per
/// `care tick` kept opendirectoryd busy on most of a core.
#[cfg(not(target_os = "macos"))]
const SYSTEM_INSTALL_DIRS: &[&str] =
    &["/opt/homebrew/bin", "/usr/local/bin", "/home/linuxbrew/.linuxbrew/bin"];
#[cfg(target_os = "macos")]
const SYSTEM_INSTALL_DIRS: &[&str] = &["/opt/homebrew/bin", "/usr/local/bin"];

/// A harness CLI in one of the known install directories (`HOME_INSTALL_DIRS` under home, then
/// `SYSTEM_INSTALL_DIRS`), for every harness binary, so a CLI the login PATH did not list is found
/// on the next look. Without it a fresh Mac's Codex install ended in "cmux can't run it yet"
/// (first-run findings row 3), and an installed OpenCode showed as unavailable (ask c-b1c4bf40e6).
///
/// The account's own home (its passwd entry) is looked in too when `$HOME` is another folder: a copy
/// of the app run with a scratch `HOME` (a from-zero side copy) and a bare launchd PATH still finds
/// the CLIs the person installed (Leo, of such a copy listing Install for every agent he has:
/// "shouldnt it maybe have detected it? ... or opencode or pi").
fn native_install(bin: &str) -> Option<String> {
    let home = dirs::home_dir();
    let account = crate::daemon::account_home();
    native_install_from(home.as_deref(), account.as_deref(), SYSTEM_INSTALL_DIRS, bin)
}

/// [`native_install`] under `home` and `system`, then under `account` when that is another folder.
fn native_install_from(
    home: Option<&std::path::Path>,
    account: Option<&std::path::Path>,
    system: &[&str],
    bin: &str,
) -> Option<String> {
    native_install_in(home, system, bin).or_else(|| {
        account
            .filter(|account| Some(*account) != home)
            .and_then(|a| native_install_in(Some(a), &[], bin))
    })
}

/// [`native_install`] under `home`, then in `system`, then in `home`'s Node versions (read only when
/// nothing earlier had `bin`).
fn native_install_in(home: Option<&std::path::Path>, system: &[&str], bin: &str) -> Option<String> {
    if bin.is_empty() || bin.contains('/') {
        return None;
    }
    let under_home =
        home.into_iter().flat_map(|h| HOME_INSTALL_DIRS.iter().map(move |d| h.join(d)));
    let node_versions = home.into_iter().flat_map(node_version_bins);
    let dirs = under_home.chain(system.iter().map(std::path::PathBuf::from)).chain(node_versions);
    for dir in dirs {
        let candidate = dir.join(bin);
        // A stale or non-executable file there is no installed CLI (as `harness install` checks).
        if crate::harness_install::is_executable(&candidate) {
            return Some(candidate.to_string_lossy().into_owned());
        }
    }
    None
}

#[cfg(all(test, acpmux_tests_rest, unix))]
mod tests {
    use super::{native_install_from, which_in};

    /// A launchd app's bare PATH and a scratch `$HOME` (a from-zero side copy): a CLI in the account's
    /// own `~/.local/bin` is still found, and Homebrew's too.
    #[test]
    fn a_bare_path_and_a_scratch_home_still_find_the_accounts_clis() {
        use std::os::unix::fs::PermissionsExt as _;
        let scratch = tempfile::tempdir().unwrap();
        let account = tempfile::tempdir().unwrap();
        let brew = tempfile::tempdir().unwrap();
        let bin = account.path().join(".local/bin");
        std::fs::create_dir_all(&bin).unwrap();
        for (dir, name) in [(&bin, "claude"), (&brew.path().to_path_buf(), "gemini")] {
            let file = dir.join(name);
            std::fs::write(&file, "#!/bin/sh\n").unwrap();
            std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        let bare = std::ffi::OsString::from("/usr/bin:/bin:/usr/sbin:/sbin");
        assert_eq!(which_in(&bare, "claude"), None);
        let system = [brew.path().to_str().unwrap()];
        let found =
            |name| native_install_from(Some(scratch.path()), Some(account.path()), &system, name);
        assert_eq!(found("claude"), Some(bin.join("claude").to_string_lossy().into_owned()));
        assert_eq!(
            found("gemini"),
            Some(brew.path().join("gemini").to_string_lossy().into_owned())
        );
        assert_eq!(found("codex"), None);
        // The same folder as home is looked in once.
        assert_eq!(
            native_install_from(Some(account.path()), Some(account.path()), &[], "claude"),
            found("claude")
        );
    }
    use std::os::unix::fs::PermissionsExt as _;

    /// On macOS a look under `/home` runs the automounter and opendirectoryd (`auto_home`), so the
    /// install-dir probe stays out of it.
    #[cfg(target_os = "macos")]
    #[test]
    fn mac_install_dirs_stay_out_of_the_home_automount() {
        assert!(super::SYSTEM_INSTALL_DIRS.iter().all(|d| !d.starts_with("/home/")));
    }

    /// A `claude` the shell could not run (no execute bit) earlier on PATH does not hide the one it
    /// would run.
    #[test]
    fn which_skips_a_file_it_could_not_run() {
        let first = tempfile::tempdir().unwrap();
        let second = tempfile::tempdir().unwrap();
        std::fs::write(first.path().join("claude"), "").unwrap();
        let runnable = second.path().join("claude");
        std::fs::write(&runnable, "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(&runnable, std::fs::Permissions::from_mode(0o755)).unwrap();
        let path = std::env::join_paths([first.path(), second.path()]).unwrap();
        assert_eq!(which_in(&path, "claude"), Some(runnable.to_string_lossy().into_owned()));
        assert_eq!(which_in(&path, "codex"), None);
    }

    /// Codex's own installer (`chatgpt.com/codex/install.sh`, what the Harnesses page's Install runs
    /// on a Mac with no npm) puts `codex` in `~/.local/bin`, as Claude Code's does, and a fresh Mac's
    /// login PATH does not list it: after Install the row said "Finished, but cmux can't run it yet"
    /// (first-run findings row 3). Both are found there; a file that cannot run is no install.
    #[test]
    fn codex_and_claude_from_their_own_installers_are_found_in_local_bin() {
        let home = tempfile::tempdir().unwrap();
        let bin = home.path().join(".local/bin");
        std::fs::create_dir_all(&bin).unwrap();
        for name in ["codex", "claude", "agy"] {
            let file = bin.join(name);
            std::fs::write(&file, "#!/bin/sh\n").unwrap();
            std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).unwrap();
            assert_eq!(
                super::native_install_in(Some(home.path()), &[], name),
                Some(file.to_string_lossy().into_owned()),
                "{name}"
            );
        }
        std::fs::write(bin.join("opencode"), "").unwrap();
        assert_eq!(super::native_install_in(Some(home.path()), &[], "opencode"), None);
        assert_eq!(super::native_install_in(Some(home.path()), &[], "cursor-agent"), None);
        let empty = tempfile::tempdir().unwrap();
        assert_eq!(super::native_install_in(Some(empty.path()), &[], "codex"), None);
    }

    /// OpenCode's own installer puts `opencode` in `~/.opencode/bin` (and bun in `~/.bun/bin`), which
    /// a login PATH does not list: it must still be found (ask c-b1c4bf40e6, "opencode shows as
    /// unavailable ... even though i have it"). A file that cannot run is no install.
    #[test]
    fn opencode_from_its_own_installer_is_found_outside_the_login_path() {
        for dir in [".opencode/bin", ".bun/bin"] {
            let home = tempfile::tempdir().unwrap();
            let bin = home.path().join(dir);
            std::fs::create_dir_all(&bin).unwrap();
            let file = bin.join("opencode");
            std::fs::write(&file, "#!/bin/sh\n").unwrap();
            assert_eq!(
                super::native_install_in(Some(home.path()), &[], "opencode"),
                None,
                "{dir} not runnable"
            );
            std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).unwrap();
            assert_eq!(
                super::native_install_in(Some(home.path()), &[], "opencode"),
                Some(file.to_string_lossy().into_owned()),
                "{dir}"
            );
        }
    }

    /// Leo, 2026-11-30: "opencode shows as unavailable for some reason evne though i have it".
    /// OpenCode's installer puts `opencode` in `~/.opencode/bin` and lists it only in `.zshrc`; a
    /// daemon whose login-PATH read missed it found no `opencode`, and the picker said not installed.
    /// Every harness in an installer's own directory (OpenCode's, bun's, npm's user prefix, mise's
    /// shims, Homebrew) is found without the login PATH; a file that cannot run, or a name with a
    /// slash, is not.
    #[test]
    fn a_harness_in_an_installers_own_dir_is_found_without_the_login_path() {
        let home = tempfile::tempdir().unwrap();
        let brew = tempfile::tempdir().unwrap();
        let install = |dir: &std::path::Path, name: &str| {
            std::fs::create_dir_all(dir).unwrap();
            let file = dir.join(name);
            std::fs::write(&file, "#!/bin/sh\n").unwrap();
            std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).unwrap();
            file.to_string_lossy().into_owned()
        };
        let cases = [
            (".opencode/bin", "opencode"),
            (".bun/bin", "pi-acp"),
            (".npm-global/bin", "gemini"),
            (".local/share/mise/shims", "codex-acp"),
            (".cargo/bin", "grok"),
        ];
        for (dir, name) in cases {
            let file = install(&home.path().join(dir), name);
            let system = [brew.path().to_str().unwrap()];
            assert_eq!(
                super::native_install_in(Some(home.path()), &system, name),
                Some(file),
                "{dir}"
            );
        }
        let system = [brew.path().to_str().unwrap()];
        let hermes = install(brew.path(), "hermes");
        assert_eq!(super::native_install_in(Some(home.path()), &system, "hermes"), Some(hermes));
        assert_eq!(super::native_install_in(None, &system, "opencode"), None);
        std::fs::write(brew.path().join("omp"), "").unwrap();
        assert_eq!(super::native_install_in(Some(home.path()), &system, "omp"), None);
        assert_eq!(
            super::native_install_in(Some(home.path()), &system, ".opencode/bin/opencode"),
            None
        );
    }

    /// A Cloud image keeps `claude` in `/opt/cmux/current/bin`, which only a login shell lists on
    /// PATH: with the login-shell read timed out, a just-booted machine refused the start as "Claude
    /// (`claude`) isn't installed on that machine" (production probe 2026-11-26T15:20:44Z). The
    /// image directory finds it; a file that cannot run, or a name with a slash, does not.
    #[test]
    fn a_harness_in_the_cloud_image_dir_is_found_without_the_login_path() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("claude");
        std::fs::write(&file, "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(
            super::image_install_in(dir.path(), "claude"),
            Some(file.to_string_lossy().into_owned())
        );
        std::fs::write(dir.path().join("codex"), "").unwrap();
        assert_eq!(super::image_install_in(dir.path(), "codex"), None);
        assert_eq!(super::image_install_in(dir.path(), "../claude"), None);
        assert_eq!(super::image_install_in(dir.path(), "opencode"), None);
    }

    /// Claude Code's local install (`~/.claude/local/claude`) and an npm install under nvm or fnm are
    /// found with no login PATH, the newest Node first, so onboarding, Settings and the picker all see
    /// them as installed.
    #[test]
    fn claude_local_and_nvm_or_fnm_installs_are_found() {
        let home = tempfile::tempdir().unwrap();
        let put = |rel: &str| {
            let file = home.path().join(rel);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            std::fs::write(&file, "#!/bin/sh\n").unwrap();
            std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).unwrap();
            file.to_string_lossy().into_owned()
        };
        let found = |name| super::native_install_in(Some(home.path()), &[], name);
        assert_eq!(found("claude"), None);
        let local = put(".claude/local/claude");
        assert_eq!(found("claude"), Some(local));
        put(".nvm/versions/node/v9.11.2/bin/codex");
        let newest = put(".nvm/versions/node/v22.11.0/bin/codex");
        assert_eq!(found("codex"), Some(newest));
        let fnm = put(".local/share/fnm/node-versions/v20.18.0/installation/bin/gemini");
        assert_eq!(found("gemini"), Some(fnm));
        let fnm_default = put("Library/Application Support/fnm/aliases/default/bin/opencode");
        assert_eq!(found("opencode"), Some(fnm_default));
        assert_eq!(found("amp"), None);
        assert_eq!(super::node_version_key("v22.11.0"), vec![22, 11, 0]);
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "launchers_cache_tests.rs"]
mod cache_tests;
