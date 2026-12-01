//! The fake control plane of the attach, files and ports tests: wire ops
//! come from the vectors fake (`wire_common`, `backend/catalog/cloud-vectors.json`)
//! plus the link-test names below. It never touches a network.
//!
//! The link tests name their machines `vm_alpha01` and `vm_beta02`, which no
//! vector holds. Three names in [`FakeControlPlane::with`] serve them:
//! `vm-get` (every `cloud.machine.get` answers a running machine of that id),
//! `vm-list` (`cloud.machine.list {}` answers `vm_alpha01` running and
//! `vm_beta02` paused) and `vm-resume` (every `cloud.machine.start` answers
//! the machine running). `vm-start-not-paused` answers every start with
//! `cloud.machine.not_paused` (state running): something else, such as
//! inbound traffic, woke the machine first.

#![allow(dead_code)]

#[path = "../wire_common/mod.rs"]
pub mod wire_common;

#[allow(unused_imports)]
pub use wire_common::{WireFake, host, snap, vm};

use cmux_cloud::{
    ControlPlane, RelayError, SessionStatus, WireCall, WireError, WireReply, WireResult,
};
use serde_json::{Value, json};

pub struct FakeControlPlane {
    /// The vectors backend; its `calls` are the wire calls.
    pub wire: WireFake,
    get_any: bool,
    list_two: bool,
    start_any: bool,
    /// `vm-start-not-paused`: every `cloud.machine.start` answers
    /// `cloud.machine.not_paused`, and the machine runs from then on.
    start_not_paused: bool,
    /// `vm-get-unbound`: every `cloud.machine.get` answers a provisioning
    /// machine with no host yet.
    get_unbound: bool,
    /// `connect-info-nofs` / `connect-info-fs`: `cloud.machine.connect_info`
    /// answers a bound machine whose daemon lacks / has `fs-v1`.
    connect_info: Option<bool>,
    /// `connect-info-owner` / `connect-info-team`: the caller's `vm_kind` in
    /// every `connect_info` answer (none: a Worker that predates it).
    vm_kind: Option<&'static str>,
    /// `connect_info` answers this error code instead (access ended).
    connect_info_error: Option<&'static str>,
    /// `connect_info` never gets an answer: the host's relay to Cloud failed.
    connect_info_unreachable: bool,
    connect_info_action: Option<Box<dyn FnOnce() + Send>>,
    /// The current host-reported team identity for auth status tests.
    session_team: Option<String>,
    session_unavailable: bool,
    session_action: Option<Box<dyn FnOnce() + Send>>,
    /// Machines `vm-resume` started.
    started: Vec<String>,
    /// The machines whose carrier socket was asked for, in order.
    pub carrier_asks: Vec<String>,
    /// The app refuses the carrier ask with this `(code, message)`.
    carrier_refusal: Option<(&'static str, &'static str)>,
    /// Fault `http` (design remote-cloud-durability, F11): the next
    /// `cloud.machine.start` calls answer these refusals, in order, before
    /// the machine starts.
    start_faults: std::collections::VecDeque<WireError>,
    /// Every `cloud.machine.start` answers this refusal (a fault that never
    /// clears).
    start_fault_always: Option<WireError>,
    /// Fault `http` on any op: its next calls answer these refusals, in order.
    op_faults: std::collections::HashMap<String, std::collections::VecDeque<WireError>>,
    /// Every call of an op answers this refusal.
    op_fault_always: std::collections::HashMap<String, WireError>,
    /// `vm-lifecycle`: `vm_alpha01` runs and takes a pause, a rename, a
    /// resize and a delete.
    lifecycle_any: bool,
    /// The app's answer has this socket instead of [`carrier_socket_of`].
    carrier_socket: Option<std::path::PathBuf>,
}

/// The Mac app's carrier socket of `machine` as the fake answers it.
pub fn carrier_socket_of(machine: &str) -> std::path::PathBuf {
    std::path::PathBuf::from(format!("/tmp/cmux-test/carrier-{machine}.sock"))
}

/// A link-test machine record (contract 1.2 shape).
pub fn link_machine(id: &str, status: &str) -> Value {
    json!({ "id": id, "team": "team_t0000000000000000001", "creator": "user_u0000000000000000001",
        "name": id, "status": status, "size": { "cpu": 2, "memory_mb": 4096, "disk_mb": 16384 },
        "image": { "id": "img_i0000000000000000001", "daemon_version": "0.40.0" },
        "host": if status == "running" { json!(format!("host-{id}")) } else { Value::Null },
        "classic": false, "created_at": 1_790_000_001_000i64, "last_active_at": null,
        "idle_policy": { "idle_seconds": 1800 }, "error": null, "revision": "1" })
}

