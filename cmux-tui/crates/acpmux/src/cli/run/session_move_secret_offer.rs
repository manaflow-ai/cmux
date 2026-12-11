//! `session move --send-env NAME` (RFD 0181 B7 step 9): the person moving a chat offers the
//! target a value it said it lacks (`envLacking`, `session_move_target_ask.rs`), from this
//! shell's own environment. The target holds it as the chat's secret (`chat_secrets.rs`): in
//! memory, for that chat's starts, until its TTL.
//!
//! Before, the move only said what the target lacked and the chat started there without it.
//!
//! - Only a name the target reported lacking goes; any other `--send-env` name is refused.
//! - Never a login's name (those go as the finish's credential) and never one a chat secret may
//!   not have (`chat_secrets::offerable`); only a name set here.
//! - An agent cannot send one: a CLI in an acpmux session's env is refused before anything.
//! - The value rides the move's finish only: not the manifest, `session.json`, the ask, a log or
//!   the `moved` answer. The target admits it as it admits the credential (`server/chats.rs`).
//! - Off unless `ACPMUX_SESSION_MANIFEST=1`, as the ask it answers.

use crate::chat_secrets::Offered;
use zeroize::Zeroizing;

/// Refuses `--send-env` from an agent's own shell, or for a chat another machine holds
/// (`from_holder`, HOST/CHAT moved over the team hub by that machine), where this shell's values
/// are not; None for the person's own move from here, over ssh or the hub.
pub(super) fn refusal(
    send_env: &[String],
    from_holder: bool,
    env: impl Fn(&str) -> Option<String>,
) -> Option<String> {
    if send_env.is_empty() {
        None
    } else if crate::cli_caller::in_session_env(env) {
        Some(
            "--send-env is the person's: an agent's shell cannot offer a chat's secret to \
             another machine. Run the move from your own terminal, or set the value in that \
             machine's harness profile"
                .to_owned(),
        )
    } else if from_holder {
        Some(
            "--send-env offers a value from this shell, and another machine moves that chat: \
             move it from that machine's terminal with --send-env there"
                .to_owned(),
        )
    } else {
        None
    }
}

/// The values `send_env` offers a target that lacks `lacking`, from `env`, and why each other
/// name was not sent (names only). `lacking` None: a hub move, whose target names what it lacks
/// only once the chat lands, and takes only those (`hub/transfer_secrets.rs`, [`not_taken`]).
pub(super) fn offered(
    send_env: &[String],
    lacking: Option<&[String]>,
    env: impl Fn(&str) -> Option<String>,
) -> (Offered, Vec<String>) {
    let mut pairs = Vec::new();
    let mut refused = Vec::new();
    for name in send_env {
        let why = if pairs.iter().any(|(n, _): &(String, _)| n == name) {
            continue;
        } else if lacking.is_some_and(|l| !l.contains(name)) {
            "the target did not report lacking it"
        } else if !crate::chat_secrets::offerable(name) {
            "a login or a name a chat secret cannot have"
        } else {
            match env(name).filter(|v| crate::chat_secrets::value_ok(v)) {
                Some(value) => {
                    pairs.push((name.clone(), Zeroizing::new(value)));
                    continue;
                }
                None => "not set in this shell",
            }
        };
        refused.push(format!("{name}: not sent, {why}"));
    }
    (Offered(pairs), refused)
}

/// For a hub move: why each name offered was not set there, from the `moved` answer's `envSent`
/// (names only). None set: the target did not lack it, or is older than the offer.
pub(super) fn not_taken(offered: &[String], moved: &serde_json::Value) -> Vec<String> {
    let set: Vec<&str> = moved
        .get("envSent")
        .and_then(serde_json::Value::as_array)
        .map(|a| a.iter().filter_map(serde_json::Value::as_str).collect())
        .unwrap_or_default();
    offered
        .iter()
        .filter(|n| !set.contains(&n.as_str()))
        .map(|n| format!("{n}: not sent, the target did not report lacking it"))
        .collect()
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_secret_offer_tests.rs"]
mod tests;
