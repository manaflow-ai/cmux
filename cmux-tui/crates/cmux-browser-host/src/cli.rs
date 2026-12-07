//! The browser host's command line: `cmux-browser-host serve|eval|list|close|guide|version`.
//!
//! The standalone `cmux-browser-host` binary (src/bin) and the multicall `cmux`
//! binary started under that name (argv[0], `cmux_tui::main`) both run [`run`].

use crate::engines::HostEngines;
use crate::host::{Host, agent_bundle, bundle};
use crate::idle_exit::{IdleExit, SystemClock};
use crate::server::{bind, default_socket_path, serve};
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

#[derive(Clone)]
struct Options {
    socket: PathBuf,
    session: String,
    engine: String,
    max_output: Option<u64>,
    timeout_ms: Option<u64>,
    code: Option<String>,
    /// An inherited fd that carries the per-launch provider secret
    /// (the daemon writes it and closes its end). Never argv or env.
    provider_secret_fd: Option<i32>,
    /// Started by the daemon (`--supervised`): print `ready` on stdout
    /// once both sockets listen, and exit when stdin reaches its end
    /// (the daemon closed it or died), so no host outlives its daemon.
    supervised: bool,
    /// Listening sockets the daemon bound and keeps (socket activation:
    /// it starts the host again on the next agent connect).
    agent_listen_fd: Option<i32>,
    /// The daemon's history link (one end of a socketpair; five page
    /// history operations only; made close-on-exec when taken).
    history_fd: Option<i32>,
    provider_listen_fd: Option<i32>,
    /// With `--supervised`: exit after this long with no session and no
    /// provider (the idle stop).
    idle_exit_ms: Option<u64>,
}

fn parse(args: &[String]) -> Result<Options, String> {
    let mut options = Options {
        socket: default_socket_path(),
        session: "default".into(),
        engine: std::env::var("CMUX_BROWSER_HOST_ENGINE").unwrap_or_else(|_| "auto".into()),
        max_output: None,
        timeout_ms: None,
        code: None,
        provider_secret_fd: None,
        supervised: false,
        agent_listen_fd: None,
        history_fd: None,
        provider_listen_fd: None,
        idle_exit_ms: None,
    };
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        let mut value =
            |name: &str| iter.next().cloned().ok_or_else(|| format!("{name} needs a value"));
        match arg.as_str() {
            "--socket" => options.socket = PathBuf::from(value("--socket")?),
            "--session" => options.session = value("--session")?,
            "--engine" => options.engine = value("--engine")?,
            "--max-output" => {
                options.max_output = Some(
                    value("--max-output")?
                        .parse()
                        .map_err(|_| "--max-output: expected a number")?,
                );
            }
            "--timeout-ms" => {
                options.timeout_ms = Some(
                    value("--timeout-ms")?
                        .parse()
                        .map_err(|_| "--timeout-ms: expected a number")?,
                );
            }
            "--provider-secret-fd" => {
                options.provider_secret_fd = Some(
                    value("--provider-secret-fd")?
                        .parse()
                        .map_err(|_| "--provider-secret-fd: expected a file descriptor")?,
                );
            }
            "--supervised" => options.supervised = true,
            "--history-fd" => {
                options.history_fd = Some(
                    value("--history-fd")?
                        .parse()
                        .map_err(|_| "--history-fd: expected a file descriptor")?,
                );
            }
            "--agent-listen-fd" => {
                options.agent_listen_fd = Some(
                    value("--agent-listen-fd")?
                        .parse()
                        .map_err(|_| "--agent-listen-fd: expected a file descriptor")?,
                );
            }
            "--provider-listen-fd" => {
                options.provider_listen_fd = Some(
                    value("--provider-listen-fd")?
                        .parse()
                        .map_err(|_| "--provider-listen-fd: expected a file descriptor")?,
                );
            }
            "--idle-exit-ms" => {
                options.idle_exit_ms = Some(
                    value("--idle-exit-ms")?
                        .parse()
                        .map_err(|_| "--idle-exit-ms: expected a number")?,
                );
            }
            "-" => {
                let mut code = String::new();
                std::io::stdin().read_to_string(&mut code).map_err(|e| format!("stdin: {e}"))?;
                options.code = Some(code);
            }
            other if other.starts_with("--") => return Err(format!("unknown option {other}")),
            other => options.code = Some(other.to_owned()),
        }
    }
    Ok(options)
}

static BUILD: std::sync::OnceLock<&'static str> = std::sync::OnceLock::new();