/// A `cloud.machine.connect_info` answer (contract 1.7) for a bound,
/// running link-test machine with these daemon capabilities.
pub fn connect_info(id: &str, capabilities: &Value) -> Value {
    json!({ "machine": id, "host": format!("host-{id}"), "epoch": 1, "state": "running",
        "peer": { "wg_public_key": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            "overlay_address": "fd7c:6d78::1", "vpc_endpoint": null, "public_ipv6": null },
        "gateway": null, "services": ["daemon", "ssh"],
        "daemon": { "version": "0.1.0", "capabilities": capabilities }, "revision": "1" })
}

impl FakeControlPlane {
    /// The vectors plus the link-test names `vm-get`, `vm-list`,
    /// `vm-resume`, `vm-get-unbound`, `connect-info-nofs`, `connect-info-fs`,
    /// `connect-info-owner`, `connect-info-team`.
    pub fn with(names: &[&str]) -> Self {
        let mut fake = Self {
            wire: WireFake::load(),
            get_any: false,
            list_two: false,
            start_any: false,
            start_not_paused: false,
            get_unbound: false,
            connect_info: None,
            vm_kind: None,
            connect_info_error: None,
            connect_info_unreachable: false,
            connect_info_action: None,
            session_team: None,
            session_unavailable: false,
            session_action: None,
            started: Vec::new(),
            carrier_asks: Vec::new(),
            carrier_refusal: None,
            carrier_socket: None,
            start_faults: std::collections::VecDeque::new(),
            start_fault_always: None,
            op_faults: std::collections::HashMap::new(),
            op_fault_always: std::collections::HashMap::new(),
            lifecycle_any: false,
        };
        for name in names {
            match *name {
                "vm-get" => fake.get_any = true,
                "vm-list" => fake.list_two = true,
                "vm-resume" => fake.start_any = true,
                "vm-lifecycle" => fake.lifecycle_any = true,
                "vm-start-not-paused" => fake.start_not_paused = true,
                "vm-get-unbound" => fake.get_unbound = true,
                "connect-info-nofs" => fake.connect_info = Some(false),
                "connect-info-fs" => fake.connect_info = Some(true),
                "connect-info-owner" => fake.vm_kind = Some("owner"),
                "connect-info-team" => fake.vm_kind = Some("team"),
                other => panic!("no link-test name {other}"),
            }
        }
        fake
    }

    /// The caller's `vm_kind` in later `connect_info` answers (the Worker's
    /// answer changed: another sign-in, the machine moved teams).
    pub fn set_vm_kind(&mut self, kind: Option<&'static str>) {
        self.vm_kind = kind;
    }

    pub fn set_team(&mut self, team: &str) {
        self.session_team = Some(team.to_owned());
    }

    pub fn fail_session_unavailable(&mut self) {
        self.session_unavailable = true;
    }

    /// Run once during the next host-local session exchange.
    pub fn on_next_session(&mut self, action: impl FnOnce() + Send + 'static) {
        self.session_action = Some(Box::new(action));
    }

    /// Run once during the next connect_info relay exchange.
    pub fn on_next_connect_info(&mut self, action: impl FnOnce() + Send + 'static) {
        self.connect_info_action = Some(Box::new(action));
    }

    /// Later `connect_info` answers fail with `code` (`cloud.machine.not_found`:
    /// the caller's access to the machine ended).
    pub fn fail_connect_info(&mut self, code: &'static str) {
        self.connect_info_error = Some(code);
    }

    /// While `down`, `connect_info` calls get no answer: the host's relay to
    /// Cloud is down (`RelayError::Unavailable`, `cmux.cloud.relay_unavailable`),
    /// the way a transient owner read fails.
    pub fn set_connect_info_relay_down(&mut self, down: bool) {
        self.connect_info_unreachable = down;
    }

    /// `vm-get-unbound` ends: the machine is bound and runs from now on
    /// (every get and `connect_info` answers it running).
    pub fn bind_now(&mut self) {
        self.get_unbound = false;
        self.get_any = true;
    }

    /// Later carrier asks are refused by the app with `code` (a `cmux
    /// carrier` step, `cloud.machine.not_found` or `unavailable`).
    pub fn refuse_carrier(&mut self, code: &'static str, message: &'static str) {
        self.carrier_refusal = Some((code, message));
    }

