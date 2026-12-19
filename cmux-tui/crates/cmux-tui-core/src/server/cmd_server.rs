//! Server and client command handlers: ping, server stats,
//! daemon shutdown, config reload, client info, focus reports, client list,
//! pairing responses, machine usage and listening ports, and window titles.
//! Each function is one `Command` arm of `handle_command_with_cancellation`.
//! `identify` is built in the cmux-tui binary crate (identify_reply.rs).

#[path = "api_describe.rs"]
pub(super) mod api_describe;
#[path = "api_list.rs"]
pub(super) mod api_list;
#[path = "describe_api.rs"]
pub(super) mod describe_api;

use super::Command;

pub(super) fn api_command(command: &Command) -> Option<anyhow::Result<Value>> {
    match command {
        Command::DescribeApi => Some(describe_api::describe_api()),
        Command::ApiDescribe { method } => Some(api_describe::api_describe(method)),
        Command::ApiList => Some(api_list::api_list()),
        Command::ApiLlms => Some(api_list::api_llms()),
        _ => None,
    }
}

use crate::panic_free::JsonFields;

use super::PROTOCOL_VERSION;
use super::daemon_build::{stamped_build_commit, stamped_build_time, stamped_ghostty_commit};
use crate::platform;

use super::ClientIdentityWire;
use super::machine_usage_json;
use super::origin_gate;
use super::server_stats;
use crate::Mux;
use crate::MuxEvent;
use crate::PaneId;
use crate::mux::DaemonHandoffRequest;
#[cfg(unix)]
use crate::server::phone_carrier::MuxPhoneCarrierExt;
use serde_json::Value;
use serde_json::json;
use std::sync::Arc;

pub(super) fn server_stats(
    mux: &Arc<Mux>,
    client: u64,
    include: Option<Vec<String>>,
) -> anyhow::Result<Value> {
    if !mux.control_clients().is_unix(client) {
        anyhow::bail!("server stats requires a trusted local connection");
    }
    Ok(serde_json::to_value(server_stats::server_stats(mux, include.as_deref()))?)
}

pub(super) fn process_census(mux: &Arc<Mux>, client: u64) -> anyhow::Result<Value> {
    if !mux.control_clients().is_unix(client) {
        anyhow::bail!("process census requires a trusted local connection");
    }
    #[cfg(any(unix, windows))]
    {
        let view = mux.process_census_view();
        let state_root = view
            .as_ref()
            .and_then(|view| view.record_root.parent().map(std::path::Path::to_path_buf))
            .ok_or_else(|| anyhow::anyhow!("this session keeps no terminal host records"))?;
        Ok(serde_json::to_value(crate::mux::process_census::census(&state_root, view.as_ref()))?)
    }
    #[cfg(not(any(unix, windows)))]
    anyhow::bail!("process census is not available on this platform")
}

/// `identify` while the owner restores its session (server/restoring.rs):
/// no session exists yet, so the fields that name one are empty
/// (`registry_id`, `generation`) or zero (the revisions), and
/// `lifecycle_ready` is false. Every field the reply always has is there, and
/// `restore` says what the restore does now (`crate::restore_progress`).
/// Only a client that asks gets it (`restore_progress: true`).
pub(super) fn restoring_identify(session: &str, revisions: bool) -> Value {
    let (build_id, cli_path) = super::daemon_build::identify_build_fields();
    let mut identity = json!({
        "app": "cmux-tui",
        "version": crate::release::distribution_version(),
        "build_commit": stamped_build_commit(),
        "build_id": build_id,
        "cli_path": cli_path,
        "ghostty_commit": stamped_ghostty_commit(),
        "protocol": PROTOCOL_VERSION,
        "capabilities": super::capabilities::always_identified(),
        "session": session,
        "pid": std::process::id(),
        "machine_name": crate::machine_name::machine_name(),
        "registry_id": "",
        "generation": "",
        "workspace_revision": 0,
        "terminal_revision": 0,
        "daemon_handoff": 1,
        "lifecycle_ready": false,
        "launch_snapshot_path": null,
    });
    if revisions {
        insert_revision_fields(&mut identity);
    }
    identity.insert("restore", crate::restore_progress::RestoreProgress::global().to_json());
    identity
}

