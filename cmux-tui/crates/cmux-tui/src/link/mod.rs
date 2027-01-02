//! `cmux link`: the per-user process that owns this machine's overlay
//! endpoint (plans/cmux-next/transport.md 3 and 12a). Slice 1: direct paths
//! to paired peers only, no relay.

use cmux_tui_core::server::agent_transfer::MuxAgentTransferExt;
mod access_cli;
mod acpmux;
mod agent_cli;
pub(crate) mod carrier_tunnel;
mod cloud_fs;
mod control;
mod daemon_entry;
pub(crate) use daemon_entry::DaemonEntryStartup;
mod chat_cli;
mod dial;
mod dial_cli;
mod enrollment;
mod ensure;
mod inbound;
mod key_adoption;
mod key_lock;
// Also in tests elsewhere: its plist rewrite needs no launchd.
#[cfg(any(test, target_os = "macos"))]
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
mod launchd;
mod lines;
pub(crate) use cmux_tui_link_sync::machine_gate;
mod machine_pin;
pub(crate) mod machine_update;
mod mesh;
mod paired_streams;
mod process_exit;
mod state_dir_watch;
// `cmux link seed plan`; `cmux link seed push|clone|pull|fetch|move|promote` is [`seed_cli`].
pub(crate) use cmux_tui_link_sync::{seed, seed_cli};
#[path = "seed_cli/fetch.rs"]
mod seed_cli_fetch;

/// `cmux ssh --repo` (`remote_cli.rs`): seed `local` into `remote` over the link
/// `socket` serves, as `cmux link seed push --since-last` and then a full push when
/// there is no previous push. The answer is `link seed push`'s JSON line.
pub(crate) fn seed_repo(socket: &Path, local: &Path, remote: &str) -> serde_json::Value {
    if let Some(refusal) = managed::refusal() {
        return refusal;
    }
    install_sync_hooks();
    let pushed = match seed_cli::push_since_last(socket, local, remote) {
        Err(error) if seed_cli::failure_code(&error) == "seed.no_previous" => {
            seed_cli::push(socket, local, remote, None)
        }
        other => other,
    };
    match pushed {
        Ok(pushed) => pushed.json(),
        Err(error) => seed_cli::failure(&error),
    }
}
/// Whether `error` is a socket timeout: SO_RCVTIMEO and SO_SNDTIMEO end a blocking read or write
/// with EAGAIN (`WouldBlock`; os error 35 on macOS, 11 on Linux), and some platforms answer
/// `TimedOut`. Shown as is it reads "Resource temporarily unavailable (os error 11)", which says
/// nothing of what stalled: every pump words it as the silence it is.
pub(crate) use cmux_tui_link_sync::socket_timed_out;

/// Installs `cmux-tui` host callbacks into `cmux-tui-link-sync` (idempotent).
pub(crate) fn install_sync_hooks() {
    cmux_tui_link_sync::install_host(cmux_tui_link_sync::HostHooks {
        build_identity: crate::build_identity::identity,
        build_time: crate::build_identity::time,
        platform_origin: crate::cli::platform_origin,
        app_access_token: crate::cli::app_access_token,
        seed_fetch: seed_cli_fetch::run,
        when_transfer_forbidden: managed::when_forbidden,
    });
}

/// Stops the live two-way sync of chat `chat` (`cmux link live`, sync_cli/live.rs). Whether one ran.
pub(crate) fn live_stop_chat(chat: &str) -> anyhow::Result<bool> {
    install_sync_hooks();
    sync_cli::live::stop_chat(chat)
}

mod managed;
pub(crate) use cmux_tui_link_sync::spans;
mod start_chat_cli;
mod state;
pub(crate) use cmux_tui_link_sync::sync_cli;

#[cfg(test)]
mod acpmux_tests;
#[cfg(test)]
mod e2e_tests;
#[cfg(test)]
mod outgoing_revocation_tests;
#[cfg(test)]
mod revocation_tests;
#[cfg(test)]
mod tests;

use std::collections::HashMap;
use std::net::{IpAddr, Ipv6Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Context as _, anyhow, bail};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use cmux_link::LINK_PORT;
use cmux_link::overlay_addr::overlay_address;
use cmux_link::owner_session::OwnerSession;
use cmux_link::pairing::{PairingRecord, Pairings};
use cmux_link::registration::{self, Registration};
use cmux_wg::{InterfaceAddress, WgMesh, WgMeshConfig};
use serde_json::json;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

use self::acpmux::AcpmuxTarget;
use self::control::{Peers, serve_local, serve_overlay};
use self::dial::Overlay as _;
use self::mesh::MeshOverlay;
use self::state::{LINK_MTU, LinkConfig, LinkState};
use crate::localization::catalog;