    /// Later carrier asks answer `socket` (a real listener in a test).
    pub fn set_carrier_socket(&mut self, socket: std::path::PathBuf) {
        self.carrier_socket = Some(socket);
    }

    /// Fault `http`: the next `cloud.machine.start` calls answer `faults`, one
    /// each, in order; the fault then clears.
    pub fn fault_start(&mut self, faults: impl IntoIterator<Item = WireError>) {
        self.start_faults.extend(faults);
    }

    /// Fault `http` that never clears: every `cloud.machine.start` answers
    /// `fault`.
    pub fn fault_start_always(&mut self, fault: WireError) {
        self.start_fault_always = Some(fault);
    }

    /// Fault `http` on `op`: its next calls answer `faults`, one each, in
    /// order; the fault then clears.
    pub fn fault_op(&mut self, op: &str, faults: impl IntoIterator<Item = WireError>) {
        self.op_faults.entry(op.to_owned()).or_default().extend(faults);
    }

    /// Fault `http` on `op` that never clears.
    pub fn fault_op_always(&mut self, op: &str, fault: WireError) {
        self.op_fault_always.insert(op.to_owned(), fault);
    }

    /// The calls of `op` that reached the backend, in order.
    pub fn calls_of(&self, op: &str) -> Vec<WireCall> {
        self.wire.calls.iter().filter(|c| c.op == op).cloned().collect()
    }

    /// The `cloud.machine.start` calls that reached the backend, in order.
    pub fn starts(&self) -> Vec<WireCall> {
        self.wire.calls.iter().filter(|c| c.op == "cloud.machine.start").cloned().collect()
    }

    /// True when nothing reached the backend.
    pub fn no_calls(&self) -> bool {
        self.wire.calls.is_empty()
    }

    /// The wire ops called, in order.
    pub fn ops(&self) -> Vec<String> {
        self.wire.calls.iter().map(|c| c.op.clone()).collect()
    }

    /// The link-test answer for a call no vector holds. `connect_info`
    /// answers every link-test machine (bound, no capabilities) unless a
    /// `connect-info-*` name sets its capabilities; `vm-get-unbound` makes it
    /// `cloud.machine.not_bound`; `vm_beta02` of `vm-list` is paused until a
    /// start.
    fn link_answer(&mut self, call: &WireCall) -> Option<WireReply> {
        let machine = call.params.get("machine").and_then(Value::as_str);
        let link_names = self.get_any || self.list_two || self.get_unbound;
        let value = match (call.op.as_str(), machine) {
            ("cloud.machine.get", Some(id)) if self.get_unbound => link_machine(id, "provisioning"),
            ("cloud.machine.connect_info", Some(_)) if self.connect_info_error.is_some() => {
                return Some(WireReply::Error(WireError {
                    code: self.connect_info_error.unwrap_or_default().into(),
                    message: "no such machine in this team".into(),
                    details: None,
                    retryable: false,
                }));
            }
            ("cloud.machine.connect_info", Some(_)) if self.get_unbound => {
                return Some(WireReply::Error(WireError {
                    code: "cloud.machine.not_bound".into(),
                    message: "the machine is still provisioning".into(),
                    details: None,
                    retryable: true,
                }));
            }
            ("cloud.machine.connect_info", Some(id))
                if self.connect_info.is_some() || link_names =>
            {
                let capabilities =
                    if self.connect_info == Some(true) { json!(["fs-v1"]) } else { json!([]) };
                let mut info = connect_info(id, &capabilities);
                if let Some(kind) = self.vm_kind {
                    info["vm_kind"] = json!(kind);
                }
                if self.list_two && id == "vm_beta02" && !self.started.iter().any(|s| s == id) {
                    info["state"] = json!("paused");
                }
                info
            }
            ("cloud.machine.get", Some(id)) if self.list_two && id == "vm_beta02" => link_machine(
                id,
                if self.started.iter().any(|s| s == id) { "running" } else { "paused" },
            ),
            ("cloud.machine.get", Some(id)) if self.get_any => link_machine(id, "running"),
            ("cloud.machine.get", Some(id)) if self.lifecycle_any => link_machine(id, "running"),
            ("cloud.machine.pause", Some(id)) if self.lifecycle_any => {
                let mut paused = link_machine(id, "paused");
                paused["revision"] = json!("2");
                json!({ "machine": paused })
            }
            ("cloud.machine.rename", Some(id)) if self.lifecycle_any => {
                let mut renamed = link_machine(id, "running");
                renamed["name"] = call.params["name"].clone();
                renamed["revision"] = json!("2");
                json!({ "machine": renamed })
            }
            ("cloud.machine.resize", Some(id)) if self.lifecycle_any => {
                let mut resized = link_machine(id, "running");
                resized["size"] = call.params["size"].clone();
                resized["revision"] = json!("2");
                json!({ "machine": resized })
            }
            ("cloud.machine.delete", Some(_)) if self.lifecycle_any => json!({ "deleted": true }),
            ("cloud.machine.start", Some(id)) if self.start_not_paused => {
                self.started.push(id.to_owned());
                return Some(WireReply::Error(WireError {
                    code: "cloud.machine.not_paused".into(),
                    message: "only a paused machine can be started".into(),
                    details: Some(json!({ "machine": id, "state": "running" })),
                    retryable: false,
                }));
            }
            ("cloud.machine.start", Some(id)) if self.start_any => {
                self.started.push(id.to_owned());
                let mut running = link_machine(id, "running");
                running["revision"] = json!("2");
                json!({ "machine": running })
            }
            ("cloud.machine.list", None) if self.list_two && call.params == json!({}) => {
                json!({ "machines": [link_machine("vm_alpha01", "running"),
                    link_machine("vm_beta02", "paused")], "next_cursor": null, "revision": "1" })
            }
            _ => return None,
        };
        let changes = matches!(
            call.op.as_str(),
            "cloud.machine.start"
                | "cloud.machine.pause"
                | "cloud.machine.rename"
                | "cloud.machine.resize"
                | "cloud.machine.delete"
        );
        let revision = if changes { "2" } else { "1" };
        Some(WireReply::Result(WireResult {
            value,
            revision: Some(revision.into()),
            replayed: false,
        }))
    }
}