/// The commit `version` prints. The binary that runs [`run`] installs it first: the standalone
/// release from `CMUX_BUILD_SHA`, the cmux build that carries the host as an argv[0] entry from its
/// own stamp. This library never reads a per-commit value itself, so a new stamp recompiles the
/// binaries only, not this crate and cmux-tui above it. A second call keeps the first value.
pub fn install_build(commit: Option<&'static str>) {
    if let Some(commit) = commit {
        let _ = BUILD.set(commit);
    }
}

pub fn run(args: Vec<String>) -> i32 {
    let Some((command, rest)) = args.split_first() else {
        eprintln!("usage: cmux-browser-host serve|eval|list|close|guide");
        return 2;
    };
    let options = match parse(rest) {
        Ok(options) => options,
        Err(error) => {
            eprintln!("cmux-browser-host: {error}");
            return 2;
        }
    };
    match command.as_str() {
        // `cmux-browser-host <version> (<build sha>)`, one line (release smoke check).
        "version" | "--version" => {
            println!(
                "cmux-browser-host {} ({})",
                env!("CARGO_PKG_VERSION"),
                // Installed by the binary (install_build).
                BUILD.get().copied().unwrap_or("unknown")
            );
            0
        }
        "serve" => serve_command(&options),
        "guide" => {
            print!("{}", bundle::GUIDE);
            0
        }
        "eval" => eval_command(&options, rest.iter().any(|a| a == "--session")),
        "mcp" => {
            eprintln!(
                "cmux-browser-host: no MCP server here; use `cmux mcp serve` (turn it on with \"mcp\": {{\"enabled\": true}} in cmux.json)"
            );
            2
        }
        "list" => simple(&options, "browser.repl.list", json!({})),
        "close" => simple(&options, "browser.repl.close", json!({"session": options.session})),
        other => {
            eprintln!("cmux-browser-host: unknown command {other}");
            2
        }
    }
}

/// Reads the per-launch secret from an inherited pipe (at most 4 KiB, to
/// its end) and closes it.
fn read_secret_fd(fd: i32) -> Result<String, String> {
    use std::os::fd::FromRawFd;
    if fd < 3 {
        return Err(format!("--provider-secret-fd {fd}: not an inherited descriptor"));
    }
    // SAFETY: fstat(2) on an fd number with a zeroed out buffer.
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(fd, &mut stat) } != 0 || (stat.st_mode & libc::S_IFMT) != libc::S_IFIFO
    {
        return Err(format!("--provider-secret-fd {fd}: not a pipe"));
    }
    // SAFETY: the daemon passes this pipe open for this process; it is read once and closed here.
    let file = unsafe { std::fs::File::from_raw_fd(fd) };
    let mut secret = String::new();
    file.take(4096).read_to_string(&mut secret).map_err(|e| format!("reading: {e}"))?;
    let secret = secret.trim().to_owned();
    if secret.len() < 32 {
        return Err("the provider secret is too short".into());
    }
    Ok(secret)
}

/// Serves the app's provider socket on its own thread.
fn start_provider_listener(
    listener: std::os::unix::net::UnixListener,
    secret: String,
    engines: &HostEngines,
    on_change: Arc<dyn Fn() + Send + Sync>,
) -> Result<(), String> {
    let slot = engines.provider_slot();
    let bundle: Arc<str> = agent_bundle().into();
    std::thread::Builder::new()
        .name("cmux-browser-host-providers".into())
        .spawn(move || {
            let secret = crate::provider::ProviderSecret::new(secret);
            let _ =
                crate::server::serve_providers_notifying(listener, secret, slot, bundle, on_change);
        })
        .map_err(|e| e.to_string())?;
    Ok(())
}

fn inherited_listener(fd: i32, flag: &str) -> Result<std::os::unix::net::UnixListener, String> {
    crate::server::inherited_listener(fd).map_err(|error| format!("{flag} {error}"))
}

