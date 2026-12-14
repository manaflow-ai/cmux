//! What runs under an idle harness before it is ended: the census the idle pass
//! (`hub/idle_census.rs`) and an orphaned agent host (`agent_host/host/orphan.rs`) take.
//!
//! Ending an idle harness ends its process group and the processes under it, as Stop does. That
//! must never take work the harness did not report (a dev server it left running, a watcher), so
//! the idle pass first lists what runs under the harness (`agent_host/tree.rs` `under`: by parent
//! chain and by process group, zombies skipped). Each process must be one of the session's MCP
//! servers, or run under one; anything else keeps the harness up. A census that fails or is not
//! whole keeps it up too.
//!
//! The MCP servers are the ones the harness's configs named as it started: just before each
//! start, `LaunchServers::read` reads, once, the configs of that launch (argv, folder,
//! `HOME`, `PATH`, `CLAUDE_CONFIG_DIR`, `CODEX_HOME`): for Claude Code its `--mcp-config` files
//! (acpmux's among them) and, unless `--strict-mcp-config`, its `.claude.json` (user servers and
//! this folder's project entry) and the folder's `.mcp.json`; for Codex its `config.toml`. The
//! `mcpServers` acpmux gave an ACP harness are added. A config edited later never changes them. A
//! file that is missing or does not parse adds nothing, so a server only it names keeps the
//! harness up. A hosted harness's servers are kept in its session's meta with its host's
//! incarnation (`StoredLaunch`, `SessionMeta::idle_launch`), so a next daemon that adopts the host
//! after a restart, an update or a crash judges it by the same servers. For a harness another
//! daemon started with none kept (a build before those were kept), they are read from the
//! running harness at its adoption: its argv and the environment it started with, as the kernel
//! has them, and its configs as they are then (`LaunchServers::read_live`). When its argv cannot
//! be read none are known: it ends only when nothing runs under it; when only its configs miss the
//! budget they are read again at idle time (`LaunchServers::retry`).
//!
//! Only a child of the harness can be a server, and only when its argv is exactly the server's:
//! its program (as configured, or what `PATH` runs for a name), or an interpreter running that
//! program as a script, then exactly its args (`runs`), or an interpreter running a script of its
//! own whose argv ends with the server's program by absolute path and its args: the server after
//! it re-executed itself (`reexecuted`). The argv is read word by word
//! (`tree::argv`), never split from the line `ps` prints, so a server whose path has a space in it
//! (acpmux's own, from `/Applications/cmux NIGHTLY.app`) matches, and one process's words can
//! never pass for another's. Argv is the process's own to rewrite (`exec -a`, `process.title`), so
//! the executable the kernel says it runs (`tree::exe`) must be the server's program too, or for
//! a script the interpreter its argv names. That interpreter may have moved under a server that
//! kept running (Homebrew's next Cellar folder, Codex's own bundled `node`): the same program name
//! and version, as argv and executable both, still runs it (`moved_interpreter`), the script being
//! the same file, a relative one read in the process's folder against the server's (its config's
//! `cwd`, a plugin's folder: `plugin_servers`). A child whose executable or argv cannot be read
//! is not a server. What runs under a server is the server's. A launcher (an interpreter running a
//! script by path: npm's `node .../bin/codex ARGS`) whose child runs a program of the script's
//! name with exactly the same args relays to that child, which is then the harness too: its
//! children may be servers, and a program beside it named after it (`codex-code-mode-host`) is its
//! own helper, though what runs under a helper is judged on its own (`relays`, `part_of`). A
//! native wrapper (`sr2 claude ARGS`: a program, not an interpreter, naming the agent and its
//! args) whose own child runs that agent by absolute path with those args unchanged among its own
//! relays the same way (`wrapper`, `relays_for`); so does its only child when that runs the agent
//! it names and every process under it is a server, whatever its args (one wrapper level). A
//! `bwrap` sandbox the leader runs whose command
//! holds the leader's own args unchanged (a reviewer's box: `python3 BOX ARGS` -> `bwrap ... --
//! python3 INNER -- codex.js ARGS`) is the harness too, as are bwrap's own child, the box's
//! command (or a fork of it with its argv) and the launcher it becomes with those args, which
//! relays as above; anything else in the box is judged on its own (`sandbox`, `runs_command`). The
//! configs, and `ps` with the argv reads, each get [`CENSUS_BUDGET`]; past it the harness stays
//! up, so the leases the pass holds are never held longer than those budgets together (a pause
//! that retries a start's missed read, `LaunchServers::retry`, holds them through one more).

#![cfg_attr(not(unix), allow(dead_code))]

use serde_json::Value;
use std::path::{Path, PathBuf};

/// One configured MCP server: its command and args, word by word.
/// `resolved`: for a command given by name, the program the harness's `PATH` runs for it; for a
/// relative path (`./mcp-server`), that path in the server's folder, where the harness runs it.
/// `interpreter`: for a script, the interpreter its `#!` line runs (`#!/usr/bin/env node`: the
/// `node` the harness's `PATH` runs).
/// `cwd`: the folder the server runs in, when its config names one or it is a plugin's (the
/// plugin's folder); else the harness's.
/// `script`: for a server whose command is an interpreter (`node ./mcp/launch.mjs`), the script
/// its first arg names, in the server's folder.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Sidecar {
    command: String,
    args: Vec<String>,
    resolved: Option<String>,
    // A record written before servers carried an interpreter has none: none is known.
    #[serde(default)]
    interpreter: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    script: Option<String>,
}

/// A harness's MCP servers (`Hub::sidecars`), and the `PATH` it started with (`None` for a harness
/// another daemon started): a launcher's interpreter given by name is the one it runs.
pub(crate) struct Servers {
    pub(crate) list: Vec<Sidecar>,
    pub(crate) path: Option<String>,
}

/// The most the idle pass waits for the configs to be read, or for `ps`, on an unloaded host;
/// each wait stretches it with the host's load ([`under_load`]).
pub(crate) const CENSUS_BUDGET: std::time::Duration = std::time::Duration::from_secs(3);

/// `budget` stretched with this host's load (`hung_holder::load_stretch`, at most 8x). A fixed
/// 3 s never fit a loaded host: a 15-core Mac at load ~195 (2026-12-07) took 1.8-2.6 s
/// for `ps -axo` alone, so every pass missed it and 532 of 2,000 idle refusals were "not known",
/// idle harnesses held up for good (Leo: "if they're idle they shouldn't be taking resources").
pub(crate) fn under_load(budget: std::time::Duration) -> std::time::Duration {
    #[cfg(unix)]
    let budget = budget.mul_f64(crate::daemon::hung_holder::current_stretch());
    budget
}

/// Interpreters that run a server as a script (its `#!` line): `node /usr/local/bin/npx`.
const INTERPRETERS: &[&str] =
    &["node", "nodejs", "bun", "deno", "python", "ruby", "perl", "sh", "bash", "zsh", "dash"];

/// What keeps an idle harness up.
pub(crate) enum Census {
    /// Only the harness and its MCP servers run: it may end.
    Clear,
    /// This process is neither an MCP server nor under one.
    Busy { pid: u32, comm: String },
    /// The processes or the harness's MCP servers could not be listed (or its pid is unknown).
    Unknown,
}

/// The idle pass's census for an agent host whose daemon is gone (`agent_host/host/orphan.rs`,
/// `agent_host::OrphanExit`): true when nothing but `pid`, the harness, and its MCP servers runs
/// under it. Its servers are `exit`'s, read before it started, and the ACP `given` ones its
/// sessions opened with. A census that fails or is not whole says false.
#[cfg(unix)]
pub(crate) async fn host_census(
    pid: u32,
    exit: crate::agent_host::OrphanExit,
    given: Option<Value>,
) -> bool {
    let crate::agent_host::OrphanExit { mut servers, path, cwd, .. } = exit;
    // Off the host's one runtime thread, within the budget: resolving a server's name stats
    // each `PATH` folder, which a slow mount can hold.
    let found = tokio::task::spawn_blocking(move || {
        servers.extend(resolved(from_json(given.as_ref()), &path, &cwd));
        let found = crate::agent_host::tree::under(pid)?;
        let census =
            classify(&found, pid, &servers, Some(&path), crate::agent_host::tree::identity);
        Some(matches!(census, Census::Clear))
    });
    matches!(tokio::time::timeout(under_load(CENSUS_BUDGET), found).await, Ok(Ok(Some(true))))
}

/// What the idle census knows of a harness's MCP servers (`ChildAgent::launch`).
#[derive(Debug, Clone)]
pub(crate) enum LaunchServers {
    /// The servers its configs named just before it started, its `PATH` and its folder.
    Known { servers: Vec<Sidecar>, path: String, cwd: PathBuf },
    /// Its configs could not be read within [`CENSUS_BUDGET`]: what the read needs, so the idle
    /// pass reads them again (`retry`). A busy machine (a restart resuming every cut-off turn at
    /// once) misses the budget; before, that one miss kept the harness up for good (cmux
    /// NIGHTLY, 2026-11-25: 244 sessions logged "are not known", about 350 MB each).
    Unknown(Box<LaunchRead>),
}