/// The fields `identify {revisions: true}` adds; none needs the session.
fn insert_revision_fields(identity: &mut Value) {
    // NEXT Cloud daemons are long-lived across app launches.  Include the
    // backend origin they were started with so a later client can detect a
    // staging/prod switch before it attaches to the old daemon.  Classic
    // daemons intentionally omit this field and keep their existing behavior.
    if std::env::var("CMUX_NEXT_CLOUD_RUNTIME").as_deref() == Ok("1")
        && let Some(backend) = std::env::var_os("CMUX_NEXT_CLOUD_BACKEND")
            .or_else(|| std::env::var_os("CMUX_NEXT_CLOUD_ENV"))
            .and_then(|value| value.into_string().ok())
            .filter(|value| !value.trim().is_empty())
    {
        identity.insert("cloud_backend", json!(backend));
    }
    let (current, base) = super::api_revision_wire::identify_fields();
    let channel = crate::release::InstallChannel::current();
    identity.insert("api_revision", json!(current));
    identity.insert("min_api_revision", json!(base));
    // The oldest client protocol served: a client below it updates itself.
    identity
        .insert("min_protocol", json!(super::identify_reply::parts::MIN_CLIENT_PROTOCOL_VERSION));
    let (version, oldest) = super::api_revision_wire::identify_versions();
    identity.insert("api_version", json!(version));
    identity.insert("min_api_version", json!(oldest));
    identity.insert("crate_version", json!(env!("CARGO_PKG_VERSION")));
    // How this daemon was installed and how to update it, for a client's refusal text.
    identity.insert("install", json!(channel.as_str()));
    identity.insert("update_command", json!(channel.update_command()));
    // The source commit's time, so a client that updates this machine
    // never moves it back to an older build (`link machine update --if-older`).
    identity.insert("build_time", json!(stamped_build_time()));
}

#[allow(clippy::too_many_arguments)]
pub(super) fn shutdown_daemon(
    mux: &Arc<Mux>,
    client: u64,
    pid: u32,
    generation: String,
    force: bool,
    end_terminals: bool,
    keep_layout: bool,
    restart: Option<bool>,
    if_idle: bool,
    hand_listener_to: Option<std::path::PathBuf>,
) -> anyhow::Result<Value> {
    anyhow::ensure!(
        end_terminals || !keep_layout,
        "bad request: keep_layout requires end_terminals"
    );
    // Where to send the listening socket once the handoff commits
    // (`takeover.rs`); a stop or an older caller leaves it unset. Set before
    // the reservation: a first request never meets the reservation first.
    #[cfg(unix)]
    super::takeover::trace::mark("request");
    #[cfg(unix)]
    let reserved =
        super::takeover::reserve(mux, client, hand_listener_to.filter(|_| !end_terminals));
    #[cfg(not(unix))]
    let _ = hand_listener_to;
    #[cfg(unix)]
    super::takeover::trace::mark("reserved");
    let actual_identity = match mux
        .begin_daemon_handoff(client, DaemonHandoffRequest::fenced(pid, generation, force))
    {
        Ok(identity) => identity,
        Err(error) => {
            #[cfg(unix)]
            if reserved {
                super::takeover::cancelled(mux);
            }
            return Err(error);
        }
    };
    // The reservation refuses every new client from here on, so what the
    // check sees stays true until the stop (stop_if_idle.rs).
    if if_idle && let Err(busy) = super::stop_if_idle::check(mux, client) {
        mux.cancel_daemon_handoff(client);
        return Err(busy);
    }
    mux.control_clients().set_daemon_handoff_restart(client, restart);
    #[cfg(unix)]
    super::takeover::trace::mark("begun");
    // The fenced handoff reservation is held, so no second shutdown
    // can start while the hosts end. A failure releases it and keeps
    // this daemon serving.
    let ended_terminals = if end_terminals {
        let ended = if keep_layout {
            mux.end_all_terminals_keeping_layout()
        } else {
            mux.end_all_terminals()
        };
        match ended {
            Ok(ended) => Some(ended.len()),
            Err(error) => {
                mux.cancel_daemon_handoff(client);
                return Err(error);
            }
        }
    } else {
        None
    };
    Ok(json!({
        "accepted": true,
        "pid": actual_identity.pid,
        "generation": actual_identity.generation,
        "ended_terminals": ended_terminals,
        // A stop that ended every terminal leaves nothing to resume: the
        // stopping client removes the terminal and resume state in this
        // directory once the owner released it; the other stores stay.
        "session_dir": (end_terminals && !keep_layout)
            .then(|| mux.session_state_directory())
            .flatten()
            .and_then(|dir| dir.to_str().map(str::to_owned)),
    }))
}