fn serve_command(options: &Options) -> i32 {
    // No descriptor this process inherited reaches a browser it starts.
    if let Err(error) = crate::server::seal_inherited_descriptors() {
        eprintln!("cmux-browser-host: sealing inherited descriptors: {error}");
        return 1;
    }
    // The secret fd is read before anything else is opened, so a wrong
    // fd number cannot take the socket or its lock file.
    let secret = match options.provider_secret_fd.map(read_secret_fd).transpose() {
        Ok(secret) => secret,
        Err(error) => {
            eprintln!("cmux-browser-host: provider secret: {error}");
            return 1;
        }
    };
    let owns_dir = std::env::var_os("CMUX_BROWSER_HOST_SOCKET").is_none_or(|p| p.is_empty());
    let listener = match options.agent_listen_fd {
        Some(fd) => inherited_listener(fd, "--agent-listen-fd"),
        None => bind(&options.socket, owns_dir).map_err(|error| error.to_string()),
    };
    let listener = match listener {
        Ok(listener) => listener,
        Err(error) => {
            eprintln!("cmux-browser-host: {error}");
            return 1;
        }
    };
    let cwd =
        std::env::current_dir().map(|p| p.display().to_string()).unwrap_or_else(|_| "/".into());
    // A Cloud machine is isolated (cx-d0d.7): every caller is refused
    // metadata, link-local and private ranges on every connection.
    let (egress, warnings) = crate::egress_scope::EgressScope::from_env();
    for warning in warnings {
        eprintln!("cmux-browser-host: {warning}");
    }
    let engines = Arc::new(HostEngines::new(agent_bundle()).with_egress(egress.clone()));
    let mut host = Host::new(engines.clone(), cwd).with_egress(egress);
    if let Some(fd) = options.history_fd {
        match crate::history_link::inherited_link(fd) {
            Ok(link) => host = host.with_history_link(link),
            Err(error) => {
                eprintln!("cmux-browser-host: --history-fd: {error}");
                return 1;
            }
        }
    }
    if let Some(secret) = &secret {
        host = host.with_grant_proof(crate::provider::ProviderSecret::new(secret.clone()));
    }
    let host = Arc::new(host);
    // The app's provider link is connected (its driver is in the slot and open).
    let provider_open = {
        let slot = engines.provider_slot();
        move || {
            slot.lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .as_ref()
                .is_some_and(|provider| provider.closed_reason().is_none())
        }
    };
    let idle = options.idle_exit_ms.filter(|_| options.supervised).map(|ms| {
        let (probe_host, provider_open) = (Arc::downgrade(&host), provider_open.clone());
        let busy = move || {
            let sessions = probe_host
                .upgrade()
                .is_some_and(|host| host.session_count() > 0 || host.connection_count() > 0);
            sessions || provider_open()
        };
        IdleExit::new(Duration::from_millis(ms), Arc::new(SystemClock), Box::new(busy))
    });
    let idle_weak = idle.as_ref().map(Arc::downgrade);
    let signal = Arc::downgrade(&engines);
    // Whether a provider was connected at the last change: its leaving is an edge.
    let had_provider = std::sync::atomic::AtomicBool::new(false);
    // A provider connected or left: the idle stop and waiting sessions see it.
    let on_change: Arc<dyn Fn() + Send + Sync> = Arc::new(move || {
        if let Some(idle) = idle_weak.as_ref().and_then(std::sync::Weak::upgrade) {
            let open = provider_open();
            if had_provider.swap(open, std::sync::atomic::Ordering::SeqCst) && !open {
                // The app that served this host went (a quit): exit now unless in use.
                idle.provider_left();
            } else {
                idle.changed();
            }
        }
        if let Some(engines) = signal.upgrade() {
            engines.provider_changed();
        }
    });
    host.on_sessions_changed(on_change.clone());
    if let Some(secret) = secret {
        let provider_listener = match options.provider_listen_fd {
            Some(fd) => inherited_listener(fd, "--provider-listen-fd"),
            None => bind(&crate::server::provider_socket_path(&options.socket), owns_dir)
                .map_err(|error| error.to_string()),
        };
        let started = provider_listener
            .and_then(|listener| start_provider_listener(listener, secret, &engines, on_change));
        if let Err(error) = started {
            eprintln!("cmux-browser-host: provider listener: {error}");
            return 1;
        }
    }
    if options.supervised {
        supervise_from_stdin();
    }
    if let Some(idle) = idle {
        let spawned = std::thread::Builder::new().name("supervisor-idle".into()).spawn(move || {
            if idle.wait() {
                // crash-allow: the idle stop; nothing to save (no session, no provider), and the daemon starts the host again on the next agent connect.
                std::process::exit(0);
            }
        });
        if spawned.is_err() {
            eprintln!("cmux-browser-host: cannot start the idle stop; running without it");
        }
    }
    match serve(listener, host) {
        Ok(()) => 0,
        Err(error) => {
            eprintln!("cmux-browser-host: {error}");
            1
        }
    }
}