/// The inputs of one `LaunchServers::read`, kept by a read that missed its budget.
#[derive(Debug, Clone)]
pub(crate) struct LaunchRead {
    launch: crate::agent::Launch,
    family: String,
    kind: crate::config::HarnessKind,
    /// True while a read of these inputs still runs: a timeout does not end its blocking task,
    /// so a read held by a hung mount is never started a second time (`retry`).
    running: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

/// Clears `LaunchRead::running` when the blocking read ends, however it ends.
struct ReadRunning(std::sync::Arc<std::sync::atomic::AtomicBool>);

impl Drop for ReadRunning {
    fn drop(&mut self) {
        self.0.store(false, std::sync::atomic::Ordering::Release);
    }
}

impl LaunchServers {
    /// `exit` (`Hub::orphan_exit`) with these servers: none when they are not known, since a
    /// host whose servers are unknown can never tell its agent is idle.
    pub(crate) fn orphan_exit(
        &self,
        exit: Option<crate::agent_host::OrphanExit>,
    ) -> Option<crate::agent_host::OrphanExit> {
        let Self::Known { servers, path, cwd } = self else { return None };
        exit.map(|e| crate::agent_host::OrphanExit {
            servers: servers.clone(),
            path: path.clone(),
            cwd: cwd.clone(),
            ..e
        })
    }

    /// Reads, once and before the harness of `family` is started as `launch`, the MCP servers
    /// its configs name, bounded by [`CENSUS_BUDGET`]; each start site awaits it before its
    /// spawn, so the census judges by what the harness could read at its start, never by a
    /// config edited after it.
    /// `kind` decides which configs: Claude Code reads its own whatever family the profile
    /// names (`claude-sr2`).
    pub(crate) async fn read(
        launch: &crate::agent::Launch,
        family: String,
        kind: crate::config::HarnessKind,
    ) -> Self {
        Self::read_marked(launch, family, kind, Default::default()).await
    }

    /// `read`, with `running` set until its blocking task ends.
    async fn read_marked(
        launch: &crate::agent::Launch,
        family: String,
        kind: crate::config::HarnessKind,
        running: std::sync::Arc<std::sync::atomic::AtomicBool>,
    ) -> Self {
        running.store(true, std::sync::atomic::Ordering::Release);
        let marker = ReadRunning(running.clone());
        let retry = LaunchRead { launch: launch.clone(), family: family.clone(), kind, running };
        let family = config_family(family, kind);
        let path = launch.env.get("PATH").cloned().unwrap_or_default();
        let (at, cwd, launch) = (path.clone(), launch.cwd.clone(), launch.clone());
        let read = tokio::task::spawn_blocking(move || {
            let _marker = marker;
            resolved(from_launch(&family, &launch), &at, &launch.cwd)
        });
        match tokio::time::timeout(under_load(CENSUS_BUDGET), read).await {
            Ok(Ok(servers)) => Self::Known { servers, path, cwd },
            _ => Self::Unknown(Box::new(retry)),
        }
    }

    /// For servers its start could not read in time (`Unknown`): the same read again, with the
    /// configs as they are now, as `read_live` judges an adopted harness. A server since removed
    /// from them keeps the harness up as unknown work does; one since added counts only when a
    /// child of the harness runs exactly its argv. Unlike `read_live`, the configs are read at
    /// idle time, so a server the harness's own agent added (a project `.mcp.json`,
    /// `claude mcp add`) counts too, still only for a child running exactly its argv and program.
    /// None when they are known already, an earlier read of them still runs (a hung mount: no
    /// second blocking read piles up behind it), or the read misses its budget again (the next
    /// idle pass tries again).
    pub(crate) async fn retry(&self) -> Option<Self> {
        let Self::Unknown(read) = self else { return None };
        if read.running.load(std::sync::atomic::Ordering::Acquire) {
            return None;
        }
        let running = read.running.clone();
        match Self::read_marked(&read.launch, read.family.clone(), read.kind, running).await {
            known @ Self::Known { .. } => Some(known),
            Self::Unknown(_) => None,
        }
    }

    /// Whether a server the harness started with is in none of `now`'s (its configs read again):
    /// a registration that changed since its start, which a running Claude Code never reads
    /// (`hub/mcp_swap.rs`). False when either is not known.
    pub(crate) fn dropped_from(&self, now: &Self) -> bool {
        let (Self::Known { servers: was, .. }, Self::Known { servers: now, .. }) = (self, now)
        else {
            return false;
        };
        was.iter().any(|s| !now.iter().any(|n| n.command == s.command && n.args == s.args))
    }

    /// For a running harness whose start no daemon kept the servers of (a host an older build
    /// started, before `StoredLaunch`): read from the harness itself, its argv and the
    /// environment it was started with as the kernel has them (`tree::argv`, `tree::environ`),
    /// in `cwd`, its session's folder, with the configs as they are now. A server since removed
    /// from them keeps the harness up as unknown work does; one since added counts only when a
    /// child of the harness runs exactly its argv. None when the harness cannot be read in time;
    /// `Unknown` when only its configs miss the budget, so the idle pass reads them again
    /// (`retry`). Before, that miss left an adopted harness with no servers known, so its own
    /// `--mcp-config` server (a `python3` script) read as other work and kept it up
    /// for good after a daemon restart on a loaded host.
    #[cfg(unix)]
    pub(crate) async fn read_live(
        pid: u32,
        cwd: PathBuf,
        family: String,
        kind: crate::config::HarnessKind,
    ) -> Option<Self> {
        let live = tokio::task::spawn_blocking(move || {
            let argv = crate::agent_host::tree::argv(pid)?;
            let env = crate::agent_host::tree::environ(pid)?;
            let (program, args) = argv.split_first()?;
            Some(crate::agent::Launch::new(program, args, &env, &cwd))
        });
        let launch = tokio::time::timeout(under_load(CENSUS_BUDGET), live).await.ok()?.ok()??;
        Some(Self::read(&launch, family, kind).await)
    }
}

/// The family whose configs a harness reads: Claude Code's stream-json kind is Claude Code under
/// any family name a profile gives it (`claude-sr2`, a wrapper that runs `claude`).
fn config_family(family: String, kind: crate::config::HarnessKind) -> String {
    if kind == crate::config::HarnessKind::ClaudeStdio { "claude".to_owned() } else { family }
}

/// A hosted harness's servers as the census knew them, kept in its session's meta
/// (`SessionMeta::idle_launch`) for the next daemon that adopts its host: the host outlives the
/// daemon, but what `LaunchServers::read` found and the ACP `mcpServers` acpmux gave it do not.
/// Only the host of `incarnation` is judged by them.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StoredLaunch {
    pub incarnation: String,
    pub servers: Vec<Sidecar>,
    pub path: String,
    pub cwd: PathBuf,
    /// Only each given server's `command` and `args` (`launch_only`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub given: Option<Value>,
}

/// The `command` and `args` of each stdio server in `given`, all the census reads of it: a server's
/// `env` carries its session's caller token (`agent_tools::for_session`), which a session's meta
/// (saved, and sent whole in a chat move) must not.
pub(crate) fn launch_only(given: Option<&Value>) -> Option<Value> {
    let list: Vec<Value> = from_json(given)
        .into_iter()
        .map(|s| serde_json::json!({"command": s.command, "args": s.args}))
        .collect();
    (!list.is_empty()).then_some(Value::Array(list))
}

/// `servers` with each one given by name resolved on `path`, each relative path in the server's
/// folder (its own `cwd`, in `cwd`, the harness's folder: never acpmux's own), each script's
/// interpreter, and an interpreter server's script, without repeats.
pub(crate) fn resolved(mut servers: Vec<Sidecar>, path: &str, cwd: &Path) -> Vec<Sidecar> {
    for s in servers.iter_mut() {
        let folder = s.cwd.as_deref().map_or_else(|| cwd.to_path_buf(), |own| cwd.join(own));
        if !s.command.contains('/') {
            s.resolved = first_on_path(&s.command, path);
        } else if Path::new(&s.command).is_relative() {
            s.resolved = Some(folder.join(&s.command).to_string_lossy().into_owned());
        }
        let program =
            s.resolved.as_deref().or(Path::new(&s.command).is_absolute().then_some(&*s.command));
        s.interpreter = program.and_then(|p| shebang(Path::new(p), path));
        s.script = is_interpreter(&s.command)
            .then(|| s.args.first())
            .flatten()
            .filter(|a| !a.is_empty() && !a.starts_with('-'))
            .map(|a| folder.join(a).to_string_lossy().into_owned());
    }
    servers.dedup();
    servers
}