/// The data behind `mutex`, also after a panic in another holder. The link's
/// peer map is consistent after every single step, so a poisoned lock is safe to keep using; the link never panics on it.
fn locked<T>(mutex: &std::sync::Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Start the session daemon's remote entry next to `session_socket` when
/// `enabled` (`--link-entry`): only the link may connect, and its gate
/// ([`link_entry_gate`]) admits only the seven `fs-v1` ops. On a Cloud host
/// this also installs the daemon's file owner (`cloud_fs`); elsewhere the
/// admitted fs ops answer `fs.unavailable`. Every host also learns how it
/// guards chats moved in (`agent-transfer-v1`).
pub(crate) fn start_link_entry(
    enabled: bool,
    mux: &Arc<cmux_tui_core::Mux>,
    session_socket: &Path,
) -> anyhow::Result<Option<cmux_tui_core::server::RemoteEntryServer>> {
    use cmux_tui_core::server::{LinkVerifier, serve_remote_entry};
    if cloud_fs::install_file_owner() {
        // Frees what archived, deleted and brought-back chats left in their projections on this
        // machine, at start and on a timer (RFD 0007, hard case 8).
        cmux_tui_core::projection::start_reaper(crate::acp::daemon_socket_path());
    }
    mux.set_agent_transfer_host(cloud_fs::agent_transfer_host());
    // What a stamp's `check` means is fixed here, at daemon start, from the
    // config `main` took from the environment (G4); a real verifier is
    // refused until G1 and G2 hold. The mode is logged once (G3).
    let choice = cmux_link::token::daemon_verifier_choice();
    let checks = cmux_link::token::StampChecks::at_daemon_start(choice.config);
    eprintln!("{}", cmux_link::token::mode_log_line(choice, &checks));
    if !enabled {
        return Ok(None);
    }
    let checks = checks?;
    let verifier: LinkVerifier = Arc::new(|stream: &std::os::unix::net::UnixStream| {
        cmux_link::caller::verify(stream).map_err(std::io::Error::from)
    });
    let path = cmux_link::entry_path::remote_entry_socket_path(session_socket);
    Ok(Some(serve_remote_entry(mux.clone(), &path, verifier, link_entry_gate(), checks)?))
}

/// The gate of the remote entry: exactly the seven `fs-v1` ops and the two
/// `git-seed-v1` ops, every other frame denied (`remote_denied`).
fn link_entry_gate() -> Arc<dyn cmux_tui_core::server::RemoteGate> {
    Arc::new(cmux_tui_core::server::FsGate)
}

/// `cmux link ...` from `main`: the exit code, with any error on stderr.
pub(crate) fn run(args: &[String]) -> i32 {
    install_sync_hooks();
    // `link` prints JSON only: a `--json` written before an action (`cmux
    // --json link status` puts it there) only asks for the error object on
    // a refusal, and never hides the action from the dispatch below.
    let json = args.first().is_some_and(|arg| arg == "--json");
    let args = if json { args.get(1..).unwrap_or_default() } else { args };
    if let Some(code) = managed::refused(args) {
        return code;
    }
    // `dial` has its own exit codes and always one JSON line on stderr.
    if args.first().map(String::as_str) == Some("dial") {
        return dial_cli::run(&args[1..]);
    }
    // `chat`: a Cloud machine's chats as the caller's role reaches them (one JSON object out).
    if args.first().map(String::as_str) == Some("chat") {
        return chat_cli::run(args.get(1..).unwrap_or_default());
    }
    // `sync` answers one JSON line on stdout and has its own exit codes too.
    if args.first().map(String::as_str) == Some("sync") {
        return sync_cli::run(&args[1..]);
    }
    // `project`: a big folder projected onto a Cloud machine (sync_cli/project.rs).
    if args.first().map(String::as_str) == Some("project") {
        return sync_cli::project::run(args.get(1..).unwrap_or_default());
    }
    // `live`: an AutoCloud chat's folder synced both ways, live (sync_cli/live.rs).
    if args.first().map(String::as_str) == Some("live") {
        return sync_cli::live::run(args.get(1..).unwrap_or_default());
    }
    // `offload`: one local command run on a machine over this folder's view, its writes
    // published back (sync_cli/offload.rs, RFD 0007 step 7).
    if args.first().map(String::as_str) == Some("offload") {
        return sync_cli::offload::run(args.get(1..).unwrap_or_default());
    }
    // `memory`: the person's agent memory follows them (sync_cli/memory.rs).
    if args.first().map(String::as_str) == Some("memory") {
        return sync_cli::memory::run(args.get(1..).unwrap_or_default());
    }
    if args.first().map(String::as_str) == Some("seed") {
        if matches!(
            args.get(1).map(String::as_str),
            Some("push" | "clone" | "pull" | "fetch" | "move" | "promote" | "copy-rest")
        ) {
            return seed_cli::run(args.get(1..).unwrap_or_default());
        }
        if args.get(1).map(String::as_str) == Some("workspace-remote") {
            return seed::workspace_remote::run(args.get(2..).unwrap_or_default());
        }
        return seed::run(&args[1..]);
    }
    // So do `agent` and `access`.
    if args.first().map(String::as_str) == Some("agent") {
        return agent_cli::run(&args[1..]);
    }
    if args.first().map(String::as_str) == Some("access") {
        return access_cli::run(&args[1..]);
    }
    if args.first().map(String::as_str) == Some("machine") {
        if args.get(1).map(String::as_str) == Some("pin") {
            return machine_pin::run(args.get(2..).unwrap_or_default());
        }
        return machine_update::run(&args[1..]);
    }
    // `open` and `mint`: runnable links (cli/runnable_link.rs, hq#23807), off by default.
    if matches!(args.first().map(String::as_str), Some("open" | "mint")) {
        return crate::cli::runnable_link::run(args, json);
    }
    if args.first().map(String::as_str) == Some("start-chat") {
        return start_chat_cli::run(args.get(1..).unwrap_or_default());
    }
    // Asked-for help is a success on stdout, like every other scope.
    if matches!(args.first().map(String::as_str), Some("-h" | "--help" | "help")) {
        print!("{}", help_text());
        return 0;
    }
    // `cmux link init --help`: that action's own lines. Before, `flags` read `--help` as an
    // unknown option and exited 2 (the Cloud and remote command matrix, cmux#48221).
    if let Some(text) = args
        .split_first()
        .filter(|(_, rest)| asks_help(rest))
        .and_then(|(action, _)| verb_help(action))
    {
        print!("{text}");
        return 0;
    }
    match run_link(args) {
        Ok(()) => 0,
        // A word or option `link` does not have: exit 2 with the help to
        // run, like every scope (docs/cli-conventions.md in cmuxterm-hq).
        Err(error) if error.is::<LinkUsage>() => {
            let mut message = error.to_string();
            if !message.contains("--help") {
                message.push_str("; run `cmux link --help`");
            }
            if json || args.iter().any(|arg| arg == "--json") {
                eprintln!(
                    "{}",
                    json!({"code": "usage.invalid", "message": message, "details": {}, "retryable": false})
                );
            } else {
                eprintln!("{}: {message}", crate::cli::BIN);
            }
            2
        }
        Err(error) => {
            eprintln!("{error}");
            1
        }
    }
}

/// A usage error of `cmux link`: an action or option it does not have.
#[derive(Debug)]
struct LinkUsage(String);

impl std::fmt::Display for LinkUsage {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl std::error::Error for LinkUsage {}

fn link_usage(message: String) -> anyhow::Error {
    anyhow::Error::new(LinkUsage(message))
}

fn help_text() -> String {
    let text = format!("{}\n{}", catalog().remote_client.link_help, enrollment::help());
    // The cmux app's `link …` verbs too (cli/app_action_help.rs).
    crate::cli::app_action_help::append("link", &text).unwrap_or(text)
}

/// The actions [`run_link`] parses itself, each with its own `--help` ([`verb_help`]).
const OWN_ACTIONS: &[&str] = &[
    "init",
    "show",
    "peer",
    "serve",
    "ensure",
    "stop",
    "archive",
    "status",
    "install-agent",
    "uninstall-agent",
];

/// `-h` or `--help` among an action's words.
fn asks_help(rest: &[String]) -> bool {
    rest.iter()
        .take_while(|word| *word != "--")
        .any(|word| matches!(word.as_str(), "-h" | "--help"))
}

/// `cmux link <action> --help`: the usage line with the action named, the action's own lines of
/// `cmux link --help` (its entry and the lines indented under it), and the closing note every
/// action shares. `None` for a word that is not one of [`OWN_ACTIONS`].
fn verb_help(action: &str) -> Option<String> {
    verb_help_from(action, catalog().remote_client.link_help, enrollment::help())
}

fn verb_help_from(action: &str, help: &str, enrollment: &str) -> Option<String> {
    if !OWN_ACTIONS.contains(&action) {
        return None;
    }
    let mut lines = help.lines();
    // `USAGE: cmux link <init|show|…> [OPTIONS]` becomes `USAGE: cmux link init [OPTIONS]`.
    let first = lines.next()?;
    // `split_once` keeps this free of byte-index slicing (the panic ratchet).
    let usage = match first.split_once('<') {
        Some((head, rest)) => match rest.split_once('>') {
            Some((_, tail)) => format!("{head}{action}{tail}"),
            None => first.to_owned(),
        },
        None => first.to_owned(),
    };
    let mut own = String::new();
    let mut inside = false;
    for line in lines {
        if let Some(entry) = line.strip_prefix("  ").filter(|entry| !entry.starts_with(' ')) {
            let word = entry.split_whitespace().next().unwrap_or_default();
            inside = word == action;
        } else if !line.starts_with("   ") {
            inside = false;
        }
        if inside {
            own.push_str(line);
            own.push('\n');
        }
    }
    if own.is_empty() {
        return None;
    }
    let note = help.lines().rev().find(|line| !line.trim().is_empty()).unwrap_or_default();
    let enrollment = if action == "init" { format!("\n{enrollment}") } else { String::new() };
    Some(format!("{usage}\n\n{own}{enrollment}\n{note}\n"))
}

fn tokio_runtime() -> anyhow::Result<tokio::runtime::Runtime> {
    Ok(tokio::runtime::Builder::new_multi_thread().enable_all().build()?)
}

/// `cmux link <action> ...`.
fn run_link(args: &[String]) -> anyhow::Result<()> {
    let help = || anyhow!(help_text());
    // `link` prints JSON only: `--json` anywhere is a no-op, never an
    // unknown option.
    let args: Vec<String> = args.iter().filter(|arg| *arg != "--json").cloned().collect();
    let args = args.as_slice();
    let Some(action) = args.first().map(String::as_str) else { return Err(help()) };
    let rest = &args[1..];
    match action {
        "init" => {
            run_init(&flags(rest, &["--state-dir", "--install", "--port", "--server-identity"])?)
        }
        "show" => run_show(&flags(rest, &["--state-dir"])?),
        "peer" => run_peer(rest),
        "serve" => run_serve(&flags(
            rest,
            &["--state-dir", "--session-socket", "--server-config", "--ready-fd", key_lock::FLAG],
        )?),
        "ensure" => {
            // `--handoff` is the one flag without a value.
            let handoff = rest.iter().any(|arg| arg == "--handoff");
            let rest: Vec<String> =
                rest.iter().filter(|arg| *arg != "--handoff").cloned().collect();
            ensure::run_ensure(
                &flags(
                    &rest,
                    &["--state-dir", "--install", "--port", "--session-socket", "--server-config"],
                )?,
                handoff,
            )
        }
        "stop" => ensure::run_stop(&flags(rest, &["--state-dir"])?),
        "archive" => ensure::run_archive(&flags(rest, &["--state-dir"])?),
        "status" => ensure::run_status(&flags(rest, &["--state-dir"])?),
        #[cfg(target_os = "macos")]
        "install-agent" => run_install_agent(&flags(rest, &["--state-dir", "--session-socket"])?),
        #[cfg(target_os = "macos")]
        "uninstall-agent" => {
            flags(rest, &[])?;
            launchd::uninstall()?;
            print_json(&json!({"ok": true}));
            Ok(())
        }
        "-h" | "--help" | "help" => Err(help()),
        other => Err(link_usage(catalog().remote_client.unknown_action("link", other))),
    }
}

type Flags = HashMap<&'static str, String>;

/// `--name value` pairs, each named in `allowed`, each at most once.
fn flags(args: &[String], allowed: &[&'static str]) -> anyhow::Result<Flags> {
    let mut values = Flags::new();
    let mut index = 0;
    while index < args.len() {
        let argument = args[index].as_str();
        let Some(name) = allowed.iter().copied().find(|name| *name == argument) else {
            return Err(link_usage(catalog().remote_client.unknown_option(argument)));
        };
        let value = args
            .get(index + 1)
            .ok_or_else(|| link_usage(catalog().remote_client.option_needs_value(name)))?;
        if values.insert(name, value.clone()).is_some() {
            return Err(link_usage(catalog().remote_client.option_once(name)));
        }
        index += 2;
    }
    Ok(values)
}

fn required<'a>(flags: &'a Flags, name: &str) -> anyhow::Result<&'a str> {
    flags
        .get(name)
        .map(String::as_str)
        .ok_or_else(|| link_usage(catalog().remote_client.option_needs_value(name)))
}

fn state(flags: &Flags) -> anyhow::Result<LinkState> {
    Ok(LinkState::open(flags.get("--state-dir").map(PathBuf::from))?)
}

fn print_json(value: &serde_json::Value) {
    println!("{value}");
}

fn run_init(flags: &Flags) -> anyhow::Result<()> {
    let port = match flags.get("--port") {
        Some(port) => port.parse().map_err(|_| {
            link_usage(catalog().remote_client.invalid_option_value("--port", "PORT"))
        })?,
        None => state::DEFAULT_PORT,
    };
    // Resolve an enrollment before opening (and creating) link state. It never
    // creates or changes a server identity, and never copies its private key.
    let (install, server_identity) = match flags.get("--server-identity") {
        Some(path) => {
            let path = PathBuf::from(path);
            let identity = cmux_server::pairing::EnrolledIdentity::load(&path)?;
            let install = identity.paired().install.clone();
            if flags.get("--install").is_some_and(|wanted| wanted != &install) {
                bail!("server_link.identity_conflict");
            }
            (install, Some(std::fs::canonicalize(path)?))
        }
        None => (required(flags, "--install")?.to_string(), None),
    };
    let state = state(flags)?;
    let _ensure_lock = server_identity.as_ref().map(|_| ensure::ensure_lock(&state)).transpose()?;
    // `serve` holds this lock for its lifetime: init cannot rewrite its config.
    let _lock = server_identity.as_ref().map(|_| serve_lock(&state)).transpose()?;
    let local = server_identity.is_none();
    state.init(&LinkConfig { install, port, server_identity })?;
    if local {
        key_lock::record_home(&state)?;
    }
    run_show_state(&state)
}

fn run_show(flags: &Flags) -> anyhow::Result<()> {
    run_show_state(&state(flags)?)
}

fn run_show_state(state: &LinkState) -> anyhow::Result<()> {
    print_json(&show_json(state)?);
    Ok(())
}

/// `cmux link show`: the install, key and state, the live link's socket,
/// and the pairing file the app watches for peer changes (`peers_file`).
fn show_json(state: &LinkState) -> anyhow::Result<serde_json::Value> {
    let config = state.config()?;
    let public_key = state.own_public_key()?;
    let live = ensure::live(state);
    if config.server_identity.is_some()
        && let Some(live) = &live
        && !ensure::query_status(&live.socket)
            .map(|status| ensure::matches_enrollment(state, &status))
            .transpose()?
            .unwrap_or(false)
    {
        bail!("server_link.identity_mismatch");
    }
    let adopted = key_adoption::adopted(state)?;
    Ok(json!({
        "install": config.install,
        "public_key": STANDARD.encode(public_key),
        "overlay_address": overlay_address(&config.install).to_string(),
        "port": config.port,
        "running": live.is_some(),
        "socket": live.map(|registration| registration.socket),
        "peers_file": state.peers_path(),
        "identity_source": if config.server_identity.is_some() { "server_pairing" } else { "local" },
        // The link key the node key replaced, and the paired peers not told yet.
        "retired_public_key": adopted.as_ref().and_then(|adopted| adopted.retired_public_key.clone()),
        "retiring_for": adopted.map(|adopted| adopted.pending).unwrap_or_default(),
    }))
}

fn run_peer(args: &[String]) -> anyhow::Result<()> {
    let Some(action) = args.first().map(String::as_str) else {
        return Err(anyhow!(help_text()));
    };
    let rest = &args[1..];
    match action {
        "add" => {
            let flags = flags(
                rest,
                &["--state-dir", "--install", "--user", "--team", "--public-key", "--endpoint"],
            )?;
            let endpoint = match flags.get("--endpoint") {
                Some(text) => Some(text.parse::<SocketAddr>().map_err(|_| {
                    link_usage(
                        catalog().remote_client.invalid_option_value("--endpoint", "IP:PORT"),
                    )
                })?),
                None => None,
            };
            let record = PairingRecord {
                install: required(&flags, "--install")?.to_string(),
                user: required(&flags, "--user")?.to_string(),
                team: required(&flags, "--team")?.to_string(),
                public_key: required(&flags, "--public-key")?.to_string(),
                endpoint,
            };
            change_peers(&flags, |pairings| pairings.upsert(record).map(|()| true))
        }
        "remove" => {
            let flags = flags(rest, &["--state-dir", "--install"])?;
            let install = required(&flags, "--install")?.to_string();
            change_peers(&flags, |pairings| Ok(pairings.remove(&install)))
        }
        "list" => {
            let flags = flags(rest, &["--state-dir"])?;
            let state = state(&flags)?;
            print_json(&serde_json::to_value(Pairings::load(&state.peers_path())?)?);
            Ok(())
        }
        other => Err(link_usage(catalog().remote_client.unknown_action("link peer", other))),
    }
}

/// Apply `change` to the pairing file, then ask a running link to reload.
fn change_peers(
    flags: &Flags,
    change: impl FnOnce(&mut Pairings) -> std::io::Result<bool>,
) -> anyhow::Result<()> {
    let state = state(flags)?;
    // Under the file's lock, which a running link's inbound rekeys take too.
    let changed = Pairings::update(&state.peers_path(), change)?;
    let reloaded = match ensure::live(&state) {
        Some(live) => tokio_runtime()?.block_on(reload(&live.socket)),
        None => false,
    };
    print_json(&json!({"ok": true, "changed": changed, "reloaded": reloaded}));
    Ok(())
}

async fn reload(socket: &Path) -> bool {
    let Ok(mut stream) = tokio::net::UnixStream::connect(socket).await else { return false };
    if stream.write_all(b"{\"op\":\"link.reload\"}\n").await.is_err() {
        return false;
    }
    let mut reply = String::new();
    let _ = BufReader::new(stream).read_line(&mut reply).await;
    reply.trim() == "{\"ok\":true}"
}

fn run_serve(flags: &Flags) -> anyhow::Result<()> {
    // Before any setup: an update during it is still seen (`launchd_refresh.rs`).
    #[cfg(target_os = "macos")]
    let watch = launchd::plist_path()
        .ok()
        .and_then(|plist| crate::launchd_refresh::for_agent(launchd::LABEL, plist));
    #[cfg(not(target_os = "macos"))]
    let watch: Option<AgentWatch> = None;
    let state = state(flags)?;
    let session_socket = flags.get("--session-socket").map(PathBuf::from);
    // `server.json` is read once: the owner session is parsed from, and
    // `link.status` hashes, the same bytes.
    let config_path = server_config_path(flags);
    let config_bytes = read_server_config(config_path.as_deref())?;
    let owner = owner_session(config_path.as_deref(), config_bytes.as_deref())?;
    let mut ready = match flags.get("--ready-fd") {
        Some(fd) => Some(ensure::ReadyPipe::take(fd)?),
        None => None,
    };
    // One link per state directory, for its whole life, taken before the
    // UDP bind: a second `serve` of the same state directory stops here.
    let _lock = serve_lock(&state)?;
    // This machine's WireGuard key, for the link's whole life, before the key
    // is read: while another process holds it, this link does not serve.
    let explicit = flags.get(key_lock::FLAG).map(PathBuf::from);
    // launchd gives `serve` none of the app's environment: without the flag,
    // the lock directory below is a guess (`key_lock.rs`).
    #[cfg(target_os = "macos")]
    if explicit.is_none() && crate::launchd_refresh::run_by_launchd(launchd::LABEL) {
        eprintln!(
            "warning: launchd runs this link without {}: its WireGuard key lock directory is \
             guessed; run `cmux link ensure` or `cmux link install-agent` from the app to fix the agent",
            key_lock::FLAG
        );
    }
    let key = key_lock::take(&state, explicit.as_deref(), &mut ready)?;
    let served = ensure::Served::of(flags, config_path, config_bytes.as_deref());
    // Shared with the Cloud tunnel (`carrier_tunnel.rs`), which keeps only a weak handle.
    let key = Arc::new(key);
    let runtime = tokio_runtime()?;
    let result = runtime.block_on(serve(state, &key, session_socket, owner, ready, served, watch));
    // A blocking call still running (the Cloud tunnel's `auth.token` ask, up to 30 s) is not
    // waited for: `link stop` gives the link 10 s (`ensure::STOP_BUDGET`). The hub it may have
    // started ends with this process (`wg hub --exit-with-parent`).
    runtime.shutdown_timeout(RUNTIME_SHUTDOWN);
    result
}

/// How long the ended link waits for its runtime's blocking calls.
const RUNTIME_SHUTDOWN: std::time::Duration = std::time::Duration::from_secs(2);

/// `<state>/link.lock`, held by a running `serve` (never blocks).
fn serve_lock(state: &LinkState) -> anyhow::Result<std::fs::File> {
    let path = state.dir().join("link.lock");
    let file = state::open_lock(&path)?;
    // SAFETY: flock on a descriptor this process owns.
    if unsafe { libc::flock(std::os::fd::AsRawFd::as_raw_fd(&file), libc::LOCK_EX | libc::LOCK_NB) }
        != 0
    {
        let error = std::io::Error::last_os_error();
        if error.raw_os_error() == Some(libc::EWOULDBLOCK) {
            return Err(anyhow!("a cmux link already runs for {}", state.dir().display()));
        }
        return Err(error).context("lock the link state directory");
    }
    Ok(file)
}

/// The `server.json` a link reads its owner session from: `--server-config
/// PATH`, else the user-mode `~/.config/cmux/server.json` (on macOS
/// `~/.config/cmux-next/server.json`, unless an older install keeps
/// `~/.config/cmux`: cmux_server_core::layout::macos_user_dir, the layout's own answer);
/// none without HOME.
pub(super) fn server_config_path(flags: &Flags) -> Option<PathBuf> {
    let home = std::env::var_os("HOME").map(PathBuf::from);
    server_config_path_in(
        flags.get("--server-config").map(String::as_str),
        home.as_deref(),
        cfg!(target_os = "macos"),
    )
}

/// [`server_config_path`] for a given `--server-config`, `home` and platform (tests).
pub(super) fn server_config_path_in(
    flag: Option<&str>,
    home: Option<&Path>,
    macos: bool,
) -> Option<PathBuf> {
    match flag {
        Some(path) => Some(PathBuf::from(path)),
        // Shortcut: duplicates the user-mode layout of cmux-server-core; use
        // its layout code when the next Cargo WINDOW allows the dependency
        // (bead cx-uu3).
        None => home.map(|home| {
            let dir = if macos {
                cmux_server_core::layout::macos_user_dir(home, false)
            } else {
                cmux_server_core::layout::MACOS_USER_LEGACY_DIR
            };
            home.join(".config").join(dir).join("server.json")
        }),
    }
}

/// The bytes of `server.json` at `path`; none when there is no path or no file.
pub(super) fn read_server_config(path: Option<&Path>) -> anyhow::Result<Option<Vec<u8>>> {
    let Some(path) = path else { return Ok(None) };
    match std::fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error).with_context(|| format!("read {}", path.display())),
    }
}