impl ControlPlane for FakeControlPlane {
    fn call(&mut self, call: &WireCall) -> Result<WireReply, RelayError> {
        if call.op == "cloud.machine.connect_info"
            && let Some(action) = self.connect_info_action.take()
        {
            action();
        }
        if call.op == "cloud.machine.connect_info" && self.connect_info_unreachable {
            self.wire.calls.push(call.clone());
            return Err(RelayError::Unavailable("the relay to cmux Cloud did not answer".into()));
        }
        if self.wire.signed_in
            && call.op == "cloud.machine.start"
            && let Some(fault) =
                self.start_faults.pop_front().or_else(|| self.start_fault_always.clone())
        {
            self.wire.calls.push(call.clone());
            return Ok(WireReply::Error(fault));
        }
        if self.wire.signed_in
            && let Some(fault) = self
                .op_faults
                .get_mut(&call.op)
                .and_then(std::collections::VecDeque::pop_front)
                .or_else(|| self.op_fault_always.get(&call.op).cloned())
        {
            self.wire.calls.push(call.clone());
            return Ok(WireReply::Error(fault));
        }
        // The link-test names answer first: `vm-list` replaces the vectors'
        // `list {}` for the tests that name it.
        if self.wire.signed_in
            && let Some(reply) = self.link_answer(call)
        {
            self.wire.calls.push(call.clone());
            return Ok(reply);
        }
        self.wire.reply(call)
    }

    fn session(&mut self) -> Result<SessionStatus, RelayError> {
        if let Some(action) = self.session_action.take() {
            action();
        }
        if self.session_unavailable {
            return Err(RelayError::Unavailable("the host did not answer".into()));
        }
        let mut status = self.wire.session_status()?;
        if self.session_team.is_some() {
            status.team = self.session_team.clone();
        }
        Ok(status)
    }

    /// The Mac app's `credential.carrier_socket`: `{"socket"}` for a
    /// signed-in host, never a credential.
    fn carrier_socket(&mut self, machine: &str) -> Result<WireReply, RelayError> {
        self.carrier_asks.push(machine.to_owned());
        if !self.wire.signed_in {
            return Err(RelayError::NotSignedIn);
        }
        if let Some((code, message)) = self.carrier_refusal {
            return Ok(WireReply::Error(WireError {
                code: code.into(),
                message: message.into(),
                details: None,
                retryable: false,
            }));
        }
        let socket = self.carrier_socket.clone().unwrap_or_else(|| carrier_socket_of(machine));
        Ok(WireReply::Result(WireResult {
            value: json!({ "socket": socket }),
            revision: None,
            replayed: false,
        }))
    }
}