pub(super) fn ping() -> anyhow::Result<Value> {
    Ok(json!({
        "ok": true,
        "version": env!("CARGO_PKG_VERSION"),
        "build_commit": stamped_build_commit(),
        "ghostty_commit": stamped_ghostty_commit(),
        "protocol": PROTOCOL_VERSION,
    }))
}

#[allow(clippy::too_many_arguments)]
pub(super) fn set_client_info(
    mux: &Arc<Mux>,
    client: u64,
    name: Option<String>,
    kind: Option<String>,
    capabilities: Option<Vec<String>>,
    user_id: Option<String>,
    display_name: Option<String>,
    device_kind: Option<String>,
    device_name: Option<String>,
    device_id: Option<String>,
    api_revision: Option<u32>,
    api_version: Option<String>,
    version: Option<String>,
    install: Option<String>,
    remote: bool,
) -> anyhow::Result<Value> {
    // A dated pin names a revision; the reply says which
    // version serves it. Only a pinning client gets the extra reply fields.
    let mut reply = json!({});
    let mut api_revision = api_revision;
    if let Some(pin) = api_version.as_deref() {
        let resolved = match super::api_revision_wire::compat().schema().resolve_version(pin) {
            Ok(resolved) => resolved,
            Err(error @ cmux_api_compat::CompatError::UnsupportedVersion { .. }) => {
                anyhow::bail!(
                    "{}",
                    super::api_revision_wire::too_old_text(
                        &error.to_string(),
                        version.as_deref(),
                        install.as_deref()
                    )
                )
            }
            Err(error) => anyhow::bail!("{error}"),
        };
        if let Some(revision) = api_revision
            && revision != resolved.revision
        {
            anyhow::bail!(
                "api_revision {revision} and api_version {pin} (revision {}) disagree; send one",
                resolved.revision
            );
        }
        api_revision = Some(resolved.revision);
        reply = json!({"api_version": resolved.served, "api_revision": resolved.revision});
    }
    // Refuse an unsupported revision before changing anything else; the
    // refusal names the client's own update command.
    if let Some(revision) = api_revision {
        mux.control_clients().set_api_revision(client, revision).map_err(|error| {
            anyhow::anyhow!(
                "{}",
                super::api_revision_wire::too_old_text(
                    &error.to_string(),
                    version.as_deref(),
                    install.as_deref()
                )
            )
        })?;
    }
    let identity =
        ClientIdentityWire { user_id, display_name, device_kind, device_name, device_id };
    let identity_changed = !identity.is_empty();
    let (name, kind) =
        mux.control_clients().set_info_with_remote(client, name, kind, capabilities, remote)?;
    if identity_changed {
        mux.control_clients().set_sizing_identity(client, identity);
    }
    // A paired phone's daemon lane (the mobile host's mark): the phone it serves, kept from now,
    // and said back, so the mobile host knows this daemon serves the lane (an older one drops the
    // capability, and its links would be its own: the mobile host then refuses the agent verbs).
    mux.control_clients().note_phone_lane(client);
    if let Some(phone) = mux.control_clients().phone_lane_device(client) {
        reply.insert("phone_lane", json!(phone));
    }
    // A phone's carrier channel (`cloud-mobile-chat-v1` on a unix connection, phone_carrier.rs)
    // is a remote device whether or not it says `remote`: incognito workspaces stay off it
    // (incognito_remote.rs). Both marks are sticky, and this one is made before the
    // declaration's reply, so nothing after it sees an incognito workspace.
    #[cfg(unix)]
    let phone = mux.phone_carrier_client(client);
    #[cfg(not(unix))]
    let phone = false;
    if remote || phone {
        mux.control_clients().mark_remote_device(client);
    }
    // The acpmux this daemon runs the agent verbs on (`AcpmuxSocket::of_client`), or `null` without
    // one, for the mobile host's probe before it marks a phone's Chief lane (only when that is the
    // app's acpmux, which holds the phone's record; a daemon that says nothing is older than the
    // lane). A path in the person's home: said only to a local connection that is no remote
    // device's and no phone's lane.
    // Agent sessions are unix-only (`agent_session_attach`): a Windows daemon says nothing.
    #[cfg(unix)]
    {
        let local = !(remote || phone || super::incognito_remote::is_remote_device(mux, client))
            && mux.control_clients().is_unix(client);
        if local && mux.control_clients().phone_lane_device(client).is_none() {
            reply.insert("acpmux_socket", json!(mux.control_clients().agent_sessions.socket()));
        }
    }
    mux.refresh_terminal_client_identity(client);
    mux.emit(MuxEvent::ClientChanged { client, name, kind });
    Ok(reply)
}