/// The interpreter a script's `#!` line runs: its program, or for `#!/usr/bin/env [-S] NAME`
/// the `NAME` that `path` runs. None for a file that is not a script or cannot be read.
fn shebang(script: &Path, path: &str) -> Option<String> {
    use std::io::Read;
    let mut head = [0u8; 256];
    let n = std::fs::File::open(script).ok()?.read(&mut head).ok()?;
    let line = head.get(..n)?.strip_prefix(b"#!")?;
    let line = std::str::from_utf8(line.split(|b| *b == b'\n').next()?).ok()?;
    // A `#!` line longer than the read has no newline in it: not one this census reads.
    if !head.get(..n)?.contains(&b'\n') {
        return None;
    }
    let mut words = line.split_whitespace();
    let program = words.next()?;
    if Path::new(program).file_name().is_some_and(|n| n == "env") {
        let name = words.find(|w| !w.starts_with('-'))?;
        return if name.contains('/') { Some(name.to_owned()) } else { first_on_path(name, path) };
    }
    Some(program.to_owned())
}

/// The servers in the configs a harness of `family` started as `launch` reads: Claude Code's
/// `--mcp-config` files and JSON (acpmux's own among them), and unless `--strict-mcp-config`
/// its `.claude.json` (`$CLAUDE_CONFIG_DIR`, else `$HOME`: user servers and this folder's
/// project entry) and the folder's `.mcp.json`; Codex's `config.toml` (`$CODEX_HOME`, else
/// `$HOME/.codex`); and each harness's installed plugins' servers (`plugin_servers`).
fn from_launch(family: &str, launch: &crate::agent::Launch) -> Vec<Sidecar> {
    let mut out = Vec::new();
    let env = |k: &str| launch.env.get(k).filter(|v| !v.is_empty()).map(PathBuf::from);
    let Some(home) = env("HOME") else { return out };
    let cwd = &launch.cwd;
    if family == "claude" {
        out.extend(mcp_configs(&launch.args, Some(cwd)));
        if launch.args.iter().any(|a| a == "--strict-mcp-config") {
            return out;
        }
        let plugins = env("CLAUDE_CONFIG_DIR").unwrap_or_else(|| home.join(".claude"));
        out.extend(plugin_servers(&plugins.join("plugins/cache")));
        let dir = env("CLAUDE_CONFIG_DIR").unwrap_or(home);
        let keys: Vec<String> = [Some(cwd.clone()), cwd.canonicalize().ok()]
            .into_iter()
            .flatten()
            .map(|p| p.to_string_lossy().into_owned())
            .collect();
        if let Some(json) = read_json(&dir.join(".claude.json")) {
            out.extend(from_json(json.get("mcpServers")));
            for key in &keys {
                out.extend(from_json(json.pointer(&format!("/projects/{}", escape(key)))));
            }
        }
        let project = read_json(&cwd.join(".mcp.json"));
        out.extend(from_json(project.as_ref().and_then(|j| j.get("mcpServers"))));
    } else if family == "codex" {
        let dir = env("CODEX_HOME").unwrap_or_else(|| home.join(".codex"));
        if let Ok(text) = std::fs::read_to_string(dir.join("config.toml")) {
            out.extend(from_toml(&text));
        }
        out.extend(plugin_servers(&dir.join("plugins/cache")));
    }
    out
}

/// The servers of each Claude Code `--mcp-config` in `args`: inline JSON, or a file, relative to
/// `cwd` (none when the folder is not known).
fn mcp_configs(args: &[String], cwd: Option<&Path>) -> Vec<Sidecar> {
    let mut out = Vec::new();
    for pair in args.windows(2) {
        let [flag, value] = pair else { continue };
        if flag != "--mcp-config" {
            continue;
        }
        match serde_json::from_str::<Value>(value) {
            Ok(inline) if inline.is_object() => out.extend(from_json(inline.get("mcpServers"))),
            _ => {
                let file = match cwd {
                    _ if Path::new(value).is_absolute() => PathBuf::from(value),
                    Some(cwd) => cwd.join(value),
                    None => continue,
                };
                let json = read_json(&file);
                out.extend(from_json(json.as_ref().and_then(|j| j.get("mcpServers"))));
            }
        }
    }
    out
}

/// `servers` plus those of each `--mcp-config` in the leader's own argv, as the kernel has it
/// (`leader`, the harness acpmux started), that its launch did not name: a wrapper script
/// acpmux runs adds its own before it execs the agent (`wrapper --mcp-config NAME.json` for a
/// per-session tool server), so acpmux's read of its launch never saw them. Only the leader's
/// argv, which the session's agent cannot change; each server still counts only for a child
/// of the harness running exactly its argv (`runs`). Before, every such server read as other
/// work and kept its idle harness up for good (15 of 92 idle sessions on one Mac).
#[cfg(unix)]
pub(crate) fn with_leader_configs(
    mut servers: Vec<Sidecar>,
    leader: &crate::agent_host::tree::Identity,
    path: Option<&str>,
) -> Vec<Sidecar> {
    let cwd = leader.cwd.as_deref();
    let added = mcp_configs(leader_args(leader), cwd);
    if added.is_empty() {
        return servers;
    }
    let folder = cwd.map(Path::to_path_buf).unwrap_or_default();
    for s in resolved(added, path.unwrap_or_default(), &folder) {
        if !servers.contains(&s) {
            servers.push(s);
        }
    }
    servers
}

/// The program `PATH` runs for `name`: its first executable file there.
fn first_on_path(name: &str, path: &str) -> Option<String> {
    path.split(':').filter(|d| !d.is_empty()).find_map(|dir| {
        let at = Path::new(dir).join(name);
        let meta = std::fs::metadata(&at).ok()?;
        #[cfg(unix)]
        let runs = std::os::unix::fs::PermissionsExt::mode(&meta.permissions()) & 0o111 != 0;
        #[cfg(not(unix))]
        let runs = true;
        (meta.is_file() && runs).then(|| at.to_string_lossy().into_owned())
    })
}

fn read_json(path: &Path) -> Option<Value> {
    serde_json::from_str(&std::fs::read_to_string(path).ok()?).ok()
}

/// A JSON pointer token for `key` (RFC 6901).
fn escape(key: &str) -> String {
    key.replace('~', "~0").replace('/', "~1")
}

/// A server by its command and args, or None for an empty command. Args are kept word for word,
/// spaces and empty words included: the census compares exact argv (`runs`).
fn sidecar(command: &str, args: &[String]) -> Option<Sidecar> {
    (!command.is_empty()).then(|| Sidecar {
        command: command.to_owned(),
        args: args.to_vec(),
        resolved: None,
        interpreter: None,
        cwd: None,
        script: None,
    })
}

impl Sidecar {
    /// This server run in `cwd`, as its config names it (none: the harness's folder).
    fn in_folder(self, cwd: Option<&str>) -> Self {
        Self { cwd: cwd.filter(|c| !c.is_empty()).map(str::to_owned), ..self }
    }
}

/// The stdio servers of a `{"name": {"command", "args"}}` map (a project entry nests it) or an
/// ACP `mcpServers` list.
pub(crate) fn from_json(servers: Option<&Value>) -> Vec<Sidecar> {
    let Some(servers) = servers.map(|s| s.get("mcpServers").unwrap_or(s)) else {
        return Vec::new();
    };
    let all: Vec<&Value> = match servers {
        Value::Object(map) => map.values().collect(),
        Value::Array(list) => list.iter().collect(),
        _ => Vec::new(),
    };
    all.into_iter()
        .filter_map(|s| {
            let command = s.get("command")?.as_str()?;
            // An arg that is not a string: not a server this census can tell apart.
            let args = match s.get("args") {
                None => Vec::new(),
                Some(a) => a
                    .as_array()?
                    .iter()
                    .map(|a| a.as_str().map(str::to_owned))
                    .collect::<Option<_>>()?,
            };
            let cwd = s.get("cwd").and_then(Value::as_str);
            sidecar(command, &args).map(|server| server.in_folder(cwd))
        })
        .collect()
}

/// The most folders [`plugin_servers`] looks at.
const PLUGIN_FOLDERS: usize = 512;

/// The MCP servers of each plugin installed under `cache` (`<marketplace>/<plugin>/<version>`,
/// Codex's `$CODEX_HOME/plugins/cache` and Claude Code's `~/.claude/plugins/cache`): a plugin is a
/// folder with a manifest (`.codex-plugin/plugin.json`, `.claude-plugin/plugin.json`) or a
/// `.mcp.json`. The harness starts these itself, from the plugin's folder. Every installed one is
/// read, enabled or not: a server counts only when a child of the harness runs exactly its argv.
fn plugin_servers(cache: &Path) -> Vec<Sidecar> {
    let mut out = Vec::new();
    let mut folders = vec![(cache.to_path_buf(), 0usize)];
    let mut seen = 0;
    while let Some((dir, depth)) = folders.pop() {
        seen += 1;
        if seen > PLUGIN_FOLDERS {
            break;
        }
        let manifest = [".codex-plugin", ".claude-plugin", ".cursor-plugin"]
            .iter()
            .find_map(|m| read_json(&dir.join(m).join("plugin.json")));
        if manifest.is_some() || dir.join(".mcp.json").is_file() {
            out.extend(in_plugin(&dir, manifest.as_ref()));
            continue;
        }
        if depth >= 4 {
            continue;
        }
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        for entry in entries.flatten() {
            if entry.file_type().is_ok_and(|t| t.is_dir()) {
                folders.push((entry.path(), depth + 1));
            }
        }
    }
    out
}