/// The owner session block of `server.json` (`--server-config PATH`, else
/// the user-mode one, [`server_config_path`]) from its `bytes`; none when
/// absent. An invalid block stops the link instead of serving with a guess.
fn owner_session(
    path: Option<&Path>,
    bytes: Option<&[u8]>,
) -> anyhow::Result<Option<Arc<OwnerSession>>> {
    let Some(bytes) = bytes else { return Ok(None) };
    let where_ = || {
        format!(
            "read owner_session in {}",
            path.map(Path::display).map(|p| p.to_string()).unwrap_or_default()
        )
    };
    let text = std::str::from_utf8(bytes).with_context(where_)?;
    let owner = OwnerSession::parse(text).with_context(where_)?;
    Ok(owner.map(Arc::new))
}

async fn serve(
    state: LinkState,
    key: &Arc<cmux_link::key_holder::KeyHolder>,
    session_socket: Option<PathBuf>,
    owner: Option<Arc<OwnerSession>>,
    ready: Option<ensure::ReadyPipe>,
    served: ensure::Served,
    watch: Option<AgentWatch>,
) -> anyhow::Result<()> {
    let config = state.config().context("run `cmux link init --install ID` first")?;
    // One key per machine: the node key in this machine's acpmux home, adopted under the held
    // key lock and the pairing file's lock (`key_adoption.rs`). The paired peers are read
    // after it (`Peers::load` below), so a peer added during the adoption is not missed. The
    // home is the one the app recorded (`key_lock::record_home`): launchd gives `serve` none of
    // the app's environment, so it is never resolved here.
    let acpmux_home = ::acpmux::cli::mesh_node_key::recorded_home(state.dir());
    let served_key = key_adoption::serve_key(&state, key, acpmux_home.as_deref()).await?;
    let public_key = state::public_key(&served_key.key);
    let mut own_keys = vec![public_key];
    own_keys.extend(served_key.retiring.as_ref().map(|retiring| state::public_key(&retiring.key)));
    let socket =
        tokio::net::UdpSocket::bind(SocketAddr::from((Ipv6Addr::UNSPECIFIED, config.port)))
            .await
            .with_context(|| format!("bind UDP port {}", config.port))?;
    let own = overlay_address(&config.install);
    let mesh_config = WgMeshConfig {
        private_key: served_key.key,
        addresses: vec![InterfaceAddress { address: IpAddr::V6(own), prefix: 128 }],
        mtu: LINK_MTU,
    };
    // Peers not told the adopted key yet still reach the retired one, on this same socket.
    let (mesh, retiring) = match served_key.retiring {
        Some(retiring) => {
            (WgMesh::start_retiring(mesh_config, retiring.key, socket)?, retiring.pending)
        }
        None => (WgMesh::start(mesh_config, socket)?, Default::default()),
    };
    let still_retiring = !retiring.is_empty();
    let overlay = Arc::new(MeshOverlay::new(mesh));
    overlay.set_retiring(retiring);
    overlay.retiring().answer_with(public_key);
    let peers = Arc::new(Peers::load(state.peers_path())?);
    // A peer that adopted too and names its key over the retired one gets the node key back.
    peers.answer_rekeys_from(overlay.retiring());
    peers.own_keys(own_keys);
    overlay.sync_peers(&peers.snapshot()).await?;
    let listener = overlay.listen(LINK_PORT).await?;
    let socket_path = state.socket_path();
    let local = bind_local(&socket_path)?;
    let pid = std::process::id();
    let udp = overlay.local_addr()?.to_string();
    let status: Arc<str> =
        ensure::status_line(&state, &config, &socket_path, pid, &udp, &served, &public_key)
            .to_string()
            .into();
    registration::write(&state.registration_dir(), &Registration::new(socket_path.clone(), pid))?;
    let ready_line = json!({
        "event": "link-ready",
        "socket": socket_path,
        "pid": pid,
        "overlay_address": own.to_string(),
        "udp": udp,
        "relay_available": cmux_link::dial::RELAY_AVAILABLE,
    });
    print_json(&ready_line);
    if let Some(ready) = ready {
        ready.send(&ready_line);
    }
    // The Cloud tunnel hub for the ssh backup carrier, on the key this link holds.
    let tunnel =
        carrier_tunnel::keep(state.dir().to_path_buf(), Arc::downgrade(key), acpmux_home.clone());
    // A paired peer's `acpmux` stream goes to this user's acpmux listener.
    let acpmux = AcpmuxTarget::for_home(acpmux_home);
    let result = tokio::select! {
        served = serve_local(local, overlay.clone(), peers.clone(), status) => served.map_err(anyhow::Error::from),
        () = serve_overlay(listener, peers.clone(), session_socket, owner, acpmux) => Ok(()),
        () = reload_on_rekey(&peers, &overlay) => Ok(()),
        () = finish_then_wait(still_retiring, &state, &overlay, &peers, &public_key) => Ok(()),
        () = tunnel => Ok(()),
        signal = shutdown_signal() => signal,
        outcome = launchd_agent_outcome(watch) => outcome,
        // Its state directory removed: nothing is served from here anymore, and the key lock it
        // holds keeps acpmux's hub carrier off (`state_dir_watch.rs`).
        () = state_dir_watch::removed(state.dir().to_path_buf(), state_dir_watch::EVERY) => {
            eprintln!(
                "cmux link: its state directory {} was removed; stopping, which frees this \
                 machine's WireGuard key lock",
                state.dir().display()
            );
            Ok(())
        }
    };
    registration::remove_if_owned(&state.registration_dir(), pid);
    let _ = std::fs::remove_file(&socket_path);
    result
}

