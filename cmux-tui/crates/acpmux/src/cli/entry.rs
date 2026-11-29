//! The program behind the `acpmux` binary, callable from another binary.
//! The cmux multicall binary runs it as `cmux agent …` or `cmux acp …`; `display_name` names
//! the command in help and errors, and `daemon_prefix` is what the detached
//! daemon is started with (`<current exe> <prefix…> daemon run`).

<<<<<<< ours
use crate::cli::command::{Cli, Command, aliases, flatten};
=======
use crate::cli::command::{Cli, Command, RouterCmd, aliases, flatten};
>>>>>>> theirs
use crate::cli::errors;
use crate::cli::run::run_client;
use crate::daemon::{DaemonOptions, connect};
use anyhow::Result;
use clap::{CommandFactory, FromArgMatches, Subcommand};
use std::ffi::OsString;

static ORIGINAL_ARGS: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();
static PROGRAM: std::sync::OnceLock<String> = std::sync::OnceLock::new();

/// The command the caller used, for follow-up commands printed by the CLI.
pub(crate) fn program() -> &'static str {
    PROGRAM.get().map_or("acpmux", String::as_str)
}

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
    crate::daemon::set_daemon_prefix(invocation.daemon_prefix.clone());
    // An agent host serves one harness for its controller; it has no CLI.
    // Its tier (`qos.rs`) is set before any thread starts.
    if args.first().is_some_and(|a| a == crate::agent_host::HOST_ARG) {
        crate::oom_rank::raise_agent();
        crate::qos::enter(crate::qos::Role::AgentHost);
        return crate::agent_host::host::main();
    }
    // A background task's runner (`bg_run.rs`): one task, no CLI.
    if args.first().is_some_and(|a| a == crate::bg_run::RUN_ARG) {
        crate::oom_rank::raise_agent();
        crate::qos::enter(crate::qos::Role::BackgroundTaskRunner);
        return crate::bg_run::main();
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
    // A shared MCP server's relay for a harness (`mcp_pool.rs`): no runtime, stdout is MCP's.
    #[cfg(unix)]
    if args.first().is_some_and(|a| a == crate::mcp_pool::SHIM_ARG) {
        return crate::mcp_pool::shim_main(args.get(1..).unwrap_or_default());
    }
    // Claude Code's PreToolUse hook for background shells (`bg_hook.rs`).
    if args.first().is_some_and(|a| a == crate::bg_hook::HOOK_ARG) {
        return crate::bg_hook::main(args.get(1).map(std::path::PathBuf::from));
    }
<<<<<<< ours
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
=======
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
>>>>>>> theirs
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
    let daemon = crate::daemon_priority::is_daemon_run(&args);
    let word_rule = runtime_workers(&args);
    let parsed = parse(args, invocation);
    runtime_with(daemon, workers_for(word_rule, parsed.cli.command.as_ref()))?
        .block_on(async_main(parsed))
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

/// Each runtime worker's stack: the main thread's default on Linux and macOS, not tokio's 2 MiB.
/// The daemon's request futures (`server/requests.rs` `dispatch_request` above all) are large in a
/// debug build, and a worker that polled one deep in adoption overflowed its stack and aborted the
/// daemon (`tests/durable_agents.rs`, about one run in three on Linux CI). The test processes give
/// their threads the same stack (`tests/support/daemon_env.rs`), so a hub they run in process polls
/// these futures on the stack the daemon gives them.
pub const WORKER_STACK_BYTES: usize = 8 << 20;

#[cfg(test)]
fn runtime(args: &[OsString]) -> std::io::Result<tokio::runtime::Runtime> {
    runtime_with(crate::daemon_priority::is_daemon_run(args), runtime_workers(args))
}

fn runtime_with(daemon: bool, workers: Option<usize>) -> std::io::Result<tokio::runtime::Runtime> {
    let mut builder = tokio::runtime::Builder::new_multi_thread();
    builder.thread_stack_size(WORKER_STACK_BYTES);
<<<<<<< ours
    // The daemon outranks the work it supervises (`daemon_priority.rs`): its nice before any
    // runtime thread starts (they inherit it), and each runtime thread's QoS on macOS.
    if daemon {
        crate::daemon_priority::raise();
        builder.on_thread_start(crate::daemon_priority::thread_start);
        // Only a worker parks: a stall capture tells the workers from the blocking pool's threads,
        // which carry the same name (`daemon/runtime_stall.rs`).
        builder.on_thread_park(crate::daemon::runtime_stall::mark_worker);
    }
    if let Some(workers) = workers {
=======
    // The daemon outranks the work it supervises (`daemon_priority.rs`): its nice before any
    // runtime thread starts (they inherit it), and each runtime thread's QoS on macOS.
    if daemon {
        crate::daemon_priority::raise();
        builder.on_thread_start(crate::daemon_priority::thread_start);
    }
    if let Some(workers) = workers {
>>>>>>> theirs
        builder.worker_threads(workers);
    }
    builder.enable_all().build()
}

/// Worker threads of a one-shot client call (`one_shot`): the call's future runs on the
/// main thread (`block_on`), and the client's reader task needs one worker. Still a multi-thread
/// runtime, so `block_in_place` works.
const ONE_SHOT_WORKERS: usize = 1;

/// Whether `command` is a one-shot call to the daemon: one connect, one hello, a few requests,
/// then exit. Each tokio worker is a thread the kernel must schedule twice more, once to park and
/// once to exit (exit_group waits for every thread), and on a loaded host each waits behind the
/// busy ones: a worker per core cost `acpmux ls` most of its 812 ms p99 at 10 busy loops per core
/// (cmux#51033's duress bench), while the call itself needs one.
fn one_shot(command: &Command) -> bool {
    matches!(
        command,
        Command::Ls(_)
            | Command::Send { .. }
            | Command::Register { .. }
            | Command::Status { .. }
            | Command::Info { .. }
            | Command::Last { .. }
            | Command::Pending
    )
}

/// The worker count a parsed command runs with: the word rule (`runtime_workers`) first, then one
/// worker for a one-shot call, else None (tokio's default, one per core).
fn workers_for(word_rule: Option<usize>, command: Option<&Command>) -> Option<usize> {
    word_rule.or_else(|| command.filter(|c| one_shot(c)).map(|_| ONE_SHOT_WORKERS))
}

/// A command line read before any runtime exists: `--version`, `--help` and a refused command
/// end here with no thread started, and the runtime is sized for the command it will run.
struct Parsed {
    cli: Cli,
    json_out: bool,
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
    let run_alias = argv.get(at).map(|a| a == "run" || a == "exec").unwrap_or(false);
    let exec_alias = argv.get(at).map(|a| a == "exec").unwrap_or(false);
    // `events`, `log`, `logs`: a guess at `session tail`, run and named so the next call uses it.
    let tail_alias = argv
        .get(at)
        .and_then(|a| a.to_str())
        .filter(|a| aliases::TAIL.contains(a))
        .map(str::to_owned);
    // clap keeps command names as `&'static str`; one per process.
<<<<<<< ours
    let name = PROGRAM.get_or_init(|| invocation.display_name.clone()).as_str();
    let build_grammar = |front_door| {
        crate::cli::help_examples::attach(Cli::command(), front_door).name(name).bin_name(name)
    };
    // A call that parses never shows help, so it parses with the bare grammar: walking the
    // examples onto every command (`help_examples::attach`) was most of what an `acpmux ls`,
    // `send` or `register` spent before its first syscall, and on a host at load 10x its cores
    // each millisecond of CPU waits its turn (the duress bench's cpu leg: `start` 750 ms of a
    // 1,099 ms `ls` p99). Help, a refusal or a recovery reparses with the examples attached.
    let mut grammar = Cli::command().name(name).bin_name(name);
=======
    let name = PROGRAM.get_or_init(|| invocation.display_name.clone()).as_str();
    let build_grammar = |front_door| {
        crate::cli::help_examples::attach(Cli::command(), front_door).name(name).bin_name(name)
    };
    let mut grammar = build_grammar(false);
>>>>>>> theirs
    let json_out = argv.iter().take_while(|a| *a != "--").any(|a| a == "--json");
    let matches = match grammar.try_get_matches_from_mut(argv.clone()) {
        Ok(matches) => matches,
        // `--version` reads no example.
        Err(e) if e.kind() == clap::error::ErrorKind::DisplayVersion => e.exit(),
        // A flag another command takes says which, and what this one does instead; a root word
        // a command group takes names that command; under --json any other is the envelope.
        Err(e) => {
<<<<<<< ours
            // Only help and errors need front-door spellings. Normal calls use the
            // unchanged engine grammar, including its canonical variant names.
            grammar = build_grammar(name == "cmux agent");
            let e = grammar.try_get_matches_from_mut(argv.clone()).err().unwrap_or(e);
=======
            // Only help and errors need front-door spellings. Normal calls use the
            // unchanged engine grammar, including its canonical variant names.
            let e = if name == "cmux agent" {
                grammar = build_grammar(true);
                grammar.try_get_matches_from_mut(argv.clone()).err().unwrap_or(e)
            } else {
                e
            };
>>>>>>> theirs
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
    match command {
        Some(Command::Gh { args }) => crate::cli::gh_shim::run(args).await,
        Some(Command::PrWait(args)) => crate::cli::pr_wait::run(args, json_out).await,
        Some(Command::GhRead(args)) => crate::cli::gh_read::run(args, json_out).await,
        Some(Command::Ci(ci)) => crate::cli::ci_wait::run(ci, json_out).await,
        Some(Command::RunAsk { file }) => crate::run_ask::run_cli(file).await,
        // Before anything that reads or writes the home: this runs as root.
        #[cfg(target_os = "linux")]
        Some(Command::DaemonEnroll { person_key_fd }) => {
            let status = crate::daemon::provision::enroll_running(person_key_fd).await?;
            if json_out {
                crate::cli::output::print_json(&status);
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
                    init_logs(logs.with_writer(sink).finish());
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
            // The lines logged so far reach the log before the process ends.
            crate::log_sink::flush(crate::daemon::shutdown_time_left().unwrap_or(LOG_FLUSH_BUDGET));
            if let Err(error) = result {
                // A systemd start can race the daemon that is handing over
                // this home. Keep its lock refusal a distinct, prevented
                // restart status; detached clients still use the readiness
                // line and retry through `connect`.
                // A supervised owner (`--take-over`) exits 1 instead: the unit restarts it
                // (`Restart=always`) until the home is its own, never leaving the unit failed.
                if !take_over && error.to_string().starts_with("another acpmux daemon holds ") {
                    let error: anyhow::Error = crate::cli::errors::AppError::new(
                        crate::cli::errors::Code::Runtime,
                        "daemon_lock_held",
                        error.to_string(),
                    )
                    .with_exit(75)
                    .into();
                    crate::cli::errors::exit_with(&error, false);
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
            match crate::cli::resolve::run(query, json_out).await {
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
            // crash-allow: the agent's shell reads the command's own exit code, as if it ran here
            std::process::exit(code)
        }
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
<<<<<<< ours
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
        Some(Command::SubForkJob) => match crate::placement::sub_fork_run::job_main().await {
            Ok(()) => Ok(()),
            Err(e) => errors::exit_with(&e, cli.json),
        },
=======
        Some(Command::SubForkJob) => match crate::placement::sub_fork_run::job_main().await {
            Ok(()) => Ok(()),
            Err(e) => errors::exit_with(&e, cli.json),
        },
>>>>>>> theirs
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

#[cfg(test)]
mod tests {
    use super::*;

    fn os(args: &[&str]) -> Vec<OsString> {
        args.iter().map(OsString::from).collect()
    }

    #[test]
    fn the_agent_router_recognizes_every_engine_command_and_alias() {
        // Build the full grammar on the CLI stack. Run the router on the normal test thread.
        let words = std::thread::Builder::new()
            .stack_size(WORKER_STACK_BYTES)
            .spawn(|| {
                Cli::command()
                    .get_subcommands()
                    .flat_map(|cmd| {
                        std::iter::once(cmd.get_name())
                            .chain(cmd.get_all_aliases())
                            .map(str::to_owned)
                    })
                    .collect::<Vec<_>>()
            })
            .unwrap()
            .join()
            .unwrap();
        for word in &words {
            assert!(is_command(word), "{word}");
        }
        for &alias in aliases::GROUPS.iter().flat_map(|group| group.iter()) {
            assert!(words.iter().any(|word| word == alias), "unregistered alias {alias}");
        }
        for word in ["stop", "--skill", "--guide"] {
            assert!(is_command(word), "{word}");
        }
        for word in ["", "unknown-command", "open-terminal-as-chat"] {
            assert!(!is_command(word), "{word}");
        }
    }

    #[test]
    fn an_agent_s_guess_at_a_session_s_events_runs_session_tail() {
        use clap::Parser as _;
        // The words an agent tried for interim-coord's events (Leo's screenshot, 2026-11-21):
        // `events NAME --tail 25` and `log NAME`, both "unrecognized subcommand" before.
        let parse = |args: &[&str]| {
            let argv: Vec<OsString> =
                std::iter::once("acpmux").chain(args.iter().copied()).map(Into::into).collect();
            std::thread::Builder::new()
                .stack_size(WORKER_STACK_BYTES)
                .spawn(move || {
                    let cli = Cli::try_parse_from(argv).unwrap_or_else(|e| panic!("{e}"));
                    match cli.command.map(flatten) {
                        Some(Command::Tail { session, last, follow, .. }) => {
                            (session, last, follow)
                        }
                        _ => panic!("not tail"),
                    }
                })
                .unwrap()
                .join()
                .unwrap()
        };
        assert_eq!(
            parse(&["events", "interim-coord", "--tail", "25"]),
            ("interim-coord".into(), 25, false)
        );
        assert_eq!(parse(&["log", "coord"]), ("coord".into(), 50, false));
        assert_eq!(parse(&["logs", "coord", "-n", "5", "-f"]), ("coord".into(), 5, true));
        assert_eq!(parse(&["session", "tail", "coord", "--tail", "7"]), ("coord".into(), 7, false));
        for word in ["events", "log", "logs"] {
            assert!(is_command(word), "{word}");
        }
    }

    #[test]
    fn a_stdio_mcp_server_runs_on_a_small_runtime() {
        for name in [
            "acpmux-mcp",
            "subsession-mcp",
            "forum-mcp",
            "offer-mcp",
            "secret-mcp",
            "computer-use-mcp",
            "repo-mcp",
            "hosted-mcp",
            "github-mcp",
        ] {
            assert_eq!(runtime_workers(&os(&[name])), Some(MCP_WORKERS), "{name}");
            assert_eq!(runtime_workers(&os(&["--json", name])), Some(MCP_WORKERS), "{name}");
        }
        let bridge = os(&["bridge", "mcp", "--as", "codex-desktop"]);
        assert_eq!(runtime_workers(&bridge), Some(MCP_WORKERS));
        // acpmux's own servers in one process per chat: one worker.
        assert_eq!(runtime_workers(&os(&["tools-mcp"])), Some(TOOLS_MCP_WORKERS));
        assert_eq!(runtime(&os(&["tools-mcp"])).unwrap().metrics().num_workers(), 1);
    }

    #[test]
    fn every_other_command_keeps_the_default_runtime() {
        for args in [
            &["ls"][..],
            &["daemon", "run"],
            &["send", "forum-mcp"],
            &[],
            &["--json"],
            &["bridge", "inbox"],
        ] {
            assert_eq!(runtime_workers(&os(args)), None, "{args:?}");
        }
    }

    /// The worker count each command line runs with, read as `main` reads it: the word rule, then
    /// the parsed command (on the CLI's stack, as the grammar needs).
    fn workers_of(args: &[&str]) -> Option<usize> {
        let args = os(args);
        std::thread::Builder::new()
            .stack_size(WORKER_STACK_BYTES)
            .spawn(move || {
                use clap::Parser as _;
                let mut argv = vec![OsString::from("acpmux")];
                argv.extend(args.iter().cloned());
                let cli = Cli::try_parse_from(argv).unwrap();
                workers_for(runtime_workers(&args), cli.command.map(flatten).as_ref())
            })
            .unwrap()
            .join()
            .unwrap()
    }

    #[test]
    fn a_one_shot_call_runs_on_one_worker_not_one_per_core() {
        for args in [
            &["ls"][..],
            &["--json", "ls"],
            &["send", "--no-wait", "worker", "hello"],
            &["send", "worker", "hello"],
            &["register", "duress-reg-1"],
            &["status"],
            &["info", "worker"],
            &["last", "worker"],
            &["pending"],
        ] {
            assert_eq!(workers_of(args), Some(ONE_SHOT_WORKERS), "{args:?}");
        }
        assert_eq!(runtime_with(false, Some(ONE_SHOT_WORKERS)).unwrap().metrics().num_workers(), 1);
        // The daemon, the terminal UI and every other command keep tokio's default.
        for args in [&["daemon", "run"][..], &[], &["--json"], &["attach", "worker"]] {
            assert_eq!(workers_of(args), None, "{args:?}");
        }
        // The word rule still wins: a stdio MCP server keeps its two.
        assert_eq!(workers_of(&["forum-mcp"]), Some(MCP_WORKERS));
    }

    #[test]
    fn the_small_runtime_has_its_workers_and_not_one_per_core() {
        let small = runtime(&os(&["forum-mcp"])).unwrap();
        assert_eq!(small.metrics().num_workers(), MCP_WORKERS);
        // Every other command keeps tokio's default: one worker per core.
        let default = runtime(&os(&["ls"])).unwrap();
        if std::thread::available_parallelism().unwrap().get() > MCP_WORKERS {
            assert!(default.metrics().num_workers() > MCP_WORKERS);
        }
    }
}
