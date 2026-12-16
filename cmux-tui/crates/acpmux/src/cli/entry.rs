//! The program behind the `acpmux` binary, callable from another binary.
//! The cmux multicall binary runs it as `cmux agent …` or `cmux acp …`; `display_name` names
//! the command in help and errors, and `daemon_prefix` is what the detached
//! daemon is started with (`<current exe> <prefix…> daemon run`).

use crate::cli::command::{Cli, Command, aliases, flatten};
use crate::cli::command_daemon::DaemonRunArgs;
#[cfg(test)]
use crate::cli::one_shot::ONE_SHOT_WORKERS;
use crate::cli::one_shot::{one_shot_kind, workers_for};
use crate::cli::run::run_client;
use crate::daemon::{DaemonOptions, connect};
use crate::errors;
use anyhow::Result;
use clap::{CommandFactory, FromArgMatches, Subcommand};
use std::ffi::OsString;

static ORIGINAL_ARGS: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();

/// The engine arguments, with the executable or cmux scope removed.
pub(crate) fn original_args() -> Option<&'static [String]> {
    ORIGINAL_ARGS.get().map(Vec::as_slice)
}

pub struct Invocation {
    /// The standalone binary or the invoking cmux scope.
    pub display_name: String,
    /// Arguments before `daemon run` when this program starts its daemon.
    pub daemon_prefix: Vec<OsString>,
    /// State directory when `ACPMUX_HOME` is unset (default `~/.acpmux`).
    pub home: Option<std::path::PathBuf>,
}

impl Default for Invocation {
    fn default() -> Self {
        Self { display_name: "acpmux".into(), daemon_prefix: Vec::new(), home: None }
    }
}

/// The whole `main` of a binary that is acpmux: the `acpmux` binary of this
/// package (the tests' and a local build's) and `acpmux-standalone`, the one
/// the packages ship, which has this crate without its `build-id` feature and
/// installs the build id itself first.
///
/// # Safety
///
/// Call it first in `main`, while no other thread runs: it removes variables
/// from the process environment.
pub unsafe fn process_main() -> Result<()> {
    // A terminal's launch credential names that one terminal: this process
    // and everything it starts serve many, so it is dropped before any thread
    // exists (plans/cmux-next/identity.md section 2).
    // SAFETY: the caller's contract: no other thread runs yet.
    unsafe { std::env::remove_var(crate::config::LAUNCH_CREDENTIAL_ENV) };
    // Nor does any of it act as the Chief whose host started it.
    for key in crate::config::CHIEF_CREDENTIAL_ENV {
        // SAFETY: as above, before any thread exists.
        unsafe { std::env::remove_var(key) };
    }
    // A HOME that is another account's folder (a privileged updater's restart can leave
    // HOME=/var/root) becomes this account's own, before anything reads it.
    #[cfg(unix)]
    if let Some(home) = crate::daemon::foreign_home_replacement() {
        eprintln!(
            "acpmux: HOME {:?} is another account's; using {}",
            std::env::var_os("HOME"),
            home.display()
        );
        // SAFETY: as above, before any thread exists.
        unsafe { std::env::set_var("HOME", &home) };
    }
    // A user process handed root's HOME (a root launcher's `sudo -u` without -H) takes its own
    // account's home, so it and everything it starts read the user's files (account_home.rs).
    // SAFETY: as above, before any thread exists.
    unsafe { crate::daemon::pin_account_home() };
    // gh runs through the gh-quota shim in everything this process starts (`gh_shim_path.rs`).
    #[cfg(unix)]
    // SAFETY: as above, before any thread exists.
    unsafe {
        crate::gh_shim_path::put_first()
    };
    crate::heap_profile::start();
    // glibc builds: sixteen malloc arenas, not eight per core (malloc_arenas.rs).
    // SAFETY: as above, before any thread exists.
    unsafe {
        cmux_tui_platform::malloc_arenas::cap(cmux_tui_platform::malloc_arenas::ACPMUX_ARENAS);
        // macOS: malloc read its space-efficient mode at exec; children start without it (malloc_space.rs).
        cmux_tui_platform::malloc_space::forget();
    }
    main(std::env::args_os().skip(1).collect(), Invocation::default())
}

/// Runs this process again (`execv`, same pid, same argv and descriptors) without the keys
/// [`crate::config::daemon_start_scrub`] names, when `args` is `daemon run` and the env holds
/// any. The env goes in the new image's exec, so nothing mutates this process's own env while
/// another thread may read it. An exec that fails is logged on stderr and the daemon runs on:
/// its children still drop the keys (`agent/command.rs`, `mcp_gateway::server_env`).
#[cfg(unix)]
fn daemon_run_without_turn_scope(args: &[OsString]) {
    use std::os::unix::process::CommandExt as _;
    let drop = crate::config::daemon_start_scrub(args, std::env::vars_os().map(|(k, _)| k));
    if drop.is_empty() {
        return;
    }
    let mut argv = std::env::args_os();
    let (Some(argv0), Ok(exe)) = (argv.next(), std::env::current_exe()) else { return };
    let mut command = std::process::Command::new(exe);
    command.arg0(argv0).args(argv).envs(cmux_tui_platform::malloc_space::child_env());
    for key in &drop {
        command.env_remove(key);
    }
    let error = command.exec();
    eprintln!(
        "acpmux daemon: could not start again without {}: {error}",
        drop.iter().map(|k| k.to_string_lossy()).collect::<Vec<_>>().join(", ")
    );
}

