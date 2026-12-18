/// A peer request's `reply` with what its `wait` saw (`Hub::wait_for_peer`) as `wait`; none
/// without one.
fn with_wait(mut reply: Value, waited: Value) -> Value {
    if !waited.is_null() {
        reply.set("wait", waited);
    }
    reply
}

/// Whether the person asks on `conn`: it proved it is the person, or it is this host's app pane (a
/// peer's `via: app` is its client's word, not proof). The admission's `person` and a chat's
/// `Session::person` (its start waits as long as its harness works, `hub/lifecycle.rs`).
pub(super) fn person_asks(conn: &Conn) -> bool {
    conn.is_person() || conn.origin == Origin::LocalApp
}

/// `_meta.acpmux.waitStart` from a local connection that is no agent's or lane's: those keep the
/// start deadline (cx-m5up), as does a remote connection.
fn asks_to_wait_on_its_harness(conn: &Conn, params: &Value) -> bool {
    !conn.agent_side()
        && !conn.origin.web_class()
        && mux_meta(params).and_then(|m| m.get("waitStart")).and_then(Value::as_bool) == Some(true)
}

/// The create's name, as `session/new` and `session/fork` read it.
fn create_name(params: &Value) -> Option<String> {
    mux_meta(params)
        .and_then(|m| m.get("name"))
        .and_then(Value::as_str)
        .or_else(|| params.get("name").and_then(Value::as_str))
        .map(str::to_owned)
}

/// `_meta.acpmux.forceAdmit` is true.
pub(super) fn force_asked(params: &Value) -> bool {
    mux_meta(params)
        .and_then(|m| m.get(crate::hub::admission::FORCE_FIELD))
        .and_then(Value::as_bool)
        == Some(true)
}

/// Whether this connection's `forceAdmit` is honoured: this host's unix socket
/// or app, as for `--policy` and `--mode`; a Web client's or a peer's is not.
pub(super) fn can_force(origin: Origin) -> bool {
    !origin.web_class()
}

/// Who asks, for the admission log: the proven caller session, else the
/// connection's origin and id.
pub(super) fn who(conn: &Conn) -> String {
    match conn.caller() {
        Some(session) => format!("session {session}"),
        None => format!("{:?} connection {}", conn.origin, conn.id),
    }
}
