//! The supervisor hello: the protocol range and caps this daemon offers, and the check of the
//! host's answer (hq RFD 0224; split from `unix.rs`).

use serde_json::Value;

/// The supervisor protocol range this daemon speaks (the host picks one in it).
pub(super) const PROTOCOL_MIN: u64 = 1;
pub(super) const PROTOCOL_MAX: u64 = 1;
/// What this daemon offers the host beside the version (hq RFD 0224: features are gated on caps,
/// not on version numbers). The host ignores names it does not know.
pub(super) const SUPERVISOR_CAPS: &[&str] = &["remote-host-status", "remote-host-call"];
/// The typed kind of a refusal for a host whose protocol range does not overlap ours.
const VERSION_INCOMPATIBLE: &str = "version.incompatible";

/// The fix when cmux Remote is the older side: no local CLI can serve it.
const UPDATE_REMOTE: &str = "update cmux Remote (it is older than this daemon speaks)";

/// The fix when this daemon is the older side: the exact command for its install channel.
fn update_this_daemon() -> String {
    let hint = crate::release::InstallChannel::current().update_hint();
    format!("this daemon is older than cmux Remote serves: {hint}")
}

/// Checks the host's answer to our hello (hq RFD 0224). A host with no protocol in common is the
/// typed `version.incompatible`, naming the side to update; so is a host that picked a version
/// outside our range. A host from before the `protocol` field speaks 1.
pub(super) fn hello_answer(answer: &Value) -> Result<u64, String> {
    if answer.get("type").and_then(Value::as_str) != Some("hello") {
        let code = answer.pointer("/error/code").and_then(Value::as_str).unwrap_or("");
        let message = answer.pointer("/error/message").and_then(Value::as_str).unwrap_or("refused");
        if code == "protocol" || code == VERSION_INCOMPATIBLE {
            let side = match answer.pointer("/error/details/update").and_then(Value::as_str) {
                Some("peer") => update_this_daemon(),
                Some("self") => UPDATE_REMOTE.to_string(),
                _ => format!("{}; {UPDATE_REMOTE}", update_this_daemon()),
            };
            return Err(format!(
                "{VERSION_INCOMPATIBLE}: cmux Remote speaks no supervisor protocol in \
                 {PROTOCOL_MIN}..={PROTOCOL_MAX} ({message}); {side}"
            ));
        }
        return Err(format!("the host refused this daemon: {message}"));
    }
    let version = answer.get("protocol").and_then(Value::as_u64).unwrap_or(1);
    if !(PROTOCOL_MIN..=PROTOCOL_MAX).contains(&version) {
        let side =
            if version > PROTOCOL_MAX { update_this_daemon() } else { UPDATE_REMOTE.to_string() };
        return Err(format!(
            "{VERSION_INCOMPATIBLE}: cmux Remote chose supervisor protocol {version}, this daemon \
             speaks {PROTOCOL_MIN}..={PROTOCOL_MAX}; {side}"
        ));
    }
    Ok(version)
}
