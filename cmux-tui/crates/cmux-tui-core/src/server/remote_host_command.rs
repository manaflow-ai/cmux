//! cmux Remote's daemon commands (`remote-host-v1`; docs/cmux-remote.md):
//!
//! - `remote-host-status`: the host's state (never starts it). Any local
//!   Unix connection; the device list only for the verified app.
//! - `remote-host-call {method, params}`: one host request (`status`,
//!   `refresh`, `request`, `open_settings`, `restart`, `screen.share`,
//!   `screen.access`, `screen.stop_session`, `computer_use.session`,
//!   `computer_use.iphone_mirroring`, `computer_use.iphone_bluetooth` (the
//!   verified app only; iPhone Mirroring and Bluetooth go to the daemon's own
//!   Computer Use worker where it runs one, as `computer_use.session` does),
//!   `computer_use.preview`: where a live preview card sits and whether it
//!   shows, kept by the daemon and never sent to the host;
//!   `restart {worker: computer-use}` restarts the daemon's own Computer Use
//!   worker where it runs one, `computer_use_host.rs`). Any
//!   local Unix connection may read, refresh, request a grant (macOS still
//!   asks the person), restart a worker, and lower access (sharing off, a
//!   viewer to None or Ask from more, a session stopped, an agent's Computer
//!   Use stopped, its cursor spotlit). Raising (sharing on, a viewer to Ask
//!   from None, View or Full, an agent's Computer Use resumed) needs the
//!   verified app: an agent in a terminal never grants a device access to
//!   this Mac, nor lets a stopped agent act again. Four methods are the
//!   daemon's own, never the host's (`remote_host/agent_share.rs`):
//!   `agent.ticket` (an agent asks for a single-use ticket for one share or
//!   unshare), `agent.redeem`, `agent.applied` and `agent.person` (the verified
//!   app only): with
//!   the account's "My agents can turn screen sharing and control on my
//!   machines" on, the app makes the agent's change with no dialog; the
//!   permission itself is never a ticket.
//! - `remote-host-config {computer_use, screen_sharing, headless,
//!   app_permissions}`: the person's switches, and the app's own Screen
//!   Recording and Accessibility (memory only, shown as status `app`), from
//!   the verified app.
//! - `remote-host-app`: the app socket's credentials for the verified app's
//!   own process (the host admits that process only).

use serde_json::{Value, json};

use super::{ClientTransport, Mux};
use crate::remote_host::agent_share;
use crate::request_origin::{HelloRole, RequestOrigin};

const ORIGIN_FORBIDDEN: &str = "origin.forbidden";
const UNAVAILABLE: &str = "remote_host_unavailable";

#[derive(Debug)]
pub(super) struct RemoteRefused {
    code: &'static str,
    message: String,
}