/// Run the acpmux command line. `args` excludes the program name.
pub fn main(args: Vec<OsString>, invocation: Invocation) -> Result<()> {
    // A launcher can hand us a blocked signal mask (an app thread that
    // blocks SIGTERM, SIGCHLD, ...). exec keeps the mask, and threads
    // inherit it, so SIGTERM would stay pending forever and child exits
    // would never be seen. Clear it before the runtime starts its threads.
    #[cfg(unix)]
    unsafe {
        let mut empty: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut empty);
        libc::pthread_sigmask(libc::SIG_SETMASK, &empty, std::ptr::null_mut());
    }
    // A daemon never serves with a Chief turn's tool scope in its env (`config::CHIEF_TOOL_SCOPE_ENV`):
    // a `daemon run` a launcher started with one runs itself again without it, before any thread
    // or child of its own exists.
    #[cfg(unix)]
    daemon_run_without_turn_scope(&args);
    crate::daemon::set_daemon_prefix(invocation.daemon_prefix.clone());
    // An agent host serves one harness for its controller; it has no CLI.
    // Its tier (`qos.rs`) is set before any thread starts.
    if args.first().is_some_and(|a| a == crate::agent_host::HOST_ARG) {
        crate::oom_rank::raise_agent();
        crate::qos::enter(crate::qos::Role::AgentHost);
        return crate::agent_host::host::main();
    }
    #[cfg(target_os = "macos")]
    if let Some(run) = crate::warm_shell::subcommand(&args) {
        return run;
    }
    // A background task's runner (`bg_run.rs`): one task, no CLI.
    if args.first().is_some_and(|a| a == crate::bg_run::RUN_ARG) {
        crate::oom_rank::raise_agent();
        crate::qos::enter(crate::qos::Role::BackgroundTaskRunner);
        return crate::bg_run::main();
    }
    // Every background task of this build, on one thread (`bg_supervisor.rs`): no CLI.
    #[cfg(unix)]
    if args.first().is_some_and(|a| a == crate::bg_supervisor::SUPERVISE_ARG) {
        crate::oom_rank::raise_agent();
        crate::qos::enter(crate::qos::Role::BackgroundTaskRunner);
        return crate::bg_supervisor::main(&args);
    }
    // A listener keeper across a service-manager restart (`daemon/listener_keeper.rs`).
    #[cfg(unix)]
    if args.first().is_some_and(|a| a == crate::daemon::listener_keeper::HOLD_ARG) {
        return crate::daemon::listener_keeper::main(args.get(1..).unwrap_or_default());
    }
    // A bench's sized chat, written by this build's store (`god_fixture.rs`): no daemon, no CLI.
    if args.first().is_some_and(|a| a == crate::god_fixture::SEED_CHAT_ARG) {
        return crate::god_fixture::seed_chat_main(args.get(1..).unwrap_or_default());
    }
    // A shared MCP server's relay for a harness, or the pool alone for a bench (`mcp_pool.rs`).
    #[cfg(unix)]
    if let Some(run) = crate::mcp_pool::subcommand(&args) {
        return run;
    }
    // A Codex chat's relay to its shared app-server, and that server's keeper (`codex_pool.rs`).
    if let Some(run) = crate::codex_pool::subcommand(&args) {
        return run;
    }
    // `acpmux collate stats|install` (`collate.rs`): no daemon, no runtime. A collate shim's own
    // call comes in as `run-vm --shim collate-PROGRAM` (below), whose exit the shell reads.
    if args.first().is_some_and(|a| a == crate::collate::SUBCOMMAND) {
        let rest: Vec<String> =
            args.iter().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
        return crate::collate::cli_main(&rest);
    }
    // Claude Code's PreToolUse hook for background shells (`bg_hook.rs`).
    if args.first().is_some_and(|a| a == crate::bg_hook::HOOK_ARG) {
        return crate::bg_hook::main(args.get(1).map(std::path::PathBuf::from));
    }
    // The census of subagent stops misread as the person's (`stop_note.rs`).
    if args.first().is_some_and(|a| a == crate::stop_note::CENSUS_ARG) {
        let rest: Vec<String> =
            args.iter().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
        return crate::stop_note::census_main(&rest);
    }
    // A parked wait (`parked_wait.rs`): one `sleep` handed to the platform, no CLI.
    if args.first().is_some_and(|a| a == crate::parked_wait::ARG) {
        let rest: Vec<String> =
            args.iter().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
        return crate::parked_wait::main(&rest);
    }
    // `cmux github` for an agent session on a machine added from a Mac (`github_lane_mint.rs`):
    // git's credential helper and the `gh` shim the session's env names. No runtime, no daemon
    // start; stdout is git's or gh's alone.
    #[cfg(unix)]
    if args.first().is_some_and(|a| a == crate::github_lane_mint::CLI_ARG) {
        crate::install_github_source();
        let rest: Vec<String> =
            args.iter().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
        let code = cmux_host::github_cli::run(&rest);
        // crash-allow: git and gh read this exit code (a helper's refusal, gh's own status); no runtime or daemon runs yet
        std::process::exit(i32::from(code));
    }
    // The held pipes' host (`hub_carrier_pipe_host.rs`): its own runtime, no daemon start.
    #[cfg(all(unix, feature = "hub-carrier"))]
    if args.first().is_some_and(|a| a == crate::hub_carrier_pipe_host::PIPE_HOST_ARG) {
        return crate::hub_carrier_pipe_host::main(args.get(1..).unwrap_or_default());
    }
    // A Codex start's PreToolUse hook in a filling checkout (`codex_repo_gate.rs`): no runtime.
    if args.first().is_some_and(|a| a == crate::codex_repo_gate::HOOK_ARG) {
        return crate::codex_repo_gate::main();
    }
    // A Codex start's dedupe hooks (`codex_dedupe.rs`): no runtime, and it fails open.
    if args.first().is_some_and(|a| a == crate::codex_dedupe::HOOK_ARG) {
        let event = args.get(1).and_then(|a| a.to_str());
        let dir = args.get(2).map(std::path::Path::new);
        return crate::codex_dedupe::main(event, dir);
    }
    #[cfg(target_os = "linux")]
    if args.first().is_some_and(|a| a == "__remote-sandbox-canary-unix") {
        return crate::linux_sandbox::keeper::canary_unix(args.get(1..).unwrap_or_default())
            .map_err(anyhow::Error::msg);
    }
    #[cfg(target_os = "linux")]
    if args.first().is_some_and(|a| a == "__remote-sandbox-canary-rename") {
        return crate::linux_sandbox::keeper::canary_rename(args.get(1..).unwrap_or_default())
            .map_err(anyhow::Error::msg);
    }
    #[cfg(target_os = "linux")]
    if args.first().is_some_and(|a| a == "__remote-sandbox-init") {
        crate::linux_sandbox::init::main(args.into_iter().skip(1).collect());
    }
    #[cfg(target_os = "linux")]
    if args.first().is_some_and(|a| a == "__remote-sandbox-keeper") {
        crate::linux_sandbox::keeper::main(args.into_iter().skip(1).collect());
    }
    if args.first().is_some_and(|arg| arg == crate::subscriptions::grok_hook::ARG) {
        return crate::subscriptions::grok_hook::run(args.get(1).and_then(|arg| arg.to_str()));
    }
    if let Some(home) = invocation.home.clone() {
        crate::config::set_home_override(home);
    }
    // A collate shim's call goes straight to the shim, before the CLI's grammar and runtime:
    // through them a call took 54 ms at the median on a fleet worker (`git --version`: 3 ms), and
    // under ten agents' load 150 ms, more than the search it budgets.
    if let Some(code) = collate_shim_call(&args) {
        exit_as_command(code);
    }
    // `--version` / `-V` needs neither clap's 100+ subcommand grammar tree nor a Tokio runtime.
    if is_bare_version_call(&args) {
        println!("{} {}", invocation.display_name, crate::hub::version_line());
        return Ok(());
    }
    let daemon = crate::daemon_priority::is_daemon_run(&args);
    let word_rule = runtime_workers(&args);
    let parsed = parse(args, invocation);
    // A one-shot call is scheduled as the daemon is, not as the agent that called it
    // (`daemon_priority.rs`): before the runtime starts, so its threads start there too.
    if parsed.cli.command.as_ref().and_then(one_shot_kind).is_some() {
        crate::daemon_priority::cli_join_daemon();
    }
    runtime_with(daemon, workers_for(word_rule, parsed.cli.command.as_ref()))?
        .block_on(async_main(parsed))
}