/// The servers of the plugin in `root`: its `.mcp.json`, and what its manifest's `mcpServers`
/// names (a file in the plugin, or the servers themselves). Each runs in the plugin's folder (or
/// its own `cwd` there), with `${CLAUDE_PLUGIN_ROOT}` (`${PLUGIN_ROOT}`) that folder.
fn in_plugin(root: &Path, manifest: Option<&Value>) -> Vec<Sidecar> {
    let mut servers = from_json(read_json(&root.join(".mcp.json")).as_ref());
    match manifest.and_then(|m| m.get("mcpServers")) {
        Some(Value::String(file)) => {
            servers.extend(from_json(read_json(&root.join(file)).as_ref()))
        }
        Some(listed @ Value::Object(_)) => servers.extend(from_json(Some(listed))),
        _ => {}
    }
    let text = root.to_string_lossy();
    let expand =
        |w: &str| w.replace("${CLAUDE_PLUGIN_ROOT}", &text).replace("${PLUGIN_ROOT}", &text);
    for s in servers.iter_mut() {
        s.command = expand(&s.command);
        s.args = s.args.iter().map(|a| expand(a)).collect();
        let folder = s.cwd.as_deref().map_or_else(|| root.to_path_buf(), |own| root.join(own));
        s.cwd = Some(folder.to_string_lossy().into_owned());
    }
    servers
}

/// Codex's `[mcp_servers.<name>]` tables.
fn from_toml(text: &str) -> Vec<Sidecar> {
    let Ok(table) = text.parse::<toml::Table>() else { return Vec::new() };
    let Some(servers) = table.get("mcp_servers").and_then(toml::Value::as_table) else {
        return Vec::new();
    };
    servers
        .values()
        .filter_map(|s| {
            let command = s.get("command")?.as_str()?;
            // An arg that is not a string: not a server this census can tell apart.
            let args = match s.get("args") {
                None => Vec::new(),
                Some(a) => a
                    .as_array()?
                    .iter()
                    .map(|a| a.as_str().map(str::to_owned))
                    .collect::<Option<_>>()?,
            };
            let cwd = s.get("cwd").and_then(toml::Value::as_str);
            sidecar(command, &args).map(|server| server.in_folder(cwd))
        })
        .collect()
}

/// Whether `who`, a process's executable and exact argv, is `s`: its argv's program is the
/// server's command (as configured, or the program `PATH` runs for a command given by name) and
/// its executable is that same file; or its argv's program is one of [`INTERPRETERS`] running the
/// server's program as a script (a `#!` line: `node /usr/local/bin/npx`) and its executable is the
/// interpreter that script's `#!` line runs. Then exactly the server's args. A server that is a
/// bare interpreter with no args says nothing about what it runs, so it never matches.
#[cfg(unix)]
fn runs(who: &crate::agent_host::tree::Identity, s: &Sidecar) -> bool {
    let interpreter = is_interpreter;
    if s.args.is_empty() && interpreter(&s.command) {
        return false;
    }
    let program = |w: &str| w == s.command || s.resolved.as_deref() == Some(w);
    let is_exe = |w: &str| runs_file(who, w);
    let runs_program = |first: &str| {
        program(first)
            && [Path::new(first).is_absolute().then_some(first), s.resolved.as_deref()]
                .into_iter()
                .flatten()
                .any(is_exe)
    };
    // A script given by a relative path (`./server.js`) is that path in the folder the process
    // runs in, which must be the server's file (`resolved`, in the harness's folder): one run from
    // another folder is another script.
    let script_is = |second: &str| {
        Path::new(second).is_absolute()
            || who
                .cwd
                .as_ref()
                .zip(s.resolved.as_deref())
                .is_some_and(|(cwd, server)| same_file(&cwd.join(second), Path::new(server)))
    };
    // A script: the executable must be the interpreter its `#!` line runs, not any file named
    // like one, or the app a framework Python runs scripts through (`framework_app`).
    let app = s.interpreter.as_deref().and_then(framework_app);
    let by_app = |first: &str| {
        app.as_deref().is_some_and(|app| same_file(Path::new(first), app) && runs_file(who, first))
    };
    // The interpreter the script's `#!` line runs, moved since (`moved_interpreter`).
    let moved = |first: &str| {
        s.interpreter
            .as_deref()
            .is_some_and(|i| moved_interpreter(who, first, &interpreter_keys(i)))
    };
    let runs_script = |first: &str, second: &str| {
        ((interpreter(first) && s.interpreter.as_deref().is_some_and(is_exe))
            || by_app(first)
            || moved(first))
            && second.contains('/')
            && program(second)
            && script_is(second)
    };
    // A server that is an interpreter running a script (`node ./mcp/launch.mjs`, from a plugin's
    // folder): any copy of that interpreter (`moved_interpreter`: Codex runs its own bundled
    // `node`) running that same file, the script word read in the process's own folder.
    let runs_by_script = |first: &str, second: &str| {
        let interp = s.resolved.as_deref().unwrap_or(&s.command);
        s.script.as_deref().is_some_and(|script| {
            moved_interpreter(who, first, &interpreter_keys(interp))
                && s.args.first().is_some_and(|a| a == second)
                && runs_file_at(who, second, script)
        })
    };
    let at = match who.argv.as_slice() {
        [first, ..] if runs_program(first) => 1,
        [first, second, ..] if runs_script(first, second) => 2,
        [first, second, ..] if runs_by_script(first, second) => 1,
        _ => return reexecuted(who, s, program),
    };
    who.argv.get(at..) == Some(s.args.as_slice())
}

/// Whether `word`, a path in `who`'s argv (relative: in the folder it runs in), is the file
/// `script`.
#[cfg(unix)]
fn runs_file_at(who: &crate::agent_host::tree::Identity, word: &str, script: &str) -> bool {
    let at = if Path::new(word).is_absolute() {
        PathBuf::from(word)
    } else {
        let Some(cwd) = &who.cwd else { return false };
        cwd.join(word)
    };
    same_file(&at, Path::new(script))
}

/// What an interpreter is known by when it moves (`moved_interpreter`): its file name for one of
/// [`INTERPRETERS`] (`node`, `python3.15`), or for a framework Python's app
/// (`.../Python.framework/Versions/3.15/Resources/Python.app/Contents/MacOS/Python`), the
/// framework's version (`Python.framework/3.15`). None for any other program.
fn program_key(p: &Path) -> Option<String> {
    let up = |n: usize| p.ancestors().nth(n).and_then(Path::file_name).and_then(|f| f.to_str());
    let app = [(0, "Python"), (1, "MacOS"), (2, "Contents"), (3, "Python.app"), (4, "Resources")]
        .iter()
        .all(|(n, name)| up(*n) == Some(*name))
        && up(6) == Some("Versions")
        && up(7).is_some_and(|f| f.ends_with(".framework"));
    if app {
        return up(5).map(|version| format!("Python.framework/{version}"));
    }
    let name = up(0)?;
    is_interpreter(name).then(|| name.to_owned())
}

/// The names (`program_key`) a server's interpreter runs as: its own, the file it links to
/// (`python3` to `python3.15`), and a framework Python's app (`framework_app`).
fn interpreter_keys(interpreter: &str) -> Vec<String> {
    let p = Path::new(interpreter);
    [Some(p.to_path_buf()), std::fs::canonicalize(p).ok(), framework_app(interpreter)]
        .into_iter()
        .flatten()
        .filter_map(|p| program_key(&p))
        .collect()
}

/// Whether `who` runs the interpreter named by `keys` at whatever path: its argv's first word and
/// the executable the kernel says it runs are both that program (`program_key`). An interpreter
/// moves under a server that keeps running: Homebrew's next Cellar folder (`python@3.15/3.15.0`
/// to `3.15.2`), or a harness's own bundled runtime (Codex's `node`). Only the same program name
/// and version: another Python, or a program that renames itself (`exec -a node`), is not it.
#[cfg(unix)]
fn moved_interpreter(
    who: &crate::agent_host::tree::Identity,
    first: &str,
    keys: &[String],
) -> bool {
    let named = |p: &Path| program_key(p).is_some_and(|k| keys.contains(&k));
    named(Path::new(first)) && named(&who.exe)
}