pub(super) fn list_clients(mux: &Arc<Mux>, client: u64) -> anyhow::Result<Value> {
    Ok(mux.control_clients_json(client))
}

pub(super) fn machine_usage(mux: &Arc<Mux>) -> anyhow::Result<Value> {
    Ok(machine_usage_json(mux.machine_usage().as_ref()))
}

pub(super) fn machine_listening_tcp() -> anyhow::Result<Value> {
    machine_listening_tcp_json()
}

pub(super) fn pairing_response(
    mux: &Arc<Mux>,
    client: u64,
    request: u64,
    approve: bool,
) -> anyhow::Result<Value> {
    if !mux.control_clients().is_unix(client) {
        anyhow::bail!("pairing decisions require a trusted local connection");
    } else if approve && !origin_gate::may_approve_pairing(mux, client) {
        anyhow::bail!(origin_gate::PAIRING_APPROVAL_NEEDS_HUMAN);
    }
    if !mux.respond_pairing(request, approve) {
        anyhow::bail!("unknown or expired pairing request {request}");
    }
    Ok(json!({}))
}

pub(super) fn reload_config(mux: &Arc<Mux>) -> anyhow::Result<Value> {
    mux.request_config_reload()?;
    Ok(json!({
        "reloaded": true,
        "path": platform::config_path().map(|path| path.display().to_string()),
    }))
}

pub(super) fn set_window_title(mux: &Arc<Mux>, title: String) -> anyhow::Result<Value> {
    mux.emit(MuxEvent::WindowTitleRequested(title));
    Ok(json!({}))
}

pub(super) fn clear_window_title(mux: &Arc<Mux>) -> anyhow::Result<Value> {
    mux.emit(MuxEvent::WindowTitleRequested(String::new()));
    Ok(json!({}))
}

pub(super) fn report_focus(
    mux: &Arc<Mux>,
    client_id: String,
    pane: PaneId,
    tab: Option<usize>,
) -> anyhow::Result<Value> {
    validate_client_focus_id(&client_id)?;
    if !mux.with_state(|state| state.panes.contains_key(&pane)) {
        anyhow::bail!("unknown pane {pane}");
    }
    // A report only writes memory (the session's last reported focus
    // and this client's own record). It never moves the live shared
    // focus, so other attached clients stay where they are.
    mux.record_session_focus(pane, tab);
    mux.remember_client_focus(client_id, pane, tab);
    Ok(json!({}))
}

pub(super) fn client_focus(mux: &Arc<Mux>, client_id: String) -> anyhow::Result<Value> {
    validate_client_focus_id(&client_id)?;
    Ok(match mux.client_focus(&client_id).or_else(|| mux.session_focus()) {
        Some((pane, tab)) => json!({"pane": pane, "tab": tab}),
        None => json!({"pane": null, "tab": null}),
    })
}

fn validate_client_focus_id(client_id: &str) -> anyhow::Result<()> {
    if client_id.is_empty()
        || client_id.len() > 128
        || !client_id.bytes().all(|byte| byte.is_ascii_graphic())
    {
        anyhow::bail!("bad request: invalid client_id");
    }
    Ok(())
}