/// True when the caller asked only for the root version (`acpmux --version` or `-V`),
/// which can print directly without constructing clap's full subcommand grammar.
fn is_bare_version_call(args: &[OsString]) -> bool {
    matches!(args, [flag] if flag == "--version" || flag == "-V")
}

/// True when `argv` asks for help (`-h` / `--help` before `--`, or `help` as the command word),
/// so `parse` attaches help examples in a single grammar build instead of building `Cli::command()` twice.
fn wants_help(argv: &[OsString], at: usize) -> bool {
    argv.iter().skip(1).take_while(|a| *a != "--").any(|a| *a == "-h" || *a == "--help")
        || argv.get(at).is_some_and(|a| a == "help")
}

/// Ends this process with the exit of the command it ran for an agent's shell.
fn exit_as_command(code: i32) -> ! {
    // crash-allow: the agent's shell reads the command's own exit code, as if it ran here
    std::process::exit(code)
}

/// `run-vm --shim collate-PROGRAM -- ARGS` (what a collate shim runs, `collate.rs`): the exit of
/// [`crate::collate::shim_main`]. `None` for anything else, or a word that is not UTF-8 (the
/// CLI's own parse then answers it, as before).
fn collate_shim_call(args: &[OsString]) -> Option<i32> {
    let [run_vm, shim, program, dashes, rest @ ..] = args else { return None };
    if run_vm != "run-vm" || shim != "--shim" || dashes != "--" {
        return None;
    }
    let program = program.to_str()?.strip_prefix(crate::collate::SHIM_PREFIX)?;
    let rest: Vec<String> =
        rest.iter().map(|a| a.to_str().map(str::to_owned)).collect::<Option<_>>()?;
    Some(crate::collate::shim_main(program, &rest))
}

/// The stdio MCP servers acpmux gives each agent session (`agent_tools.rs`).
/// A harness starts a set of them for every thread it loads (a codex
/// subagent gets its own set, kept until the app-server exits), so a tokio
/// worker per core in each one adds up: about 100 tasks a set on a 32-core
/// machine, which filled the sessions slice's task cap on a fleet host.
const STDIO_MCP_SERVERS: [&str; 9] = [
    "acpmux-mcp",
    "subsession-mcp",
    "forum-mcp",
    "offer-mcp",
    "secret-mcp",
    "computer-use-mcp",
    "repo-mcp",
    "hosted-mcp",
    "github-mcp",
];

/// Worker threads of a stdio MCP server: it answers one client's requests
/// on one pipe. Still a multi-thread runtime, so `block_in_place` works.
const MCP_WORKERS: usize = 2;
/// Worker threads of `tools-mcp` (`tools_mcp.rs`), acpmux's own servers in one process per chat:
/// each call is a daemon request it waits on, so one worker serves them, and the process is a
/// main thread, this worker and the parent watch. Still a multi-thread runtime, so
/// `block_in_place` works.
const TOOLS_MCP_WORKERS: usize = 1;
/// The longest a stopping daemon waits for its queued log lines to be written: a log output
/// that takes no bytes must not keep a stopped daemon from exiting.
// timeout: a hang breaker on a local log write at exit, not a wait for a slow path; lines not written in time are dropped
const LOG_FLUSH_BUDGET: std::time::Duration = std::time::Duration::from_secs(1);
/// The final flush's least wait: the lines are in memory, so this is one write, not a disk sync.
// timeout: a log writer stuck on a full or hung disk; the process exits regardless.
const LOG_FLUSH_FLOOR: std::time::Duration = std::time::Duration::from_millis(50);

/// The worker count `args` (without the program name) runs with: None is
/// tokio's default, one per core.
fn runtime_workers(args: &[OsString]) -> Option<usize> {
    let mut words = args.iter().filter(|a| *a != "--json" && *a != "--suppress-reads");
    let command = words.next()?;
    // `bridge mcp` is the desktop apps' stdio server (`cli/bridge.rs`).
    let bridge_mcp = command == "bridge" && words.next().is_some_and(|a| a == "mcp");
    if command == crate::tools_mcp::ARG {
        return Some(TOOLS_MCP_WORKERS);
    }
    (bridge_mcp || STDIO_MCP_SERVERS.iter().any(|name| command == name)).then_some(MCP_WORKERS)
}

