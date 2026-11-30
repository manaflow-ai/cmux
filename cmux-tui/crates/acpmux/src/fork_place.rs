//! New-session placement on a fork of the parent's Cloud machine (RFD 0168), behind the hidden
//! setting `cloud.autoCloud` (default off).
//!
//! A new chat started from a chat that runs on a Cloud machine is best placed on a running copy
//! of that machine, memory and disk (cmux-platform `POST /v1/machines/{id}/fork`, the
//! `cloud.machine.fork` call of cmux-cloud-api): the copy already holds the parent's checkout,
//! installs, warm build caches and running processes, so the new session starts with no clone,
//! install or cold build. This module is the decision only, a pure function of what the caller
//! knows; `_acpmux/place_chat` (`server/place.rs`) adds it to its reply as `fork`, next to the
//! budget's `placement`, which stays the fallback (the warm path: an existing machine with room,
//! or this machine), so a fork that is refused or fails never turns into a cold create.
//!
//! The daemon never forks: a fork is the machine creator's call (an agent key is refused), and
//! the creator's credential lives with the app, which carries out `fork` with
//! `cloud.machine.fork` and then starts the chat on the copy.

use serde_json::{Value, json};
use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

/// The hidden setting that turns fork placement on. Absent, or anything but `true`, is off.
pub const SETTING: &str = "cloud.autoCloud";

/// The longest `clientKey` cmux-platform takes for a fork.
const MAX_CLIENT_KEY: usize = 128;

/// Whether `cloud.autoCloud` is on in the person's settings now.
pub fn enabled() -> bool {
    let crate::user_settings::Settings::Parsed(doc) = crate::user_settings::read() else {
        return false;
    };
    on(&doc)
}

/// `cloud.autoCloud` in a settings document: only a JSON `true` turns it on.
pub fn on(doc: &Value) -> bool {
    crate::user_settings::value(doc, SETTING).and_then(|v| v.as_bool()) == Some(true)
}

/// The machine the starting chat runs on, as the caller knows it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Parent {
    /// The Cloud machine's id (`vm_...`).
    pub machine: String,
    /// The machine's `capabilities.fork` as the platform last answered it.
    pub fork: bool,
}

/// What fork placement says for one new chat.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ForkPlace {
    /// Fork `machine` under `client_key` and start the chat on the copy.
    Fork { machine: String, client_key: String },
    /// Keep the budget's placement (the warm path), for `why`.
    Warm { why: String },
}

/// The decision for one new chat. `None` when the setting is off: the reply says nothing and
/// placement is what it was. `key` names this start (a retry with the same key answers the same
/// copy, never a second one).
pub fn decide(enabled: bool, parent: Option<&Parent>, key: &str) -> Option<ForkPlace> {
    if !enabled {
        return None;
    }
    let Some(parent) = parent else {
        return Some(ForkPlace::Warm {
            why: "the chat that starts it does not run on a Cloud machine".into(),
        });
    };
    if !valid_machine(&parent.machine) {
        return Some(ForkPlace::Warm { why: "the parent machine's id is not a machine id".into() });
    }
    if !parent.fork {
        return Some(ForkPlace::Warm {
            why: format!("{} cannot be forked (its provider has no fork)", parent.machine),
        });
    }
    let key = key.trim();
    if key.is_empty() {
        return Some(ForkPlace::Warm { why: "the start has no key to fork under".into() });
    }
    let client_key: String = format!("autocloud-{key}").chars().take(MAX_CLIENT_KEY).collect();
    Some(ForkPlace::Fork { machine: parent.machine.clone(), client_key })
}

/// `parent` in a request's params: `{"machine": "vm_...", "fork": bool}`; `fork` absent is false.
pub fn parent_of(params: &Value) -> Option<Parent> {
    let p = params.get("parent")?;
    let machine = p.get("machine").and_then(Value::as_str)?.to_owned();
    let fork = p.get("fork").and_then(Value::as_bool) == Some(true);
    Some(Parent { machine, fork })
}

/// The decision as the reply's `fork` field.
pub fn to_json(place: &ForkPlace) -> Value {
    match place {
        ForkPlace::Fork { machine, client_key } => {
            json!({"at": "fork", "machine": machine, "clientKey": client_key})
        }
        ForkPlace::Warm { why } => json!({"at": "warm", "why": why}),
    }
}

/// The most forks of one parent in flight at once (RFD 0168): past it a new chat takes the
/// budget's placement, a warm sibling, instead of a ninth copy.
pub const MAX_FORKS_PER_PARENT: usize = 8;

/// How long a decided fork counts as in flight: a fork answers in 30 to 60 s, and the chat then
/// starts on it. The daemon never hears the fork's end (the app makes the call), so it ages out.
pub const IN_FLIGHT: Duration = Duration::from_secs(120);

/// Forks decided per parent machine, each under its client key, with when it was decided.
#[derive(Debug, Default)]
pub struct Fanout {
    by_parent: HashMap<String, Vec<(String, Instant)>>,
}

impl Fanout {
    /// `place` past the per-parent cap: a `Fork` of a parent with `MAX_FORKS_PER_PARENT` other
    /// keys in flight becomes `Warm`; one admitted is counted. The same key again (a retry, which
    /// the platform answers with the same copy) is admitted and not counted twice.
    pub fn admit(&mut self, place: ForkPlace, now: Instant) -> ForkPlace {
        let ForkPlace::Fork { machine, client_key } = &place else { return place };
        self.by_parent.retain(|_, keys| {
            keys.retain(|(_, at)| now.duration_since(*at) < IN_FLIGHT);
            !keys.is_empty()
        });
        let keys = self.by_parent.entry(machine.clone()).or_default();
        if keys.iter().any(|(key, _)| key == client_key) {
            return place;
        }
        if keys.len() >= MAX_FORKS_PER_PARENT {
            return ForkPlace::Warm {
                why: format!(
                    "{machine} already has {MAX_FORKS_PER_PARENT} forks starting; this chat takes a warm machine"
                ),
            };
        }
        keys.push((client_key.clone(), now));
        place
    }
}

/// This daemon's count of forks in flight, shared by every `_acpmux/place_chat`.
pub fn admit(place: ForkPlace) -> ForkPlace {
    static FANOUT: LazyLock<Mutex<Fanout>> = LazyLock::new(Default::default);
    FANOUT.lock().unwrap_or_else(|e| e.into_inner()).admit(place, Instant::now())
}

/// A path-safe machine id: 1 to 64 of letters, digits, `_` and `-`.
fn valid_machine(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

#[cfg(test)]
#[path = "fork_place_tests.rs"]
mod tests;