/// Whether `who` is server `s` after it re-executed itself through a script of its own: an
/// interpreter (by argv and by the executable the kernel says it runs) running a script by
/// absolute path, whose argv then ends with the server's program by absolute path and exactly its
/// args (`/usr/bin/python3 /opt/t/shared_proxy.py /opt/t/lane-gh mcp` for `lane-gh mcp`). The pid
/// is the one the harness started for the server, so its argv still names it. Before, such a
/// server read as other work and kept every idle Claude session on a lane VM up (22 of 23 idle
/// sessions, about 4.3 GB).
#[cfg(unix)]
fn reexecuted(
    who: &crate::agent_host::tree::Identity,
    s: &Sidecar,
    program: impl Fn(&str) -> bool,
) -> bool {
    let [first, script, rest @ ..] = who.argv.as_slice() else { return false };
    let exe_is_interpreter =
        who.exe.file_name().and_then(|n| n.to_str()).is_some_and(is_interpreter);
    let Some(at) = rest.len().checked_sub(s.args.len() + 1) else { return false };
    let Some((named, tail)) = rest.get(at..).and_then(<[String]>::split_first) else {
        return false;
    };
    is_interpreter(first)
        && exe_is_interpreter
        && script.starts_with('/')
        && named.starts_with('/')
        && program(named)
        && tail == s.args.as_slice()
}

/// Whether `who`'s executable is the file `w` names: the same path, or the same file once both
/// are canonical (a symlinked install, `/private/var` for `/var`). Only an absolute `w` is
/// canonicalized: a relative one would resolve in acpmux's folder (`resolved` holds a server's in
/// the harness's). Or `who` was started from `w` (its exec path, which the kernel recorded at
/// exec and argv cannot change), and an update moved the file since: sr2's renames the binary it
/// replaces (`sr2` runs as `sr2.prev`), Claude Code's points its launcher link at a new version.
/// Before, each such harness stayed up idle for good (107 resident on one Mac, cap 16).
#[cfg(unix)]
fn runs_file(who: &crate::agent_host::tree::Identity, w: &str) -> bool {
    let w = Path::new(w);
    w == who.exe
        || (w.is_absolute()
            && (same_file(w, &who.exe) || who.exec.as_deref().is_some_and(|exec| exec == w)))
}

/// Whether `a` and `b` are one file once both are canonical; false when either is not there.
fn same_file(a: &Path, b: &Path) -> bool {
    let canonical = |p: &Path| std::fs::canonicalize(p).ok();
    canonical(a).is_some_and(|a| canonical(b) == Some(a))
}

/// The app a framework build of Python (Homebrew's, python.org's) runs a script through: its
/// `Versions/X/bin/python3.X` execs `Versions/X/Resources/Python.app/Contents/MacOS/Python`, so a
/// `#!/usr/bin/env python3` server runs as that app, never as the `python3` its line names. None
/// for any other interpreter.
fn framework_app(interpreter: &str) -> Option<PathBuf> {
    let real = std::fs::canonicalize(interpreter).ok()?;
    let name = real.file_name()?.to_str()?;
    let bin = real.parent()?;
    let framework = bin.parent()?.parent()?.file_name()? == "Versions"
        && bin.parent()?.parent()?.parent()?.extension()? == "framework";
    (name.starts_with("python") && is_interpreter(name) && bin.file_name()? == "bin" && framework)
        .then(|| bin.with_file_name("Resources/Python.app/Contents/MacOS/Python"))
}

/// Whether `w` names one of [`INTERPRETERS`] (`python3.12` included).
fn is_interpreter(w: &str) -> bool {
    let name = Path::new(w).file_name().map(|n| n.to_string_lossy().into_owned());
    let name = name.unwrap_or_default();
    INTERPRETERS.iter().any(|i| {
        name.strip_prefix(i)
            .is_some_and(|rest| rest.chars().all(|c| c.is_ascii_digit() || c == '.'))
    })
}

/// A launcher: an interpreter running a script by path (`node /home/u/.local/bin/codex -c x
/// app-server`, npm's Codex launcher). Its script's file name and the args after the script.
/// Argv is the leader's own to rewrite too, so the executable the kernel says it runs must be
/// that interpreter: the file argv names, or for a bare name (`node`, as `#!/usr/bin/env node`
/// runs it), the one the harness's `path` runs for that name. With no `path` known, a bare name
/// is no launcher.
#[cfg(unix)]
fn launcher<'a>(
    who: &'a crate::agent_host::tree::Identity,
    path: Option<&str>,
) -> Option<Launcher<'a>> {
    let [interp, script, args @ ..] = who.argv.as_slice() else { return None };
    if !is_interpreter(interp) || !script.starts_with('/') {
        return None;
    }
    let runs_interp = if interp.contains('/') {
        runs_file(who, interp)
    } else {
        path.and_then(|path| first_on_path(interp, path)).is_some_and(|i| runs_file(who, &i))
    };
    if !runs_interp {
        return None;
    }
    let name = Path::new(script).file_name()?.to_str()?;
    Some(Launcher { name, script, args, install: npm_install(Path::new(script))? })
}

/// A launcher (`launcher`): its script's file name, the args after the script, and the npm install
/// that holds the script (`npm_install`).
struct Launcher<'a> {
    name: &'a str,
    /// The script by the path the leader named it (`/home/u/.local/bin/gemini`).
    script: &'a str,
    args: &'a [String],
    install: PathBuf,
}

/// The npm install that holds `script`: the outermost `node_modules` folder above the file it
/// really is (`<prefix>/bin/codex` links to `<prefix>/lib/node_modules/@openai/codex/bin/codex.js`).
/// npm puts the package's native program there too, nested in the package or hoisted beside it.
/// None for a script that is not in a `node_modules` folder.
fn npm_install(script: &Path) -> Option<PathBuf> {
    let real = std::fs::canonicalize(script).ok()?;
    real.ancestors()
        .filter(|a| a.file_name().is_some_and(|n| n == "node_modules"))
        .last()
        .map(Path::to_path_buf)
}

/// Whether `who` is the program a launcher (`launcher`) runs for itself: a program by absolute
/// path, not an interpreter, with the launcher's script name and exactly its args, and the file
/// the kernel says it runs. npm's Codex launcher runs its native `.../vendor/<triple>/bin/codex`
/// with its own args and relays stdio: that child is the harness, so its children are the
/// harness's children. Argv is the process's own to rewrite (`exec -a /tmp/codex ...`), so the
/// executable must be that program too, and it must be in the launcher's own npm install
/// (`npm_install`): a `codex` with the same args elsewhere (`/tmp/codex`) is other work.
#[cfg(unix)]
fn relays(who: &crate::agent_host::tree::Identity, launcher: &Launcher) -> bool {
    let [program, args @ ..] = who.argv.as_slice() else { return false };
    program.starts_with('/')
        && !is_interpreter(program)
        && Path::new(program).file_name().and_then(|n| n.to_str()) == Some(launcher.name)
        && args == launcher.args
        && runs_file(who, program)
        && std::fs::canonicalize(&who.exe).is_ok_and(|exe| exe.starts_with(&launcher.install))
}

/// Whether `who`, the leader's own child, is the launcher run again by the same interpreter with
/// interpreter options of its own: gemini-cli relaunches itself as
/// `.../node --max-old-space-size=N .../bin/gemini --experimental-acp` and that child is the
/// agent. Before, it was no relay (an interpreter, not a native program), so every idle Gemini
/// harness was refused for its own relaunch and its orphaned host never ended: on one Mac 58 such
/// hosts ran for days and held 504 of its 511 pseudo-terminals, so no terminal could open
/// (https://github.com/manaflow-ai/cmux/issues/76980). The child's executable must be the file
/// the leader runs, its argv `INTERPRETER [-OPTION...] SCRIPT ARGS` with the leader's script path
/// and exactly its args; an option's value must be joined to it (`--max-old-space-size=N`), so a
/// word that is not an option can only be the script.
#[cfg(unix)]
fn relaunches(
    who: &crate::agent_host::tree::Identity,
    leader: &crate::agent_host::tree::Identity,
    launcher: &Launcher,
) -> bool {
    let [interp, rest @ ..] = who.argv.as_slice() else { return false };
    let options = rest.iter().take_while(|w| w.starts_with('-')).count();
    let [script, args @ ..] = &rest[options..] else { return false };
    is_interpreter(interp)
        && options > 0
        && runs_file(who, interp)
        && (who.exe == leader.exe || same_file(&who.exe, &leader.exe))
        && script == launcher.script
        && args == launcher.args
}

/// A native wrapper (`wrapper`): the agent it names and the args it passes on.
struct Wrapper<'a> {
    name: &'a str,
    /// `name` with the account number sr2 puts after it dropped (`claude2`: `claude`).
    agent: &'a str,
    args: &'a [String],
}