/// The end of an adoption's retirement (`key_adoption::finish_retiring`), then nothing.
async fn finish_then_wait(
    retiring: bool,
    state: &LinkState,
    overlay: &MeshOverlay,
    peers: &Peers,
    node_public: &[u8; 32],
) {
    if retiring {
        key_adoption::finish_retiring(state, overlay, peers, node_public, key_adoption::RETRY)
            .await;
    }
    std::future::pending::<()>().await;
}

/// A paired peer's link named its new key (`inbound.rs`): the pairing file
/// changed, so the overlay takes the new key.
async fn reload_on_rekey(peers: &Peers, overlay: &MeshOverlay) {
    loop {
        peers.rekeyed().await;
        if let Err(error) = peers.reload(overlay).await {
            eprintln!("cmux link: reload after a paired peer's rekey failed: {error}");
        }
    }
}

/// Bind the local socket at mode 0600 in a 0700 directory, replacing a
/// stale socket but never a live one.
fn bind_local(path: &Path) -> anyhow::Result<tokio::net::UnixListener> {
    use std::os::unix::fs::PermissionsExt;
    if let Some(parent) = path.parent() {
        // Never bind in a folder another user or a symlink put there.
        state::ensure_socket_dir(parent)?;
    }
    if path.exists() {
        if std::os::unix::net::UnixStream::connect(path).is_ok() {
            return Err(anyhow!("a cmux link already listens on {}", path.display()));
        }
        std::fs::remove_file(path)?;
    }
    cmux_unix_socket::check_path(path)?;
    let listener = tokio::net::UnixListener::bind(path)?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    Ok(listener)
}