/// `--supervised`: both sockets listen now, so the daemon may hand out
/// the credentials; then a thread waits for the end of stdin (the
/// daemon's end of the pipe closes when it stops or dies) and exits.
fn supervise_from_stdin() {
    let mut stdout = std::io::stdout().lock();
    // A daemon that cannot read the ready line is gone: stop with it.
    if writeln!(stdout, "ready").and_then(|()| stdout.flush()).is_err() {
        // crash-allow: a supervised host whose daemon is gone stops; no state to save (sessions are in memory).
        std::process::exit(0);
    }
    drop(stdout);
    let spawned = std::thread::Builder::new().name("supervisor-stdin".into()).spawn(|| {
        let mut sink = [0_u8; 256];
        let mut stdin = std::io::stdin().lock();
        // Bytes from the daemon mean nothing; only the end does.
        while matches!(stdin.read(&mut sink), Ok(n) if n > 0) {}
        // crash-allow: the end of stdin means the daemon stopped or died; the host stops with it.
        std::process::exit(0);
    });
    if spawned.is_err() {
        eprintln!("cmux-browser-host: cannot watch stdin; stopping");
        // crash-allow: without the stdin watch a supervised host could outlive its daemon.
        std::process::exit(1);
    }
}

/// Connects, starting a host in the background when none answers,
/// except on a socket a cmux daemon owns: there the daemon starts and
/// supervises the host (with the app's provider secret), and a host
/// started here would take its socket, so this waits for it instead.
fn connect(options: &Options) -> Result<UnixStream, String> {
    if let Ok(stream) = UnixStream::connect(&options.socket) {
        return Ok(stream);
    }
    if let Some(gone) = gone_link(&options.socket) {
        return Err(format!(
            "the cmux app that {} points at is gone (quit or relaunching); retry once it is back. \
             Never switch the person's window to reach a cmux tab.",
            gone.display()
        ));
    }
    if daemon_owns(&options.socket) {
        return wait_for(&options.socket).map_err(|()| {
            format!(
                "the cmux daemon's browser host does not answer on {}",
                options.socket.display()
            )
        });
    }
    let exe = std::env::current_exe().map_err(|e| format!("cannot find myself: {e}"))?;
    // argv[0] names the host: in the multicall cmux binary (a `cmux-browser-host`
    // link) current_exe is the real `cmux`, which picks its program from argv[0].
    cmux_process::Command::new(exe)
        .arg0("cmux-browser-host")
        .args(["serve", "--socket"])
        .arg(&options.socket)
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        // Its own process group: Ctrl-C in the caller's terminal must
        // not stop a host that other sessions use.
        .process_group(0)
        .spawn()
        .map_err(|e| format!("cannot start the browser host: {e}"))?
        .detach("the browser host serves every later eval; this caller exits after its own");
    wait_for(&options.socket)
        .map_err(|()| format!("the browser host did not start on {}", options.socket.display()))
}

/// A socket a cmux daemon owns: its terminals name it (`CMUX_BROWSER_HOST_SOCKET`
/// next to `CMUX_TUI_SOCKET`), or it is the host of the daemon this client
/// names (a Chief's agents: `CMUX_TUI_SOCKET` is a link to the app's daemon).
/// A host started here on it would take it from the daemon's host, which
/// the app's provider dials; before, such an agent started a host of its own
/// with no app on another path, and every `cef` session failed (2026-12-04).
fn daemon_owns(socket: &std::path::Path) -> bool {
    use cmux_tui_platform::browser_host_socket::{Source, resolve_current};
    let in_daemon = ["CMUX_TUI_SOCKET", "CMUX_MUX_SOCKET"]
        .iter()
        .any(|name| std::env::var_os(name).is_some_and(|p| !p.is_empty()));
    match resolve_current() {
        (resolved, Source::Daemon(_)) => resolved == socket,
        (resolved, Source::Named) => in_daemon && resolved == socket,
        (_, Source::Default) => false,
    }
}

/// The daemon link (a Chief's `state/app-daemon.sock`) whose host is
/// `socket`, when the link dangles: its app quit or is relaunching, so no
/// host will answer there until the app is back.
fn gone_link(socket: &std::path::Path) -> Option<PathBuf> {
    use cmux_tui_platform::browser_host_socket::{Source, daemon_target, resolve_current};
    match resolve_current() {
        (resolved, Source::Daemon(daemon))
            if resolved == socket
                && std::fs::symlink_metadata(&daemon).is_ok_and(|m| m.file_type().is_symlink())
                && !daemon_target(&daemon).exists() =>
        {
            Some(daemon)
        }
        _ => None,
    }
}