/// Each runtime worker's stack: 8 MiB in debug builds (the daemon's request futures such as
/// `dispatch_request` are large unoptimized and overflowed 2 MiB in `tests/durable_agents.rs`),
/// and 2 MiB in release builds where async state machines are optimized.
#[cfg(debug_assertions)]
pub const WORKER_STACK_BYTES: usize = 8 << 20;
#[cfg(not(debug_assertions))]
pub const WORKER_STACK_BYTES: usize = 2 << 20;

/// Worker threads for `daemon run`: capped at 2–4 by default so an idle daemon does not keep a
/// Tokio worker thread per CPU core alive; overridable via `ACPMUX_WORKERS`.
fn daemon_workers() -> usize {
    daemon_workers_from(
        std::env::var("ACPMUX_WORKERS").ok().as_deref(),
        std::thread::available_parallelism().ok().map(std::num::NonZeroUsize::get),
    )
}

fn daemon_workers_from(override_val: Option<&str>, parallelism: Option<usize>) -> usize {
    if let Some(n) = override_val.and_then(|v| v.trim().parse::<usize>().ok()).filter(|&n| n > 0) {
        return n;
    }
    parallelism.map(|n| n.clamp(2, 4)).unwrap_or(2)
}

#[cfg(test)]
fn runtime(args: &[OsString]) -> std::io::Result<tokio::runtime::Runtime> {
    runtime_with(crate::daemon_priority::is_daemon_run(args), runtime_workers(args))
}

fn runtime_with(daemon: bool, workers: Option<usize>) -> std::io::Result<tokio::runtime::Runtime> {
    let mut builder = tokio::runtime::Builder::new_multi_thread();
    builder.thread_stack_size(WORKER_STACK_BYTES);
    // The daemon outranks the work it supervises (`daemon_priority.rs`): its nice before any
    // runtime thread starts (they inherit it), and each runtime thread's QoS on macOS.
    if daemon {
        crate::daemon_priority::raise();
        builder.on_thread_start(crate::daemon_priority::thread_start);
        // Only a worker parks: a stall capture tells the workers from the blocking pool's threads,
        // which carry the same name, and a park is the stall watch's beat (`daemon/runtime_stall.rs`).
        builder.on_thread_park(crate::daemon::runtime_stall::parked);
        builder.on_thread_unpark(|| {
            crate::daemon::runtime_stall::unparked();
            crate::gauges::runtime_unparked();
        });
    }
    let workers = workers.or_else(|| daemon.then(daemon_workers));
    if let Some(workers) = workers {
        builder.worker_threads(workers);
    }
    builder.enable_all().build()
}

/// A command line read before any runtime exists: `--version`, `--help` and a refused command
/// end here with no thread started, and the runtime is sized for the command it will run.
struct Parsed {
    cli: Cli,
    json_out: bool,
}

/// The group words a session list is typed under (`sessions ls`): none of them has an `ls`.
pub(super) const LIST_GROUPS: &[&str] = &["session", "sessions", "s", "agent", "agents"];

/// `GROUP ls|list …` (a [`LIST_GROUPS`] word) is `ls …`, and a bare `sessions` is `ls`; true when
/// rewritten. Only the group word goes, so the filters and flags after it stay `ls`'s.
pub(super) fn list_group_is_ls(argv: &mut Vec<OsString>, at: usize) -> bool {
    let word = |i: usize| argv.get(i).and_then(|a| a.to_str());
    let Some(group) = word(at).filter(|w| LIST_GROUPS.contains(w)) else { return false };
    let next = word(at + 1);
    if matches!(next, Some("ls" | "list")) {
        argv.remove(at);
        return true;
    }
    if group == "sessions"
        && (next.is_none() || next.is_some_and(|w| w.starts_with('-')))
        && let Some(slot) = argv.get_mut(at)
    {
        *slot = "ls".into();
        return true;
    }
    false
}