impl std::fmt::Display for RemoteRefused {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl std::error::Error for RemoteRefused {}

pub(super) fn error_code(error: &anyhow::Error) -> Option<String> {
    error.downcast_ref::<RemoteRefused>().map(|refused| refused.code.to_string())
}

/// Who is asking: a local Unix connection, and whether it is the verified app.
pub(super) struct Caller {
    pub(super) verified_app: bool,
    peer_pid: Option<u32>,
    peer_token: Option<cmux_link::app_caller::PeerToken>,
}

impl Caller {
    /// The agent-share module's view: the verified app, or an agent of this OS user on this Mac.
    fn agent_kind(&self) -> agent_share::Caller {
        if self.verified_app {
            agent_share::Caller::App
        } else {
            agent_share::Caller::LocalAgent { pid: self.peer_pid }
        }
    }
}

/// Whether a connection may use cmux Remote at all, and whether it is the verified app: a local
/// Unix connection (this OS user on this Mac) that is not a page. A remote link or a WebSocket
/// (another device, a browser) and a page never are, whatever they claim.
fn admit(unix: bool, origin: RequestOrigin, verified_app: bool) -> Result<bool, RemoteRefused> {
    if !unix {
        return Err(forbidden("needs a local Unix socket connection"));
    }
    if origin == RequestOrigin::Page {
        return Err(forbidden("is not available to pages"));
    }
    Ok(verified_app)
}

pub(super) fn caller(mux: &Mux, client: u64) -> Result<Caller, RemoteRefused> {
    let state =
        mux.control_clients().state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let record = state
        .clients
        .get(&client)
        .ok_or_else(|| forbidden("needs a registered local connection"))?;
    let verified_app = admit(
        matches!(record.transport, ClientTransport::Unix),
        record.origin.derive(),
        record.origin.role == HelloRole::Main && record.origin.verified_app,
    )?;
    // `token:<pid>.<pidversion>`
    let peer_pid = record
        .origin
        .peer_key
        .as_deref()
        .and_then(|key| key.strip_prefix("token:"))
        .and_then(|rest| rest.split('.').next())
        .and_then(|pid| pid.parse().ok());
    Ok(Caller { verified_app, peer_pid, peer_token: record.origin.peer_token })
}

fn forbidden(reason: &str) -> RemoteRefused {
    RemoteRefused { code: ORIGIN_FORBIDDEN, message: format!("cmux Remote {reason}") }
}

fn unavailable(message: String) -> anyhow::Error {
    RemoteRefused { code: UNAVAILABLE, message }.into()
}

pub(super) fn status(mux: &Mux, client: u64) -> anyhow::Result<Value> {
    let caller = caller(mux, client)?;
    let mut status = mux.remote_host.status();
    // Settings reads the on-demand supervisor without starting its worker or requesting its secret.
    let computer_use = &mux.computer_use;
    if caller.verified_app
        && computer_use.configured()
        && let Some(fields) = status.as_object_mut()
    {
        fields.insert("computer_use".into(), computer_use.status());
    }
    // The sessions the menu bar may list: never one whose owner is gone (computer_use_reaper.rs).
    for pointer in ["/host/workers/computer-use/activity", "/computer_use/activity"] {
        if let Some(rows) = status.pointer_mut(pointer) {
            *rows = mux.listed_computer_use(rows);
        }
    }
    if !caller.verified_app
        && let Some(screen) = status.pointer_mut("/host/screen").and_then(Value::as_object_mut)
    {
        strip_private(screen);
    }
    // Whether an agent's share is armed to turn itself off; who and the notices are the app's.
    let mut agents = mux.remote_agents.status();
    if !caller.verified_app {
        let field = |name: &str| agents.get(name).cloned().unwrap_or(Value::Null);
        agents = json!({"active": field("active"), "off_in_s": field("off_in_s")});
    }
    if let Some(fields) = status.as_object_mut() {
        fields.insert("agent_share".into(), agents);
    }
    Ok(status)
}

/// What only the verified app reads: the person's devices, and who views this Mac or asks to
/// (the session, the pending asks, the indicator text and banner that name the viewer).
fn strip_private(screen: &mut serde_json::Map<String, Value>) {
    for key in ["devices", "session", "pending", "indicator", "banner"] {
        screen.remove(key);
    }
}

/// The access levels in order; raising is moving right.
fn rank(scope: &str) -> Option<u8> {
    ["none", "ask", "view", "full"].iter().position(|name| *name == scope).map(|index| index as u8)
}

pub(super) fn call(mux: &Mux, client: u64, method: &str, params: Value) -> anyhow::Result<Value> {
    let agents = &mux.remote_agents;
    let caller = match caller(mux, client) {
        Ok(caller) => caller,
        Err(refusal) => {
            if method.starts_with("agent.") {
                agents.refuse_caller(method, &params, refusal.code, &refusal.message);
            }
            return Err(refusal.into());
        }
    };
    let host = &mux.remote_host;
    // The account's standing permission for the owner's agents (remote_host/agent_share.rs):
    // never forwarded to the host, and never a way to turn the permission itself on.
    let agent_answer = match method {
        "agent.ticket" => Some(agents.ticket(caller.agent_kind(), &params)),
        "agent.redeem" => Some(agents.redeem(caller.agent_kind(), &params)),
        "agent.applied" => Some(agents.applied(caller.agent_kind(), &params)),
        "agent.person" => Some(agents.person(caller.agent_kind())),
        _ => None,
    };
    if let Some(answer) = agent_answer {
        return answer.map_err(|refused| {
            RemoteRefused { code: refused.code, message: refused.message }.into()
        });
    }
    match method {
        "capture.prepare" | "capture.resume" | "capture.cleanup" => {
            if !caller.verified_app || !super::origin_gate::app_process(mux, client) {
                return Err(forbidden("capture needs a verified cmux app connection").into());
            }
            let pid =
                caller.peer_pid.ok_or_else(|| forbidden("capture needs a known peer process"))?;
            let stamp = app_stamp(pid).ok_or_else(|| forbidden("the app process is gone"))?;
            return host.capture(method, params, stamp, caller.peer_token).map_err(unavailable);
        }
        "restart"
            if params.get("worker").and_then(Value::as_str) == Some("computer-use")
                && mux.computer_use.configured() =>
        {
            // This daemon runs the Computer Use worker itself (a Mac build with no cmux Remote:
            // the Screen Sharing helper's `__computer-use-worker`; Linux; Windows). cmux Remote
            // has no such worker, so the restart is the daemon's own: a new worker process that
            // reads the grants given since the old one started.
            return Ok(mux.computer_use.restart(crate::computer_use_host::ENDPOINT_WAIT));
        }
        "status" | "refresh" | "request" | "open_settings" | "restart" | "screen.stop_session" => {}
        "computer_use.session" => {
            computer_use_session(&caller, &params)?;
            // This daemon runs the Computer Use worker itself (a Mac build with no cmux Remote,
            // Linux, Windows): the person's Stop, Resume, Show Cursor and Show Window go to it.
            let own = &mux.computer_use;
            if own.configured() {
                let field = |key: &str| params.get(key).and_then(Value::as_str).unwrap_or_default();
                return own
                    .session_control(field("action"), field("session"), field("label"))
                    .map_err(|(code, message)| match code {
                        "bad_request" => RemoteRefused { code: "bad_request", message }.into(),
                        _ => unavailable(message),
                    });
            }
        }
        "computer_use.iphone_mirroring" => {
            computer_use_iphone_mirroring(&caller, &params)?;
            // This daemon runs the Computer Use worker itself (a Mac build with no cmux Remote:
            // the Screen Sharing helper's `__computer-use-worker`): it serves the request.
            if let Some(answer) = own_iphone_mirroring(&mux.computer_use, params.clone()) {
                return answer;
            }
        }
        "computer_use.iphone_bluetooth" => {
            computer_use_iphone_bluetooth(&caller, &params)?;
            // A Mac build with no cmux Remote: the daemon's own worker (the Screen Sharing
            // helper's) is the Bluetooth keyboard and pointer.
            if let Some(answer) = own_iphone_bluetooth(&mux.computer_use, params.clone()) {
                return answer;
            }
        }
        // The preview card's place lives in the daemon: it never reaches the host.
        "computer_use.preview" => {
            let event = host
                .preview_place(&params)
                .map_err(|message| RemoteRefused { code: "bad_request", message })?;
            let sent = event.is_some();
            if let Some(event) = event {
                mux.emit(crate::MuxEvent::ComputerUsePreview(std::sync::Arc::new(event)));
            }
            return Ok(json!({"ok": true, "sent": sent}));
        }
        "screen.share" => {
            let on = params.get("on").and_then(Value::as_bool).ok_or_else(|| RemoteRefused {
                code: "bad_request",
                message: "screen.share needs on: true or false".into(),
            })?;
            if on && !caller.verified_app {
                return Err(forbidden(
                    "Share This Mac on needs the cmux app (palette or Settings)",
                )
                .into());
            }
            if !on {
                // Sharing goes off: nothing is left for an agent's share to turn off later.
                agents.sharing_off();
            }
        }
        "screen.access" => {
            let device = params.get("device").and_then(Value::as_str).unwrap_or_default();
            let wanted =
                params.get("scope").and_then(Value::as_str).and_then(rank).ok_or_else(|| {
                    RemoteRefused {
                        code: "bad_request",
                        message: "screen.access needs device and scope (none, ask, view, full)"
                            .into(),
                    }
                })?;
            if !caller.verified_app {
                // The worker and the hub refuse a raise too; this is the daemon's own first check.
                let current = host
                    .status()
                    .pointer("/host/screen/devices")
                    .and_then(Value::as_array)
                    .and_then(|devices| devices.iter().find(|entry| entry["id"] == device))
                    .and_then(|entry| entry["access"].as_str())
                    .and_then(rank);
                if current.is_none_or(|current| wanted > current) {
                    return Err(forbidden(
                        "raising a device's access needs the cmux app (palette or Settings)",
                    )
                    .into());
                }
            }
        }
        _ => {
            return Err(RemoteRefused {
                code: "bad_request",
                message: format!("unknown cmux Remote method {method}"),
            }
            .into());
        }
    }
    let mut answer = host.call(method, params).map_err(unavailable)?;
    // The device list is the verified app's only, whichever command reads it.
    if !caller.verified_app
        && let Some(screen) = answer.get_mut("screen").and_then(Value::as_object_mut)
    {
        strip_private(screen);
    }
    Ok(answer)
}

/// `computer_use.session {action, session, label?}`: the person's Stop for one
/// agent's Computer Use (the cmux menu bar), its Resume, Show Cursor
/// (`spotlight`) and Show Window (`raise_window`). Stop and spotlight only
/// lower or show, so any local connection may ask; Resume lets an agent act
/// again, and Show Window brings an app to the front (it takes the person's
/// focus, which only the person asks for), so both need the verified app.
fn computer_use_session(caller: &Caller, params: &Value) -> Result<(), RemoteRefused> {
    let action = params.get("action").and_then(Value::as_str).unwrap_or_default();
    let session = params.get("session").and_then(Value::as_str).unwrap_or_default();
    if session.is_empty() || session.len() > 256 {
        return Err(RemoteRefused {
            code: "bad_request",
            message: "computer_use.session needs a session".into(),
        });
    }
    match action {
        "stop" | "spotlight" => Ok(()),
        "resume" if caller.verified_app => Ok(()),
        "resume" => Err(forbidden(
            "resuming an agent's Computer Use needs the cmux app (its menu bar Resume)",
        )),
        "raise_window" if caller.verified_app => Ok(()),
        "raise_window" => Err(forbidden(
            "showing an agent's window needs the cmux app (its menu bar Show Window)",
        )),
        _ => Err(RemoteRefused {
            code: "bad_request",
            message: "computer_use.session action is stop, resume, spotlight or raise_window"
                .into(),
        }),
    }
}

/// `computer_use.iphone_mirroring {op, ...}`: iPhone Use's mirroring driver, run by the
/// Computer Use worker under the grants it already holds (it captures the iPhone Mirroring
/// window, posts input to it and may write a screenshot file). It drives a real phone and
/// writes files, so only the verified app asks; the app applies iPhone Use's own policy first.
fn computer_use_iphone_mirroring(caller: &Caller, params: &Value) -> Result<(), RemoteRefused> {
    let op = params.get("op").and_then(Value::as_str).unwrap_or_default();
    if !matches!(op, "window" | "screenshot" | "perform" | "launch") {
        return Err(RemoteRefused {
            code: "bad_request",
            message: "computer_use.iphone_mirroring op is window, screenshot, perform or launch"
                .into(),
        });
    }
    if !caller.verified_app {
        return Err(forbidden("drives iPhone Mirroring for the cmux app only"));
    }
    Ok(())
}

/// `computer_use.iphone_mirroring` in the daemon's own Computer Use worker; None where this
/// daemon runs none (a build with cmux Remote, whose worker serves it). A refusal reads as cmux
/// Remote's does (`remote_host_unavailable`, "<code>: <message>"), so the app's driver parses
/// both the same way.
fn own_iphone_mirroring(
    own: &crate::computer_use_host::ComputerUseHost,
    params: Value,
) -> Option<anyhow::Result<Value>> {
    if !own.configured() {
        return None;
    }
    Some(
        own.iphone_mirroring(params, crate::computer_use_host::IPHONE_MIRRORING_WAIT)
            .map_err(|(code, message)| unavailable(format!("{code}: {message}"))),
    )
}

/// `computer_use.iphone_bluetooth` in the daemon's own Computer Use worker; None where this
/// daemon runs none (a build with cmux Remote, whose worker serves it). A refusal reads as cmux
/// Remote's does ("<code>: <message>"), which the app's driver parses (BluetoothHostError).
fn own_iphone_bluetooth(
    own: &crate::computer_use_host::ComputerUseHost,
    params: Value,
) -> Option<anyhow::Result<Value>> {
    if !own.configured() {
        return None;
    }
    Some(
        own.iphone_bluetooth(params, crate::computer_use_host::IPHONE_BLUETOOTH_WAIT)
            .map_err(|(code, message)| unavailable(format!("{code}: {message}"))),
    )
}

/// `computer_use.iphone_bluetooth {op, ...}`: iPhone Use's bluetooth driver, whose Bluetooth
/// keyboard and pointer and screen capture device run in the Computer Use worker under the
/// grants it holds (Bluetooth, Camera), so the person is never asked twice. It types and taps
/// on a real phone and writes files, so only the verified app asks; the app applies iPhone
/// Use's own policy first.
fn computer_use_iphone_bluetooth(caller: &Caller, params: &Value) -> Result<(), RemoteRefused> {
    let op = params.get("op").and_then(Value::as_str).unwrap_or_default();
    // The capture ops are the worker's own list, so a new one (camera_status and camera_request
    // were refused here, 2026-12-22: the app never learned Camera was unanswered and never asked)
    // reaches the worker without a second edit.
    let capture = cmux_computer_use::iphone_capture::OPS;
    if !matches!(op, "start" | "connect" | "write") && !capture.contains(&op) {
        return Err(RemoteRefused {
            code: "bad_request",
            message: format!(
                "computer_use.iphone_bluetooth op is start, connect, write, {}",
                capture.join(", ")
            ),
        });
    }
    if !caller.verified_app {
        return Err(forbidden("drives an iPhone over Bluetooth for the cmux app only"));
    }
    Ok(())
}

pub(super) fn config(
    mux: &Mux,
    client: u64,
    update: Value,
    app_permissions: Option<crate::remote_host::AppPermissions>,
) -> anyhow::Result<Value> {
    if !caller(mux, client)?.verified_app {
        return Err(forbidden("switches come from the cmux app").into());
    }
    let host = &mux.remote_host;
    let reported = app_permissions.map(|permissions| host.set_app_permissions(permissions));
    // A call that carries only the app's grants never saves, starts or stops anything.
    match reported {
        Some(status) if !has_switch(&update) => Ok(status),
        _ => host.set_config(&update).map_err(unavailable),
    }
}

/// Whether a `remote-host-config` update moves any of the person's switches.
fn has_switch(update: &Value) -> bool {
    ["computer_use", "screen_sharing", "headless"]
        .iter()
        .any(|key| update.get(key).is_some_and(|value| !value.is_null()))
}

pub(super) fn app(mux: &Mux, client: u64) -> anyhow::Result<Value> {
    let caller = caller(mux, client)?;
    if !caller.verified_app {
        return Err(forbidden("app credentials need a verified cmux app connection").into());
    }
    let pid = caller.peer_pid.ok_or_else(|| forbidden("needs a known peer process"))?;
    let stamp = app_stamp(pid).ok_or_else(|| forbidden("the app process is gone"))?;
    mux.remote_host.call("app_grant", json!({ "app": stamp })).map_err(unavailable)
}

#[cfg(target_os = "macos")]
fn app_stamp(pid: u32) -> Option<Value> {
    crate::remote_host::process_stamp(pid)
        .map(|(seconds, micros)| json!({"pid": pid, "start_sec": seconds, "start_usec": micros}))
}

#[cfg(not(target_os = "macos"))]
fn app_stamp(_pid: u32) -> Option<Value> {
    None
}

#[cfg(test)]
#[path = "remote_host_command_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "remote_host_command_computer_use_session_tests.rs"]
mod computer_use_session_tests;

#[cfg(test)]
#[path = "remote_host_capture_tests.rs"]
mod capture_tests;