/// A native wrapper harness: a program, not an interpreter, run as `WRAPPER NAME ARGS` with at
/// least one arg (`sr2 claude -p ...`, `sr codex -c ... app-server`; `sr2 claude2 ...` names
/// `claude` for an account, or `claude2` itself). It runs the agent `NAME`
/// as its child with those args plus its own (`relays_for`), and that child starts the MCP
/// servers. Argv is the leader's own to rewrite too, so the executable the kernel says it runs
/// must be the wrapper: the file argv names, or for a bare name, the one the harness's `path`
/// runs. An agent run directly (`claude -p ...`, `codex app-server`) is no wrapper: its first arg
/// is a flag, or it has no args after it.
#[cfg(unix)]
fn wrapper<'a>(
    who: &'a crate::agent_host::tree::Identity,
    path: Option<&str>,
) -> Option<Wrapper<'a>> {
    let [program, name, args @ ..] = who.argv.as_slice() else { return None };
    let bare = !name.is_empty()
        && !name.starts_with('-')
        && name.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'));
    if args.is_empty() || !bare || is_interpreter(program) {
        return None;
    }
    // sr2 names an account's agent with a number after it (`sr2 claude2`) and runs `claude`.
    let agent = name.trim_end_matches(|c: char| c.is_ascii_digit());
    let agent = if agent.is_empty() { name.as_str() } else { agent };
    let runs_wrapper = if program.contains('/') {
        program.starts_with('/') && runs_file(who, program)
    } else {
        path.and_then(|path| first_on_path(program, path)).is_some_and(|w| runs_file(who, &w))
    };
    runs_wrapper.then_some(Wrapper { name, agent, args })
}

/// Whether `who`, a child of a native wrapper (`wrapper`), is the agent it relays to: a program
/// by absolute path, not an interpreter, named the wrapper's `NAME` or `<prefix>-NAME`
/// (`cmux-codex` for `sr codex`), whose args hold the wrapper's args unchanged in one run (the
/// wrapper adds its own before them or after them), and the file the kernel says it runs. Or a
/// bare name that is the program the harness's `path` runs and the kernel says it runs: `wrapper
/// codex ARGS` execs `codex ARGS` by name. Before, every such idle chat stayed up for good.
#[cfg(unix)]
fn relays_for(
    who: &crate::agent_host::tree::Identity,
    wrapper: &Wrapper,
    path: Option<&str>,
) -> bool {
    let [_, args @ ..] = who.argv.as_slice() else { return false };
    names_agent(who, wrapper, path) && carries_wrapper_args(args, wrapper.args)
}

/// Whether `who` runs the agent a native wrapper (`wrapper`) names: a program not an interpreter,
/// named the wrapper's `NAME` or `<prefix>-NAME`, and the file the kernel says it runs, given by
/// absolute path or by a bare name that the harness's `path` resolves to that file (`wrapper codex
/// ARGS` execs `codex ARGS` by name).
#[cfg(unix)]
fn names_agent(
    who: &crate::agent_host::tree::Identity,
    wrapper: &Wrapper,
    path: Option<&str>,
) -> bool {
    let Some(program) = who.argv.first() else { return false };
    let Some(file) = Path::new(program).file_name().and_then(|n| n.to_str()) else {
        return false;
    };
    let named = [wrapper.name, wrapper.agent].into_iter().any(|name| {
        file == name
            || file
                .strip_suffix(name)
                .and_then(|prefix| prefix.strip_suffix('-'))
                .is_some_and(|prefix| !prefix.is_empty())
    });
    let runs_agent = if program.starts_with('/') {
        runs_file(who, program)
    } else {
        !program.contains('/')
            && path
                .and_then(|path| first_on_path(program, path))
                .is_some_and(|w| runs_file(who, &w))
    };
    !is_interpreter(program) && named && runs_agent
}

/// Whether `who` names a `--session-id` other than its wrapper's: another session's agent, which
/// the census counts as other work even when it is the wrapper's only child and runs only servers.
#[cfg(unix)]
fn names_other_session(who: &crate::agent_host::tree::Identity, wrapper: &Wrapper) -> bool {
    let [_, args @ ..] = who.argv.as_slice() else { return false };
    matches!((session_id(args), session_id(wrapper.args)), (Some(own), Some(its)) if own != its)
}

/// The session `args` name with `--session-id S` or `--session-id=S`, if any.
#[cfg(unix)]
fn session_id(args: &[String]) -> Option<&str> {
    args.iter().enumerate().find_map(|(i, a)| {
        a.strip_prefix("--session-id=").or_else(|| {
            (a == "--session-id").then(|| args.get(i + 1).map(String::as_str)).flatten()
        })
    })
}

/// Whether an agent's `args` hold its wrapper's `passed` in one run, unchanged. A wrapper's own
/// flags (`--autocompact N`, `--app`: the wrapper draws or consumes them, `terminal_autocompact.rs`) may
/// be gone or moved in the agent's argv, so the run without them counts too, when something is
/// left to tell the agent apart (`--session-id S`, `--mcp-config F`). A wrapper may also take the
/// `--settings F` it is given into the settings file it writes (`--settings /tmp/.../settings.json`
/// first in its agent's argv), so that pair is its own too. Before, a wrapper started
/// with `--autocompact N --app ...` never matched its own `claude`, and idle chats whose
/// tree was only that `claude` and one MCP server stayed up (190-204 MB each).
#[cfg(unix)]
fn carries_wrapper_args(args: &[String], passed: &[String]) -> bool {
    let carries = |run: &[String]| !run.is_empty() && args.windows(run.len()).any(|w| w == run);
    if carries(passed) {
        return true;
    }
    let mut own = Vec::new();
    let mut words = passed.iter();
    while let Some(w) = words.next() {
        match w.as_str() {
            "--autocompact" | "--settings" => {
                words.next();
            }
            "--app" => {}
            w if w.starts_with("--autocompact=") || w.starts_with("--settings=") => {}
            _ => own.push(w.clone()),
        }
    }
    own.len() < passed.len() && carries(&own)
}

/// Whether `who` is a Claude Code Bash-tool shell: `/bin/zsh -c source ~/.claude/shell-snapshots/...`
/// or its `/bin/bash -c fifo=$1 out=$2 limit=$3 ...` wrapper, by absolute path, the file the kernel
/// says it runs. One left under an idle harness is the finished turn's: a live background task is
/// registered with the session and keeps it up before the census runs (`Hub::idle_ready`), so
/// the census does not count these, and the harness's end takes them and what runs under them.
/// Before, one such shell (with its ugrep or tail) kept 20 idle chats up, 190-567 MB each.
#[cfg(unix)]
fn is_tool_shell(who: &crate::agent_host::tree::Identity) -> bool {
    let [program, flag, rest @ ..] = who.argv.as_slice() else { return false };
    let name = Path::new(program).file_name().and_then(|n| n.to_str());
    let script = rest.join(" ");
    program.starts_with('/')
        && matches!(name, Some("zsh" | "bash" | "sh"))
        && flag == "-c"
        && runs_file(who, program)
        && ((script.starts_with("source ") && script.contains("/.claude/shell-snapshots/"))
            || script.starts_with("fifo=$1 "))
}

#[cfg(unix)]
/// The args a leader passes on: its argv after its program, or for an interpreter running a
/// script, after the script (`python3 /tools/codex-review-box -c x app-server`: `-c x app-server`).
fn leader_args(who: &crate::agent_host::tree::Identity) -> &[String] {
    let skip = if who.argv.first().is_some_and(|w| is_interpreter(w)) { 2 } else { 1 };
    who.argv.get(skip..).unwrap_or_default()
}

/// A bubblewrap sandbox (`bwrap OPTIONS -- COMMAND`): the command it runs and the `PATH` that
/// command gets (its `--setenv PATH`, else `path`, the one it inherits).
#[cfg(unix)]
struct Sandbox {
    command: Vec<String>,
    path: Option<String>,
}

/// `who` as a sandbox that runs the harness itself: `bwrap` (the file argv names, or for a bare
/// name the one `path` runs, and the executable the kernel says it runs), whose command after `--`
/// holds `args`, the leader's own (`leader_args`), unchanged in one run. A wrapper harness (a
/// reviewer's box) runs its agent so: `python3 BOX ARGS` -> `bwrap ... -- python3 INNER -- codex.js
/// ARGS`, and bwrap's pid-namespace child is `bwrap` with the same argv. A sandbox the agent runs
/// a command in names no such args, so it is never one.
#[cfg(unix)]
fn sandbox(
    who: &crate::agent_host::tree::Identity,
    path: Option<&str>,
    args: &[String],
) -> Option<Sandbox> {
    let program = who.argv.first()?;
    if args.is_empty() || Path::new(program).file_name()? != "bwrap" {
        return None;
    }
    let runs_bwrap = if program.contains('/') {
        program.starts_with('/') && runs_file(who, program)
    } else {
        path.and_then(|path| first_on_path(program, path)).is_some_and(|b| runs_file(who, &b))
    };
    let split = who.argv.iter().position(|w| w == "--")?;
    let (options, after) = who.argv.split_at_checked(split)?;
    let command = after.get(1..)?;
    if !runs_bwrap || command.is_empty() || !command.windows(args.len()).any(|run| run == args) {
        return None;
    }
    let set_path = options.windows(3).rev().find_map(|w| match w {
        [flag, name, value] if flag == "--setenv" && name == "PATH" => Some(value),
        _ => None,
    });
    let cleared = options.iter().any(|w| w == "--clearenv");
    let path = match set_path {
        Some(value) => Some(value.clone()),
        None if cleared => None,
        None => path.map(str::to_owned),
    };
    Some(Sandbox { command: command.to_vec(), path })
}