fn parse(args: Vec<OsString>, invocation: Invocation) -> Parsed {
    // `acpmux ls | head` must end quietly, not panic on a closed pipe.
    #[cfg(unix)]
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_DFL);
    }
    let _ = ORIGINAL_ARGS.set(args.iter().map(|a| a.to_string_lossy().into_owned()).collect());
    let mut argv: Vec<OsString> = Vec::with_capacity(args.len() + 2);
    argv.push(invocation.display_name.clone().into());
    argv.extend(args);
    // The command word, past any global flags before it
    // (`acpmux --json exec …`), so these rewrites see the same command.
    let at = command_index(&argv);
    // `acpmux daemon` with nothing after it means `daemon run`.
    if at + 1 == argv.len() && argv.get(at).is_some_and(|a| a == "daemon") {
        argv.push("run".into());
    }
    if let Some(word) = argv.get_mut(at).filter(|a| *a == "--skill" || *a == "--guide") {
        *word = "skill".into();
    }
    // `acpmux stop NAME` stops that session (`session stop`), never the daemon (`daemon stop`).
    if let Some(word) = argv.get_mut(at).filter(|a| *a == "stop") {
        *word = "session".into();
        argv.insert(at + 1, "stop".into());
    }
    // `acpmux wait pr N` and `wait run ID` wait on GitHub CI (`ci wait`), not on a session.
    let after_wait: Vec<&str> =
        argv.iter().skip(at + 1).take(2).filter_map(|a| a.to_str()).collect();
    if argv.get(at).is_some_and(|a| a == "wait") && crate::cli::ci_wait::wait_alias(&after_wait) {
        argv.insert(at, "ci".into());
    }
    // `acpmux sessions ls`, `session list`, `agent ls`, `agents ls` list sessions (`ls`), as
    // `cmux agent ls` and `cmux chats ls` do (ask-cbd4994acf); `agent ls` ran `ls agent`.
    list_group_is_ls(&mut argv, at);
    let run_alias = argv.get(at).map(|a| a == "run" || a == "exec").unwrap_or(false);
    let exec_alias = argv.get(at).map(|a| a == "exec").unwrap_or(false);
    // `events`, `log`, `logs`: a guess at `session tail`, run and named so the next call uses it.
    let tail_alias = argv
        .get(at)
        .and_then(|a| a.to_str())
        .filter(|a| aliases::TAIL.contains(a))
        .map(str::to_owned);
    // clap keeps command names as `&'static str`; one per process.
    let name = crate::program_name::set(&invocation.display_name);
    let build_grammar = |front_door| {
        crate::cli::help_examples::attach(Cli::command(), front_door).name(name).bin_name(name)
    };
    // A call that parses never shows help, so it parses with the bare grammar: walking the
    // examples onto every command (`help_examples::attach`) was most of what an `acpmux ls`,
    // `send` or `register` spent before its first syscall, and on a host at load 10x its cores
    // each millisecond of CPU waits its turn (the duress bench's cpu leg: `start` 750 ms of a
    // 1,099 ms `ls` p99). When the caller explicitly asked for help, attach examples once up
    // front instead of building the grammar twice; refusals/recoveries still reparse with them.
    let help_requested = wants_help(&argv, at);
    let mut grammar = if help_requested {
        build_grammar(name == "cmux agent")
    } else {
        Cli::command().name(name).bin_name(name)
    };
    let json_out = argv.iter().take_while(|a| *a != "--").any(|a| a == "--json");
    let matches = match grammar.try_get_matches_from_mut(argv.clone()) {
        Ok(matches) => matches,
        // `--version` reads no example.
        Err(e) if e.kind() == clap::error::ErrorKind::DisplayVersion => e.exit(),
        // A flag another command takes says which, and what this one does instead; a root word
        // a command group takes names that command; under --json any other is the envelope.
        Err(e) => {
            // A cmux word (`acpmux identify`, `acpmux pane current …`) is that cmux command.
            crate::cli::cmux_forward::forward_cmux_word(&e, &argv, at, name);
            // Only help and errors need front-door spellings. Normal calls use the
            // unchanged engine grammar, including its canonical variant names.
            let e = if help_requested {
                e
            } else {
                grammar = build_grammar(name == "cmux agent");
                grammar.try_get_matches_from_mut(argv.clone()).err().unwrap_or(e)
            };
            let refusal = crate::cli::unknown_flag::explain(&e, &grammar, &argv, at, name)
                .or_else(|| crate::cli::unknown_command::explain(&e, &grammar, &argv, at, name));
            if let Some(refusal) = refusal {
                errors::exit_with(&refusal.into(), json_out)
            }
            // The one form a mistyped or wishful one meant (cmux-intent, the shared layer of
            // tools/intent.py): run and said on stderr when clear and safe, else listed or
            // refused with its exact form. A destructive or outward form is never rewritten.
            let words: Vec<String> =
                argv.iter().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
            let Some(fixed) = cmux_intent::recover(&grammar, "acpmux", name, &words, &e) else {
                match json_out.then(|| crate::cli::unknown_command::envelope(&e, name)).flatten() {
                    Some(refusal) => errors::exit_with(&refusal.into(), json_out),
                    None => e.exit(),
                }
            };
            argv = argv
                .first()
                .cloned()
                .into_iter()
                .chain(fixed.into_iter().map(OsString::from))
                .collect();
            match grammar.try_get_matches_from_mut(argv.clone()) {
                Ok(matches) => matches,
                Err(again) => again.exit(),
            }
        }
    };
    let mut cli = Cli::from_arg_matches(&matches).unwrap_or_else(|e| e.exit());
    if let Some(word) = &tail_alias {
        eprintln!("{name}: `{word}` is `{name} session tail` (--last N, -f); running it");
    }
    // `new`'s words are its prompt: a lone `-` among them would go as the text "-".
    if let Some(Command::New(_)) = &cli.command
        && let Some((_, new)) = matches.subcommand()
        && let Some(refusal) =
            crate::cli::unknown_command::stdin_dash(&grammar, new, &argv, at, name)
    {
        errors::exit_with(&refusal.into(), json_out)
    }
    cli.command = cli.command.take().map(flatten).map(|c| match c {
        Command::New(mut a) if run_alias => {
            a.quiet = true;
            a.detach = true;
            if exec_alias {
                a.ephemeral = true;
            }
            Command::New(a)
        }
        other => other,
    });
    Parsed { cli, json_out }
}