/// This serve's launchd agent watch (`launchd_refresh.rs`), opened first thing in
/// `run_serve`.
#[cfg(target_os = "macos")]
type AgentWatch = crate::launchd_refresh::Agent;
#[cfg(not(target_os = "macos"))]
type AgentWatch = std::convert::Infallible;

/// When launchd runs this serve as `com.cmuxterm.link` (`watch`): resolves
/// once an update replaced its binary (an error, so launchd starts the new
/// one) or its app was deleted (the agent booted itself out and removed its
/// plist). Never resolves otherwise.
async fn launchd_agent_outcome(watch: Option<AgentWatch>) -> anyhow::Result<()> {
    #[cfg(target_os = "macos")]
    if let Some(agent) = watch {
        // A thread of its own: a blocking task would hold the runtime's shutdown.
        let (sender, receiver) = tokio::sync::oneshot::channel();
        std::thread::spawn(move || {
            let _ = sender.send(agent.wait());
        });
        return match receiver.await {
            Ok(crate::launchd_refresh::Outcome::Replaced) => {
                Err(anyhow!("an update replaced this cmux; launchd starts the new build"))
            }
            Ok(crate::launchd_refresh::Outcome::Removed) => Ok(()),
            Err(_) => std::future::pending().await,
        };
    }
    #[cfg(not(target_os = "macos"))]
    let _ = watch;
    std::future::pending().await
}

