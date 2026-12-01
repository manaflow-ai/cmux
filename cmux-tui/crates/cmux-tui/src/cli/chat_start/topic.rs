//! `cmux chat --topic T`: the started chat claims the acpmux role address `topic:T`, one address
//! every sender reaches it by, wherever it runs (Leo, 2026-11-29: "autocloud needs to be able to
//! be at least as good if not better than lane start").
//!
//! A lane's coordinator sent to `lane-NAME/claude` on a chat AutoCloud had just placed on a Cloud
//! machine and got `404 mesh.unknown_recipient` (dead letter 01a225fa, 2026-11-29): the name it
//! knew was not the name the machine gave the chat. `topic:T` is the chat's own claim, so it does
//! not depend on that name: a chat here or on a peer carries it in session/new's
//! `_meta.acpmux.roles` (`agents chat new --role`, acpmux `hub/start_roles.rs`), claimed as the
//! session is made; a Cloud chat claims it on its machine right after `cloud start-session`
//! answers ([`claim_on_machine`]), and its answer names the `address`.
//!
//! Its death notice is acpmux's own: a closed session's exit record, with its death record, goes
//! to its lane-link parent (`hub/exit_notify.rs`, `server/lane_parent.rs`) when that parent is on
//! the same daemon. A parent on another machine (a Cloud chat's starter) is only logged there
//! today; sending it through the outbox is exit_notify's own follow-up.

use super::UsageError;
use serde_json::{Value, json};

/// The role address `--topic T` claims, checked as acpmux checks one (`mesh::valid_role`), so a
/// bad topic starts nothing.
pub(in crate::cli) fn address(topic: &str) -> Result<String, UsageError> {
    let topic = topic.trim();
    let topic = topic.strip_prefix("topic:").unwrap_or(topic);
    let address = format!("topic:{topic}");
    let valid = !topic.is_empty()
        && topic.len() <= 128
        && topic
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'));
    if valid {
        Ok(address)
    } else {
        Err(UsageError::new(format!(
            "--topic {topic:?}: give letters, digits, '.', '_' or '-', up to 128 (the chat \
             claims topic:{topic})"
        )))
    }
}

/// `--role ADDRESS` for `agents chat new`, spliced before a `--` prompt.
pub(super) fn role_words(words: &mut Vec<String>, address: Option<&str>) {
    let Some(address) = address else { return };
    let at = words.iter().position(|w| w == "--").unwrap_or(words.len());
    words.splice(at..at, [format!("--role={address}")]);
}

/// The script that claims `address` for `session` on a Cloud machine, after `prelude` (the
/// guest's `cmux-tui` as `$c`).
pub(in crate::cli) fn claim_script(prelude: &str, address: &str, session: &str) -> String {
    let quote = super::super::cloud_start_chat::shell_quote;
    format!("{prelude}\"$c\" acp role claim {} --session {} --json", quote(address), quote(session))
}

/// A Cloud chat's claim, run once it started: the answer gets `address` when it held, else
/// `address_error` with what the machine said (the chat runs either way; a sender can still use
/// its name).
pub(in crate::cli) fn claim_on_machine(
    exec: impl FnOnce(&str) -> Result<String, Value>,
    prelude: &str,
    address: &str,
    session: &str,
    answer: &mut Value,
) {
    let Some(answer) = answer.as_object_mut() else { return };
    match exec(&claim_script(prelude, address, session)) {
        Ok(_) => {
            answer.insert("address".into(), json!(address));
        }
        Err(error) => {
            answer.insert("address_error".into(), json!({"address": address, "error": error}));
        }
    }
}

/// [`claim_on_machine`] through `cloud exec` on `machine`, when the start named a topic.
pub(in crate::cli) fn claim(
    runner: &mut dyn super::super::cloud_start_chat::Runner,
    address: Option<&str>,
    machine: &str,
    session: &str,
    answer: &mut Value,
) {
    use super::super::cloud_start_chat::{GUEST_PRELUDE, exec};
    if let Some(address) = address {
        claim_on_machine(
            |script| exec(runner, machine, script),
            GUEST_PRELUDE,
            address,
            session,
            answer,
        );
    }
}

#[cfg(test)]
#[path = "topic_tests.rs"]
mod tests;