/// Whether `who` runs a sandbox's command itself (the box's entry, or a fork of it that kept its
/// argv: the review box's forwarder): exactly its argv, and the executable its program names.
#[cfg(unix)]
fn runs_command(who: &crate::agent_host::tree::Identity, sandbox: &Sandbox) -> bool {
    let Some(program) = sandbox.command.first() else { return false };
    let is_program = if program.contains('/') {
        program.starts_with('/') && runs_file(who, program)
    } else {
        sandbox
            .path
            .as_deref()
            .and_then(|path| first_on_path(program, path))
            .is_some_and(|p| runs_file(who, &p))
    };
    who.argv == sandbox.command && is_program
}

/// Whether `who` runs one of the harness's own helper programs: an absolute path in the same
/// folder as a relayed harness program (`relays`), named after it (`.../bin/codex-code-mode-host`
/// beside `.../bin/codex`), and the file the kernel says it runs. Only the helper itself: what
/// runs under it is judged on its own.
///
/// A helper of the same release elsewhere is its own too (`own_helper`): the yield floor's
/// folder, whose `codex-package.json` links to the cask's, runs the cask's host.
#[cfg(unix)]
fn part_of(who: &crate::agent_host::tree::Identity, harness_programs: &[String]) -> bool {
    let Some(program) = who.argv.first().filter(|w| w.starts_with('/')) else {
        return false;
    };
    own_helper(program, harness_programs) && runs_file(who, program)
}

/// Whether `helper`, by absolute path, is a helper of one of the harness's programs: named after
/// it (`codex-code-mode-host` for `codex` or `codex.heal-<stamp>`), and beside it or in an install
/// of the same release (`same_release`).
fn own_helper(helper: &str, harness_programs: &[String]) -> bool {
    let helper = Path::new(helper);
    let Some(name) = helper.file_name().and_then(|n| n.to_str()) else { return false };
    helper.is_absolute()
        && harness_programs.iter().map(Path::new).any(|h| {
            let Some(stem) = h.file_name().and_then(|n| n.to_str()).map(program_stem) else {
                return false;
            };
            name.starts_with(&format!("{stem}-"))
                && (helper.parent() == h.parent() || same_release(h, helper, stem))
        })
}

/// Whether two programs are of one release, told by the installs themselves: each in a `bin`
/// whose install's `<stem>-package.json` (`package_install`) is one file. The Codex yield floor
/// (leo-workspace `codex_yield_floor.py`) runs Codex from `~/.cache/codex-yield-floor/<version>/`
/// with that manifest a link to the cask's, and relays code mode to the cask's own
/// `codex-code-mode-host`.
fn same_release(a: &Path, b: &Path, stem: &str) -> bool {
    let manifest = |p: &Path| {
        let bin = p.parent().filter(|bin| bin.file_name().is_some_and(|n| n == "bin"))?;
        Some(bin.parent()?.join(format!("{stem}-package.json")))
    };
    manifest(a).zip(manifest(b)).is_some_and(|(a, b)| b.is_file() && same_file(&a, &b))
}

/// A relay to one of the harness's helpers (`own_helper`): an interpreter by absolute path,
/// the file the kernel says it runs, running a script by path whose args name that helper and
/// then the args it passes on (`node .../codex_yield_floor_grpc.cjs 30000
/// <cask>/bin/codex-code-mode-host --listen grpc+stdio://`). The helper and those args, so its
/// child running exactly them is the helper too. Before, the relay was other work, so since the
/// yield floor (leo-workspace#6424) no idle Codex chat paused: 34 done chats on one Mac were each
/// refused `not_idle (process)`.
#[cfg(unix)]
fn helper_relay(
    who: &crate::agent_host::tree::Identity,
    harness_programs: &[String],
) -> Option<(String, Vec<String>)> {
    let [interpreter, script, rest @ ..] = who.argv.as_slice() else { return None };
    if !interpreter.starts_with('/')
        || !is_interpreter(interpreter)
        || !runs_file(who, interpreter)
        || !script.starts_with('/')
    {
        return None;
    }
    let mut words = rest.iter().skip_while(|w| !own_helper(w, harness_programs));
    let helper = words.next()?.clone();
    Some((helper, words.cloned().collect()))
}

/// The leader's own program when it is a native harness program by absolute path, not an
/// interpreter, the file the kernel says it runs, and inside an npm install (`npm_install`): what
/// a Codex session runs once npm's launcher is gone. Its helpers (`part_of`) are then the
/// harness's. Before, only a relayed program had helpers, so every idle Codex session whose
/// leader was the native program kept it, its `codex-code-mode-host` and its MCP servers up for
/// good (29 of 42 idle sessions, about 3.6 GB, on one lane VM). A program in a shared folder
/// (`/usr/local/bin/claude`) gets none: there `claude-*` is any program.
///
/// Codex's own installer puts the program in `.../packages/standalone/releases/<version>/bin/`
/// and links it from a shared `bin` (`~/.local/bin/codex`), so the leader's argv names the link
/// while its `codex-code-mode-host` runs from the release folder. For such a leader its helpers
/// are the ones beside the file it runs (`standalone_install`). Before, the helper was never the
/// harness's, so an idle Codex chat started through the link never hibernated: two such chats
/// on one Mac kept 115 processes (their MCP servers, one set per agent thread) up for 17 and 36
/// hours.
#[cfg(unix)]
fn native_leader(who: &crate::agent_host::tree::Identity) -> Option<String> {
    let program = who.argv.first().filter(|w| w.starts_with('/'))?;
    if is_interpreter(program) || !runs_file(who, program) {
        return None;
    }
    let exe = std::fs::canonicalize(&who.exe).ok()?;
    if npm_install(&exe).is_some() {
        return Some(program.clone());
    }
    (standalone_install(&exe) || package_install(&exe)).then(|| exe.to_string_lossy().into_owned())
}

/// The program's own name without what a rename appends: `codex` for `codex.heal-<stamp>`,
/// `codex.stuck-<stamp>` or `codex.prev`. A healer copies a hung
/// binary to `codex.heal-<stamp>` and points the link at it, so the running leader's executable
/// is that copy while its `codex-code-mode-host` keeps its own name.
fn program_stem(name: &str) -> &str {
    name.split_once('.').map_or(name, |(stem, _)| stem)
}

/// Whether the canonical `exe` is a program of a Codex package install, told by the install
/// itself, not by where it is: `<install>/bin/<program>` with `<install>/<stem>-package.json`,
/// the manifest Codex's package layout writes beside `bin` (`codex-package.json`, naming
/// `bin/codex` its entrypoint). Homebrew's cask (`.../Caskroom/codex/<version>/`) and Codex's
/// own installer both lay it out so; a shared `bin` has no such manifest. Before, a leader
/// installed by the cask had no helpers: its idle `codex-code-mode-host` was other work, so no
/// idle cask Codex session ever hibernated (17 idle sessions stayed resident on one Mac against a
/// cap of 16, `session pause` refusing each `not_idle`).
fn package_install(exe: &Path) -> bool {
    let Some(bin) = exe.parent() else { return false };
    let Some(name) = exe.file_name().and_then(|n| n.to_str()) else { return false };
    let manifest = format!("{}-package.json", program_stem(name));
    bin.file_name().is_some_and(|n| n == "bin")
        && bin.parent().is_some_and(|install| install.join(&manifest).is_file())
}

/// Whether the canonical `exe` is a program of Codex's standalone install:
/// `.../packages/standalone/releases/<version>/bin/<program>`. A program there is never a shared
/// `bin`'s, so `codex-*` beside it is the release's own.
fn standalone_install(exe: &Path) -> bool {
    let mut up = exe.ancestors().skip(1).map(Path::file_name);
    up.next().flatten().is_some_and(|n| n == "bin")
        && up.next().flatten().is_some()
        && up.next().flatten().is_some_and(|n| n == "releases")
        && up.next().flatten().is_some_and(|n| n == "standalone")
}

/// `Busy` with the first process that is neither a server (a child of the harness), under one, the
/// harness's relayed program (`relays`, or a native wrapper's agent: `relays_for`) nor one of its
/// helpers (`part_of`). Each is told by its identity (`identity_of`: exact argv, executable and
/// folder), the leader's own included (`launcher` or `wrapper`, a bare name looked up on `path`,
/// the harness's `PATH`), never by the line `ps`
/// prints; one whose identity cannot be read is none of them.
#[cfg(unix)]
pub(crate) fn classify(
    found: &[crate::agent_host::tree::Under],
    leader: u32,
    sidecars: &[Sidecar],
    path: Option<&str>,
    identity_of: impl Fn(u32) -> Option<crate::agent_host::tree::Identity>,
) -> Census {
    match unknowns(found, leader, sidecars, path, identity_of).first() {
        Some(p) => {
            let first = p.args.split_whitespace().next().unwrap_or_default();
            let comm = Path::new(first).file_name().map_or(first.into(), |n| n.to_string_lossy());
            Census::Busy { pid: p.pid, comm: comm.into_owned() }
        }
        None => Census::Clear,
    }
}