async fn shutdown_signal() -> anyhow::Result<()> {
    let mut terminate = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    tokio::select! {
        _ = terminate.recv() => Ok(()),
        interrupted = tokio::signal::ctrl_c() => interrupted.map_err(anyhow::Error::from),
    }
}

/// The launchd agent's `serve` arguments. The key lock directory is resolved
/// here, in the app's process: launchd starts `serve` without the app's
/// environment (`key_lock.rs`).
#[cfg(any(test, target_os = "macos"))]
fn agent_arguments(state: &LinkState, flags: &Flags) -> Vec<String> {
    let mut arguments = vec![
        "link".to_string(),
        "serve".to_string(),
        "--state-dir".to_string(),
        state.dir().to_string_lossy().into_owned(),
        key_lock::FLAG.to_string(),
        key_lock::lock_dir(state).to_string_lossy().into_owned(),
    ];
    if let Some(session) = flags.get("--session-socket") {
        arguments.extend(["--session-socket".to_string(), session.clone()]);
    }
    arguments
}

#[cfg(target_os = "macos")]
fn run_install_agent(flags: &Flags) -> anyhow::Result<()> {
    let state = state(flags)?;
    state.config().context("run `cmux link init --install ID` first")?;
    key_lock::record_home(&state)?;
    let arguments = agent_arguments(&state, flags);
    let program = std::env::current_exe()?;
    let path = launchd::install(&program, &arguments)?;
    print_json(&json!({"ok": true, "plist": path, "label": launchd::LABEL}));
    Ok(())
}