async fn async_main(parsed: Parsed) -> Result<()> {
    let Parsed { cli, json_out } = parsed;
    let command = cli.command;
    // A one-shot call never waits unbounded on a daemon that does not answer (`client_deadline.rs`).
    if let Some(kind) = command.as_ref().and_then(one_shot_kind) {
        crate::client_deadline::arm(kind);
    }
    match command {
        Some(Command::Gh { args }) => crate::cli::gh_shim::run(args).await,
        Some(Command::PrWait(args)) => crate::cli::pr_wait::run(args, json_out).await,
        Some(Command::GhRead(args)) => crate::cli::gh_read::run(args, json_out).await,
        Some(Command::GhWrite(args)) => crate::cli::gh_write::run(args, json_out).await,
        Some(Command::GhContent(args)) => crate::cli::gh_content::run(args),
        Some(Command::GhMerged(args)) => crate::cli::gh_merged::run(args).await,
        Some(Command::Ci(ci)) => crate::cli::ci_wait::run(ci, json_out).await,
        Some(Command::RunAsk { file }) => crate::run_ask::run_cli(file).await,
        // Before anything that reads or writes the home: this runs as root.
        #[cfg(target_os = "linux")]
        Some(Command::DaemonEnroll { person_key_fd }) => {
            let status = crate::daemon::provision::enroll_running(person_key_fd).await?;
            if json_out {
                crate::output::print_json(&status);
            } else {
                println!(
                    "enrolled: personKey {} personInstance {}",
                    status.get("personKey").and_then(serde_json::Value::as_bool).unwrap_or(false),
                    status.get("personInstance").and_then(serde_json::Value::as_str).unwrap_or("")
                );
            }
            Ok(())
        }
        #[cfg(not(target_os = "linux"))]
        Some(Command::DaemonEnroll { .. }) => {
            Err(anyhow::anyhow!("daemon enroll runs only on Linux"))
        }
        None => {
            let client = connect(true).await?;
            crate::tui_entry::run(client, None).await
        }
        Some(Command::DaemonRun {
            args:
                DaemonRunArgs {
                    listen,
                    token,
                    insecure_network_listen,
                    memory,
                    log,
                    ready_fd,
                    person_key_fd,
                    allow_dev_origin,
                    dev,
                    take_over,
                    handoff_lock_fd,
                    handoff_unix_fd,
                    handoff_ws_fd,
                    handoff_count,
                },
        }) => {
            // Any of them: this start is a restart's exec in place (`daemon/handoff.rs`).
            let handoff = (handoff_lock_fd.is_some()
                || handoff_unix_fd.is_some()
                || handoff_ws_fd.is_some()
                || handoff_count.is_some())
            .then(|| crate::daemon::HandoffOptions {
                lock_fd: handoff_lock_fd,
                unix_fd: handoff_unix_fd,
                ws_fd: handoff_ws_fd,
                count: handoff_count.unwrap_or(0),
            });
            let logs = tracing_subscriber::fmt()
                .with_env_filter(
                    tracing_subscriber::EnvFilter::try_new(&log).unwrap_or_else(|_| "info".into()),
                )
                .with_target(false);
            // A logging thread only queues its line: a log output that takes no bytes (a full
            // pipe, a stalled disk) never stops the daemon (`log_sink.rs`).
            // Under systemd, each line also goes to a bounded `daemon.log` in the home, so a
            // daemon whose journal lines were dropped still leaves its evidence (`log_keep.rs`).
            let out = crate::log_keep::Tee {
                out: std::io::stdout(),
                kept: crate::log_keep::Kept::for_service(&crate::config::home()),
            };
            match crate::log_sink::Sink::start(out) {
                Ok(sink) => {
                    sink.install();
                    // A line that repeats past its call site's budget is held back and counted
                    // before it is formatted (`log_repeats.rs`).
                    match crate::log_repeats::Policy::from_env() {
                        Some(policy) => {
                            use tracing_subscriber::layer::SubscriberExt as _;
                            let summaries = sink.clone();
                            let repeats = crate::log_repeats::Repeats::new(
                                policy,
                                std::sync::Arc::new(move |line| summaries.write_line(line)),
                            );
                            repeats.install();
                            init_logs(
                                logs.with_writer(sink)
                                    .finish()
                                    .with(crate::log_repeats::RepeatLayer(repeats)),
                            );
                        }
                        None => init_logs(logs.with_writer(sink).finish()),
                    }
                }
                Err(e) => {
                    init_logs(logs.finish());
                    tracing::warn!(
                        "no log writer thread, lines are written where they are logged: {e}"
                    );
                }
            }
            // An acknowledged reply waits on the event journal's sync, which a utility disk tier
            // throttles 15-30x under another app's disk work (STATUS 11554): the daemon stays at
            // the default tier, and only its background threads yield.
            crate::qos::enter_daemon();
            // Which priority knobs took, for the duress bench (`daemon_priority.rs`).
            tracing::info!("{}", crate::daemon_priority::report().line());
            // Agents before the daemon for the OOM killer and earlyoom (`oom_rank.rs`).
            if let Some(p) = crate::oom_rank::protect_daemon() {
                tracing::info!("{}", crate::oom_rank::describe(p));
            }
            // Handoff writers retain the home lock until drained or process exit. This scope
            // outlives daemon::run's deadline and the final log flush below.
            let exit_tasks = cmux_scope::Scope::new("daemon-exit");
            let result = crate::daemon::run(
                DaemonOptions {
                    ws_listen: listen,
                    ws_token: token,
                    insecure_network_listen,
                    memory,
                    ready_fd,
                    person_key_fd,
                    dev_origins: allow_dev_origin,
                    dev,
                    take_over,
                    handoff,
                },
                &exit_tasks,
            )
            .await;
            // The lines logged so far reach the log before the process ends, and the counts of
            // the repeats held back since their last summary.
            crate::log_repeats::say_pending();
            // At least a short wait past the deadline: a stop that ran over lost its own
            // "shutdown took" and "stopped" lines, the ones that say where its time went.
            crate::log_sink::flush(
                crate::daemon::shutdown_time_left()
                    .unwrap_or(LOG_FLUSH_BUDGET)
                    .max(LOG_FLUSH_FLOOR),
            );
            if let Err(error) = result {
                // A systemd start can race the daemon that is handing over
                // this home. Keep its lock refusal a distinct, prevented
                // restart status; detached clients still use the readiness
                // line and retry through `connect`.
                // A supervised owner (`--take-over`) exits 1 instead: the unit restarts it
                // (`Restart=always`) until the home is its own, never leaving the unit failed.
                if !take_over && error.to_string().starts_with("another acpmux daemon holds ") {
                    let error: anyhow::Error = crate::errors::AppError::new(
                        crate::errors::Code::Runtime,
                        "daemon_lock_held",
                        error.to_string(),
                    )
                    .with_exit(75)
                    .into();
                    crate::errors::exit_with(&error, false);
                }
                return Err(error);
            }
            // The daemon has stopped its agents and synced its store. Exit
            // now rather than wait for the runtime to drain blocking tasks
            // (a launcher `--version` check can take 20 s); 74 when its store
            // asked for a restart (`daemon::EXIT_REPAIR`).
            crate::heap_profile::finish();
            // A restart request armed an exec in place: the installed build runs as this pid with
            // the kept listeners and lock. Back here only when the exec failed: that status.
            #[cfg(unix)]
            let status =
                crate::daemon::handoff::exec_if_armed().unwrap_or_else(crate::daemon::exit_status);
            #[cfg(not(unix))]
            let status = crate::daemon::exit_status();
            std::process::exit(status)
        }
        // No lock and no home: what a restart's exec in place asks the installed build.
        #[cfg(unix)]
        Some(Command::DaemonHandoffCheck) => {
            println!("{}", crate::daemon::handoff::check_line());
            Ok(())
        }
        #[cfg(not(unix))]
        Some(Command::DaemonHandoffCheck) => {
            Err(anyhow::anyhow!("daemon handoff-check runs only on Unix"))
        }
        Some(Command::CliAgent {
            last_block,
            prompt_arg,
            after_echo,
            instructions,
            tty,
            prints_only,
            command,
        }) => {
            crate::cli::cli_agent::run(crate::cli::cli_agent::Options {
                command,
                last_block,
                prompt_arg,
                after_echo,
                instructions,
                tty,
                prints_only,
            })
            .await
        }
        Some(Command::UniichatAgent { action, url, home, whole_prompt }) => {
            let options = crate::cli::uniichat_agent::Options { url, home, whole_prompt };
            if action.as_deref() == Some("login") {
                crate::cli::uniichat_login::run(options).await
            } else {
                crate::cli::uniichat_agent::run(options).await
            }
        }
        Some(Command::Stdio { model, preset, effort, policy }) => {
            let (harness, model) = match model {
                Some(target) => {
                    let (harness, model) = crate::cli::orchestrate::split_target(&target);
                    (Some(harness), model)
                }
                None => (None, None),
            };
            crate::cli::stdio::run(crate::cli::stdio::Defaults {
                harness,
                model,
                effort,
                policy,
                preset,
            })
            .await
        }
        Some(Command::Race(cmd)) => {
            let json_out = cli.json;
            match crate::cli::race::run(cmd, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        // This Mac's read grants, read and narrowed in place; no daemon.
        Some(Command::Mac(cmd)) => {
            let json_out = cli.json;
            match crate::cli::mac_read_grants::run(cmd, json_out) {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::ForkRun(cmd)) => {
            let json_out = cli.json;
            match crate::cli::fork_run::run(cmd, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Task(cmd)) => {
            let json_out = cli.json;
            match crate::cli::task::run(cmd, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Resolve { query }) => {
            let json_out = cli.json;
            match crate::resolve::run(query, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Channel(command)) => {
            let json_out = cli.json;
            match crate::cli::channel::run(command, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Who(args)) => {
            let json_out = cli.json;
            match crate::cli::who::run(args, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::WhoElse(args)) => {
            let json_out = cli.json;
            match crate::cli::who_else::run(args, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Ledger(args)) => {
            let json_out = cli.json;
            match crate::cli::ledger::run(args, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Scorecard(args)) => {
            let json_out = cli.json;
            match crate::cli::scorecard::run(args, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Bead(cmd)) => {
            let json_out = cli.json;
            match crate::cli::beads::run(cmd, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Bridge(cmd)) => {
            let json_out = cli.json;
            match crate::cli::bridge::run(cmd, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Hooks(cmd)) => match crate::cli::hooks::run(cmd, cli.json).await {
            0 => Ok(()),
            code => errors::exit_code(code),
        },
        Some(Command::Forum(cmd)) => {
            let json_out = cli.json;
            match crate::cli::forum::run(cmd, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Memory(cmd)) => {
            let json_out = cli.json;
            match crate::cli::memory::run(cmd, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Trigger(cmd)) => {
            let json_out = cli.json;
            match crate::cli::trigger::run(cmd, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Desktop(cmd)) => match crate::cli::desktop::run(cmd, cli.json) {
            Ok(()) => Ok(()),
            Err(e) => errors::exit_with(&e, cli.json),
        },
        Some(Command::Watch(cmd)) => {
            let json_out = cli.json;
            match crate::cli::watch::run(cmd, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Harness(cmd)) => {
            let json_out = cli.json;
            match crate::cli::harness::run(cmd, json_out).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
        Some(Command::Hand(cmd)) => match crate::hand::run(cmd, cli.json).await {
            Ok(()) => Ok(()),
            Err(e) => {
                // Hand commands historically use exit 1 for every failure; keep that
                // contract while still emitting the shared --json envelope.
                let app = errors::classify(&e).with_exit(1);
                errors::exit_with(&anyhow::Error::new(app), cli.json)
            }
        },
        Some(Command::ComputerUseMcp) => crate::computer_use::mcp::run(false).await,
        Some(Command::SecretMcp) => crate::secret_mcp::run().await,
        Some(Command::OfferMcp) => crate::offer_mcp::run().await,
        Some(Command::SubsessionMcp) => crate::subsession_mcp::run().await,
        Some(Command::ForumMcp) => crate::forum_mcp::run().await,
        Some(Command::RepoMcp) => crate::cloud_repo_mcp::run().await,
        Some(Command::HostedMcp) => crate::hosted_mcp::run().await,
        Some(Command::GithubMcp) => crate::github_mcp::run().await,
        Some(Command::AcpmuxMcp) => crate::acpmux_mcp::run().await,
        Some(Command::InboxRelay) => crate::claude_inbox_relay::serve().await,
        Some(Command::ToolsMcp) => crate::cli::tools_mcp::run().await,
        Some(Command::Skill) => {
            use std::io::Write;
            let _ = std::io::stdout().write_all(crate::cli::orchestrate::guide().as_bytes());
            Ok(())
        }
        // A heavy shell call the Bash hook sent to a run VM (`placement/run_vm.rs`): no daemon.
        // A CI log through the shared cache (`ci_log_cache.rs`): no daemon.
        Some(
            cmd @ (Command::RunVm { .. } | Command::CiLogCache { .. } | Command::SpecServe { .. }),
        ) => {
            let code = match cmd {
                Command::RunVm { shim, command } => {
                    let ran = match shim {
                        // A collate shim (`collate.rs`): shared reads and the scan budget.
                        Some(program) if program.starts_with(crate::collate::SHIM_PREFIX) => {
                            let program = program
                                .strip_prefix(crate::collate::SHIM_PREFIX)
                                .unwrap_or_default();
                            Ok(crate::collate::shim_main(program, &command))
                        }
                        Some(program) => {
                            crate::placement::exec_router::shim_main(&program, &command).await
                        }
                        None if command.is_empty() => {
                            Err(anyhow::anyhow!("run-vm: no command after --"))
                        }
                        None => crate::placement::run_vm::main(&command.join(" ")).await,
                    };
                    match ran {
                        Ok(code) => code,
                        Err(e) => errors::exit_with(&e, cli.json),
                    }
                }
                Command::CiLogCache { command } => crate::ci_log_cache::main(&command),
                Command::SpecServe { command } => crate::spec_exec::main(&command),
                _ => 1,
            };
            exit_as_command(code)
        }
        // No daemon: two reads of the person's plan and machines.
        Some(Command::VmUsage) => match crate::placement::tier_gate::usage_main().await {
            Ok(()) => Ok(()),
            Err(e) => errors::exit_with(&e, cli.json),
        },
        Some(Command::Exec(crate::cli::command::ExecCmd::Trace { last })) => {
            match crate::placement::exec_router::trace_main(last, cli.json) {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, cli.json),
            }
        }
        Some(Command::Exec(crate::cli::command::ExecCmd::Conformance { cases, dir, keep })) => {
            match crate::placement::exec_conformance::main(&cases, dir, keep, cli.json).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, cli.json),
            }
        }
        // No daemon: what this binary serves (`capabilities.rs`).
        Some(Command::RunElsewhereCarrier(args)) => {
            // The bg task's shell reads the far run's own exit code.
            match crate::cli::run_elsewhere_carrier::run(args).await {
                Ok(0) => Ok(()),
                Ok(code) => {
                    let e = errors::AppError::new(
                        errors::Code::Runtime,
                        "run_elsewhere_exit",
                        format!("the run exited {code}"),
                    )
                    .with_exit(code);
                    errors::exit_with(&e.into(), cli.json)
                }
                Err(e) => errors::exit_with(&e, cli.json),
            }
        }
        Some(Command::ForkMerge(args)) => match crate::cli::fork_merge::run(&args) {
            Ok(()) => Ok(()),
            Err(e) => errors::exit_with(&e, cli.json),
        },
        Some(Command::SubForkJob) => match crate::placement::sub_fork_run::job_main().await {
            Ok(()) => Ok(()),
            Err(e) => errors::exit_with(&e, cli.json),
        },
        Some(Command::TriggerChat { protocol, principal_fd }) => {
            match crate::cli::trigger_chat::run(&protocol, principal_fd).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, cli.json),
            }
        }
        Some(Command::MachineAuth) => {
            // The report is already on stdout; a failed check leaves through the shared
            // error exit (status 1) like every other command.
            if crate::cli::machine_auth::run(cli.json) == 0 {
                Ok(())
            } else {
                let app = errors::AppError::new(
                    errors::Code::Runtime,
                    "machine_auth_not_ok",
                    "this machine's agents do not reach models through the Cloud service",
                )
                .with_exit(1);
                errors::exit_with(&anyhow::Error::new(app), cli.json)
            }
        }
        Some(Command::MachineLogout { provider }) => {
            let agents = match crate::cli::machine_logout::agents(provider.as_deref()) {
                Ok(agents) => agents,
                Err(message) => {
                    let app = errors::AppError::new(errors::Code::Usage, "usage.invalid", message)
                        .with_exit(2);
                    errors::exit_with(&anyhow::Error::new(app), cli.json)
                }
            };
            let report = crate::cli::machine_logout::report(&agents).await;
            if cli.json {
                println!("{report}");
            } else {
                for line in crate::cli::machine_logout::lines(&report) {
                    println!("{line}");
                }
            }
            if report["ok"] == true {
                Ok(())
            } else {
                let app = errors::AppError::new(
                    errors::Code::Runtime,
                    "machine_logout_not_ok",
                    "a provider login is still on this machine",
                )
                .with_exit(1);
                errors::exit_with(&anyhow::Error::new(app), cli.json)
            }
        }
        Some(Command::Capabilities) => {
            use std::io::Write;
            let _ = std::io::stdout().write_all(crate::capabilities::render(cli.json).as_bytes());
            Ok(())
        }
        Some(cmd) => {
            let json_out = cli.json;
            match run_client(cmd, json_out, cli.suppress_reads).await {
                Ok(()) => Ok(()),
                Err(e) => errors::exit_with(&e, json_out),
            }
        }
    }
}

/// A command the session engine accepts, including compatibility spellings.
/// The cmux CLI uses the same grammar when sharing its `agent` scope.
pub fn is_command(word: &str) -> bool {
    // Routing needs only the first word. Build the parser once the command has an owner.
    matches!(word, "stop" | "--skill" | "--guide")
        || Command::has_subcommand(word)
        || aliases::GROUPS.iter().any(|group| group.contains(&word))
}

/// Index of the first argument after the program name that is not a global
/// flag (`--json`, `--suppress-reads`); `argv.len()` when there is none.
fn command_index(argv: &[OsString]) -> usize {
    argv.iter()
        .skip(1)
        .position(|a| a != "--json" && a != "--suppress-reads")
        .map(|i| i + 1)
        .unwrap_or(argv.len())
}

/// The daemon's subscriber, plus a Chrome trace (Perfetto) file when `CMUX_TRACE_FILE` is set
/// (`perf_trace.rs`).
fn init_logs<S>(logs: S)
where
    S: tracing::Subscriber + for<'a> tracing_subscriber::registry::LookupSpan<'a> + Send + Sync,
{
    use tracing_subscriber::layer::SubscriberExt as _;
    use tracing_subscriber::util::SubscriberInitExt as _;
    logs.with(crate::perf_trace::from_env()).init();
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "entry_tests.rs"]
mod tests;