/// Every process of `found` that [`classify`] knows as none of the harness's own: what keeps an
/// idle harness up, in `found`'s order (`hub/wait_handoff.rs` reads them all).
#[cfg(unix)]
pub(crate) fn unknowns<'a>(
    found: &'a [crate::agent_host::tree::Under],
    leader: u32,
    sidecars: &[Sidecar],
    path: Option<&str>,
    identity_of: impl Fn(u32) -> Option<crate::agent_host::tree::Identity>,
) -> Vec<&'a crate::agent_host::tree::Under> {
    use crate::agent_host::tree::Identity;
    let leader_identity = identity_of(leader);
    let launched = leader_identity.as_ref().and_then(|who| launcher(who, path));
    let wrapped = match &launched {
        None => leader_identity.as_ref().and_then(|who| wrapper(who, path)),
        Some(_) => None,
    };
    let passed_on = leader_identity.as_ref().map(leader_args).unwrap_or_default();
    // The servers grow by those the wrapper gave its agent (below).
    let mut sidecars: Vec<Sidecar> = sidecars.to_vec();
    // The leader's sandboxes (`sandbox`) and, inside them, the launchers they run with the
    // leader's args (each with the `PATH` of its box): both are the harness.
    let mut boxes: Vec<(u32, Sandbox)> = Vec::new();
    let mut boxed_launchers: Vec<(u32, Identity, Option<String>)> = Vec::new();
    let mut harness: Vec<u32> = vec![leader];
    let mut harness_programs: Vec<String> = Vec::new();
    // A leader that is itself a native program in an npm install (the Codex launcher replaced by
    // `.../vendor/<triple>/bin/codex`) has its helpers beside it too (`codex-code-mode-host`),
    // as a relayed one does (`native_leader`).
    if launched.is_none()
        && wrapped.is_none()
        && let Some(program) = leader_identity.as_ref().and_then(native_leader)
    {
        harness_programs.push(program);
    }
    let mut parts: Vec<u32> = Vec::new();
    // Relays to a helper (`helper_relay`): the relay, the helper it runs and the args it passes.
    let mut helper_relays: Vec<(u32, String, Vec<String>)> = Vec::new();
    let mut allowed: Vec<u32> = Vec::new();
    // Each child's identity is read once, however many passes look at it.
    let mut identities: std::collections::HashMap<u32, Option<Identity>> =
        std::collections::HashMap::new();
    // A native wrapper whose agent does not carry its args unchanged (`relays_for` fails: a
    // wrapper whose `claude2 -p ...` runs `claude` with args of its own): the wrapper's only child, the agent it
    // names by its executable, whose own children are all the harness's servers, is the
    // harness. One wrapper level: what runs under that agent is judged as the harness's children.
    if let Some(w) = &wrapped
        && let [only] = found.iter().filter(|p| p.ppid == leader).collect::<Vec<_>>().as_slice()
    {
        let agent = identities
            .entry(only.pid)
            .or_insert_with(|| identity_of(only.pid))
            .as_ref()
            .is_some_and(|who| names_agent(who, w, path) && !names_other_session(who, w));
        let server = |pid: u32| {
            let who = identities.entry(pid).or_insert_with(|| identity_of(pid));
            who.as_ref().is_some_and(|who| sidecars.iter().any(|s| runs(who, s)))
        };
        let below: Vec<u32> = found.iter().filter(|p| p.ppid == only.pid).map(|p| p.pid).collect();
        if agent && !below.is_empty() && below.into_iter().all(server) {
            harness.push(only.pid);
        }
    }
    let mut grew = true;
    while grew {
        grew = false;
        for p in found {
            if harness.contains(&p.pid) || parts.contains(&p.pid) || allowed.contains(&p.pid) {
                continue;
            }
            if allowed.contains(&p.ppid) {
                allowed.push(p.pid);
                grew = true;
                continue;
            }
            // A relay's child running exactly the helper and args it relays to is that helper.
            if let Some((_, helper, args)) = helper_relays.iter().find(|(pid, ..)| *pid == p.ppid) {
                let who = identities.entry(p.pid).or_insert_with(|| identity_of(p.pid));
                if who.as_ref().is_some_and(|who| {
                    who.argv
                        .split_first()
                        .is_some_and(|(w, rest)| w == helper && rest == args.as_slice())
                        && runs_file(who, helper)
                }) {
                    parts.push(p.pid);
                    grew = true;
                }
                continue;
            }
            // The harness starts its servers, its relayed program and its helpers itself: only
            // its own children can be one.
            if !harness.contains(&p.ppid) {
                continue;
            }
            let Some(who) = &*identities.entry(p.pid).or_insert_with(|| identity_of(p.pid)) else {
                continue;
            };
            let in_box = boxes.iter().find(|(pid, _)| *pid == p.ppid).map(|(_, b)| b);
            let boxed_launcher = boxed_launchers
                .iter()
                .find(|(pid, ..)| *pid == p.ppid)
                .and_then(|(_, l, box_path)| launcher(l, box_path.as_deref()));
            if sidecars.iter().any(|s| runs(who, s)) {
                allowed.push(p.pid);
            } else if (p.ppid == leader || in_box.is_some())
                && let Some(b) = sandbox(who, in_box.map_or(path, |b| b.path.as_deref()), passed_on)
            {
                // A sandbox the leader runs its agent in (the review box's `bwrap`, and bwrap's
                // own pid-namespace child), not one its agent runs a command in.
                harness.push(p.pid);
                boxes.push((p.pid, b));
            } else if boxes.iter().any(|(_, b)| runs_command(who, b)) {
                // The box's command itself, or a fork of it that kept its argv.
                harness.push(p.pid);
            } else if let Some(b) = in_box
                && launcher(who, b.path.as_deref()).is_some_and(|l| l.args == passed_on)
            {
                // What the box's command became (`exec node .../codex.js ARGS`): a launcher with
                // the leader's own args, whose relayed program is the agent (`relays`).
                harness.push(p.pid);
                boxed_launchers.push((p.pid, who.clone(), b.path.clone()));
            } else if launched.as_ref().is_some_and(|l| relays(who, l))
                || boxed_launcher.as_ref().is_some_and(|l| relays(who, l))
            {
                harness.push(p.pid);
                harness_programs.extend(who.argv.first().cloned());
            } else if p.ppid == leader
                && let (Some(l), Some(leader_who)) = (&launched, &leader_identity)
                && relaunches(who, leader_who, l)
            {
                // The launcher again with interpreter options (gemini-cli's relaunch): the agent.
                harness.push(p.pid);
            } else if let Some(w) =
                wrapped.as_ref().filter(|w| p.ppid == leader && relays_for(who, w, path))
            {
                // Only the wrapper's own child is its agent. A renamed agent (`cmux-codex` for
                // `sr codex`) has helpers beside it named after the agent the wrapper named
                // (`codex-code-mode-host`). An agent under its own name (`sr2 claude` runs
                // `/opt/homebrew/bin/claude`) gets none: its folder is often a shared `bin`,
                // where `claude-*` is any program.
                harness.push(p.pid);
                // The servers of each `--mcp-config` the wrapper put in its agent's argv, as the
                // kernel has it, count as the leader's do (`with_leader_configs`): a wrapper gives its
                // `claude` a per-chat tool server so, which read as work left running.
                let folder = who.cwd.clone().unwrap_or_default();
                let given = mcp_configs(who.argv.get(1..).unwrap_or_default(), who.cwd.as_deref());
                for s in resolved(given, path.unwrap_or_default(), &folder) {
                    if !sidecars.contains(&s) {
                        sidecars.push(s);
                    }
                }
                let program = who.argv.first().map(Path::new);
                if program.and_then(Path::file_name).is_some_and(|f| f != w.name && f != w.agent)
                    && let Some(program) = program
                {
                    let named = program.with_file_name(w.agent);
                    harness_programs.push(named.to_string_lossy().into_owned());
                }
            } else if is_tool_shell(who) {
                // A leftover Bash-tool shell of the harness: ends with it, with what runs under it.
                allowed.push(p.pid);
            } else if part_of(who, &harness_programs) {
                parts.push(p.pid);
            } else if let Some((helper, args)) = helper_relay(who, &harness_programs) {
                parts.push(p.pid);
                helper_relays.push((p.pid, helper, args));
            } else {
                continue;
            }
            grew = true;
        }
    }
    let known = |pid: &u32| harness.contains(pid) || parts.contains(pid) || allowed.contains(pid);
    found.iter().filter(|p| !known(&p.pid)).collect()
}

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "sidecar_census_tests.rs"]
mod tests;