/// Connects within 10 seconds (a host that is starting).
fn wait_for(socket: &std::path::Path) -> Result<UnixStream, ()> {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        if let Ok(stream) = UnixStream::connect(socket) {
            return Ok(stream);
        }
        if Instant::now() >= deadline {
            return Err(());
        }
        // A bounded connect retry while the host starts, not a synchronization.
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn request(stream: &mut UnixStream, id: u64, method: &str, params: Value) -> Result<Value, Value> {
    let line = json!({"id": id, "method": method, "params": params, "origin": "cli"});
    writeln!(stream, "{line}").map_err(|e| json!({"code": "closed", "message": e.to_string()}))?;
    let mut reader = BufReader::new(
        stream.try_clone().map_err(|e| json!({"code": "closed", "message": e.to_string()}))?,
    );
    let mut reply = String::new();
    reader
        .read_line(&mut reply)
        .map_err(|e| json!({"code": "closed", "message": e.to_string()}))?;
    let reply: Value = serde_json::from_str(&reply).map_err(
        |_| json!({"code": "closed", "message": "the browser host closed the connection"}),
    )?;
    match reply.get("error") {
        Some(error) if !error.is_null() => Err(error.clone()),
        _ => Ok(reply.get("result").cloned().unwrap_or(Value::Null)),
    }
}

fn simple(options: &Options, method: &str, params: Value) -> i32 {
    let mut stream = match connect(options) {
        Ok(stream) => stream,
        Err(error) => {
            eprintln!("cmux-browser-host: {error}");
            return 1;
        }
    };
    match request(&mut stream, 1, method, params) {
        Ok(result) => {
            println!("{}", serde_json::to_string_pretty(&result).unwrap_or_default());
            0
        }
        Err(error) => {
            eprintln!("{}", error["message"].as_str().unwrap_or("error"));
            1
        }
    }
}

/// A request whose answer is not printed (cleanup).
fn simple_quiet(options: &Options, method: &str, params: Value) {
    if let Ok(mut stream) = connect(options) {
        let _ = request(&mut stream, 1, method, params);
    }
}

/// Without `--session` the call is a one-shot session, as `cmux browser
/// repl --eval` is: its own name, closed after the call, so nothing
/// (variables, tabs, ref numbers) carries over to the next call.
fn eval_command(options: &Options, named: bool) -> i32 {
    let Some(code) = &options.code else {
        eprintln!("cmux-browser-host eval: pass code or - for stdin");
        return 2;
    };
    if !named {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let mut one_shot = options.clone();
        one_shot.session = format!("oneshot-{}-{nanos:x}", std::process::id());
        let code = eval_in(&one_shot, code);
        simple_quiet(&one_shot, "browser.repl.close", json!({"session": one_shot.session}));
        return code;
    }
    eval_in(options, code)
}

fn eval_in(options: &Options, code: &str) -> i32 {
    let mut stream = match connect(options) {
        Ok(stream) => stream,
        Err(error) => {
            eprintln!("cmux-browser-host: {error}");
            return 1;
        }
    };
    if let Err(error) = request(
        &mut stream,
        1,
        "browser.repl.open",
        json!({
            "session": options.session,
            "engine": options.engine,
            "cwd": caller_cwd(),
            "terminal": caller_terminal(),
            "workspace": caller_workspace(),
        }),
    ) {
        eprintln!("{}", error["message"].as_str().unwrap_or("error"));
        return 1;
    }
    let mut params = json!({"session": options.session, "code": code});
    if let Some(max) = options.max_output {
        params.set("maxOutput", json!(max));
    }
    if let Some(ms) = options.timeout_ms {
        params.set("timeoutMs", json!(ms));
    }
    match request(&mut stream, 2, "browser.repl.eval", params) {
        Ok(result) => {
            print!("{}", result["output"].as_str().unwrap_or(""));
            match result["error"].as_str() {
                Some(error) => {
                    eprintln!("{error}");
                    1
                }
                None => 0,
            }
        }
        Err(error) => {
            eprintln!("{}", error["message"].as_str().unwrap_or("error"));
            1
        }
    }
}

/// The caller's cmux terminal, so the app draws the session's lease in
/// that agent's presence colour (display only).
fn caller_terminal() -> Option<String> {
    std::env::var("CMUX_TUI_TERMINAL_ID").ok().filter(|id| !id.is_empty())
}

/// The caller's cmux workspace (`CMUX_WORKSPACE_ID`), where the app opens
/// the session's tabs: the caller's own, never the focused one.
fn caller_workspace() -> Option<String> {
    std::env::var("CMUX_WORKSPACE_ID").ok().filter(|id| !id.is_empty())
}

/// The caller's directory, the session's fs root when it is narrow enough.
fn caller_cwd() -> String {
    std::env::current_dir().map(|p| p.display().to_string()).unwrap_or_default()
}