/// The host's TCP listeners as `ss -H -ltnp` rows (`{"stdout": rows}`).
///
/// Linux runs `ss`/`netstat`. macOS reads this user's listeners natively
/// (libproc) and other users' from `netstat -an -p tcp`: BSD `netstat` has
/// no `-l` and prints connections in `host.port` form, so the old
/// `netstat -ltn` there listed no listener at all. Other BSDs filter
/// `netstat -an -p tcp` to its LISTEN rows.
pub(super) fn machine_listening_tcp_json() -> anyhow::Result<Value> {
    #[cfg(not(unix))]
    {
        anyhow::bail!("machine listening TCP inventory is not supported on this platform");
    }
    #[cfg(target_os = "macos")]
    {
        Ok(json!({ "stdout": macos_listening_tcp_rows()? }))
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        use anyhow::Context as _;
        const MAX_LISTING_BYTES: usize = 512 * 1024;
        // The Cloud daemon runs as cmux while containerd runs as root. Use the
        // guest's existing noninteractive sudo permission for this fixed read-only
        // inventory when available; otherwise preserve the unprivileged inventory.
        #[cfg(target_os = "linux")]
        let candidates: &[(&str, &[&str])] = &[
            ("sudo", &["-n", "ss", "-H", "-ltnp"]),
            ("sudo", &["-n", "netstat", "-ltnp"]),
            ("ss", &["-H", "-ltnp"]),
            ("netstat", &["-ltnp"]),
        ];
        // BSD netstat: -p means protocol and there is no -l (LISTEN rows
        // are kept below).
        #[cfg(not(target_os = "linux"))]
        let candidates: &[(&str, &[&str])] =
            &[("ss", &["-H", "-ltnp"]), ("netstat", &["-an", "-p", "tcp"])];
        let mut failures = Vec::new();
        for &(program, arguments) in candidates {
            let output = match cmux_process::Command::new(program).args(arguments).output() {
                Ok(output) => output,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
                Err(error) => {
                    failures.push(format!("{program}: {error}"));
                    continue;
                }
            };
            if !output.status.success() {
                failures.push(format!("{program}: exited with {}", output.status));
                continue;
            }
            if output.stdout.len() > MAX_LISTING_BYTES {
                anyhow::bail!("machine listening TCP inventory exceeded {MAX_LISTING_BYTES} bytes");
            }
            let stdout = String::from_utf8(output.stdout)
                .context("machine listening TCP inventory was not UTF-8")?;
            #[cfg(not(target_os = "linux"))]
            let stdout = if program == "netstat" {
                stdout
                    .lines()
                    .filter(|line| line.split_whitespace().any(|field| field == "LISTEN"))
                    .map(|line| format!("{line}\n"))
                    .collect()
            } else {
                stdout
            };
            return Ok(json!({ "stdout": stdout }));
        }
        let detail = if failures.is_empty() {
            "neither ss nor netstat is installed".to_string()
        } else {
            failures.join("; ")
        };
        anyhow::bail!("machine listening TCP inventory failed: {detail}");
    }
}

/// macOS listeners as `ss -H -ltnp` rows. This user's listeners and their
/// processes come from libproc (no subprocess; what `lsof -iTCP
/// -sTCP:LISTEN` shows this user). Other users' listeners (sshd, screen
/// sharing) are invisible to libproc and, without netstat's entitlement, to
/// the kernel's pcb tables, so `netstat -an -p tcp` adds the LISTEN ports
/// libproc did not find, without a process. Neither source readable is an
/// error.
#[cfg(target_os = "macos")]
fn macos_listening_tcp_rows() -> anyhow::Result<String> {
    // SAFETY: getuid has no preconditions and cannot fail.
    let uid = unsafe { libc::getuid() };
    let own = cmux_tcp_listeners::own_listeners(uid);
    let mut table = cmux_tcp_listeners::system_listeners().unwrap_or_default();
    let netstat = cmux_process::Command::new("/usr/sbin/netstat")
        .args(["-an", "-p", "tcp"])
        .output()
        .ok()
        .filter(|output| output.status.success())
        .map(|output| String::from_utf8_lossy(&output.stdout).into_owned());
    if own.is_none() && netstat.is_none() {
        anyhow::bail!(
            "machine listening TCP inventory failed: neither libproc nor netstat -an -p tcp was readable"
        );
    }
    let own = own.unwrap_or_default();
    if let Some(netstat) = netstat {
        // netstat shortens long IPv6 addresses: a port libproc found keeps
        // libproc's exact row.
        let known: std::collections::HashSet<u16> =
            own.iter().map(|o| o.listener.port).chain(table.iter().map(|l| l.port)).collect();
        table.extend(
            cmux_tcp_listeners::bsd_netstat_listeners(&netstat)
                .into_iter()
                .filter(|listener| !known.contains(&listener.port)),
        );
    }
    let mut names = std::collections::HashMap::new();
    let holders: Vec<(cmux_tcp_listeners::Listener, cmux_tcp_listeners::Holder)> = own
        .into_iter()
        .map(|own| {
            let command = names
                .entry(own.pid)
                .or_insert_with(|| cmux_tcp_listeners::process_name(own.pid))
                .clone()
                .unwrap_or_else(|| "?".to_string());
            (own.listener, cmux_tcp_listeners::Holder { command, pid: own.pid, fd: own.fd })
        })
        .collect();
    Ok(cmux_tcp_listeners::ss_rows(&table, &holders))
}
