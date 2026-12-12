//! A phone's chat list, followed instead of read again (2026-12-11).
//!
//! A phone read the Mac's whole chat list on every new `acpmux` channel: on Aziz's Mac 181
//! `_acpmux/sessions` replies of about 1 MB of text in 79 minutes of chat traffic, 26.6 MB on the
//! link and 67.7% of all chat bytes, against 43 link-ups, while the phone already held every row.
//! acpmux answers "what changed since" (`_acpmux/watch {afterSeq, listEpoch}`, its row log,
//! capability `session-list-follow-v1`): the rows changed and gone after a list position.
//!
//! The row log knows nothing of what this host hides. A chat the person turned off for phones
//! (`SessionExposure`) leaves the phone's list because this host filters it out of the next list
//! the phone reads, and a chat turned on again comes back the same way; neither is a change of a
//! row, so no follow names it. A phone that followed across such a change would keep showing a
//! chat it may no longer see, or never list one it may see again.
//!
//! So a phone does not send acpmux's cursor itself. It sends its watch with `_cmuxFollow`:
//!
//! ```text
//! _acpmux/watch {enabled: true, limit: 100, _cmuxFollow: {holder}}                       a list read
//! _acpmux/watch {enabled: true, limit: 100, _cmuxFollow: {holder, afterSeq, listEpoch}}  a follow
//! ```
//!
//! `holder` names the list the phone keeps (a random id it made with that list). This host
//! remembers, per phone and holder, what the phone could see when it last began a list read
//! ([`view`]). A follow goes to acpmux as `afterSeq`/`listEpoch` only while that is what the
//! phone can see now; otherwise the cursor is left out and acpmux answers the list's first page,
//! which the phone reads as a first connect does. `_cmuxFollow` never reaches acpmux.
//!
//! Old and new:
//! - a Mac from before this passes `_cmuxFollow` to acpmux, which ignores it and answers the
//!   list: such a Mac's phone reads the list on every channel, as before;
//! - a phone from before this sends no `_cmuxFollow`: nothing is rewritten;
//! - this host restarted: it remembers no holder, so the first follow after is a list read.

use std::collections::HashMap;
use std::hash::{Hash, Hasher};
use std::sync::{LazyLock, Mutex, PoisonError};

use serde_json::Value;

use crate::control::SessionExposure;

/// The watch parameter this host reads and removes.
pub const PARAM: &str = "_cmuxFollow";
/// Lists remembered; past them all are forgotten (each phone then reads its list once).
const HOLDERS_MOST: usize = 4096;
/// The longest holder id kept.
const HOLDER_BYTES_MOST: usize = 64;

/// What each list a phone keeps was read under: `(phone, holder)` to [`view`].
static HOLDERS: LazyLock<Mutex<HashMap<(String, String), u64>>> = LazyLock::new(Mutex::default);

/// What a phone can see of the list under `state`, as one number: two states with the same
/// number hide the same chats.
pub fn view(state: &SessionExposure) -> u64 {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    (state.available, state.configured).hash(&mut hasher);
    for set in [&state.allowed, &state.blocked] {
        let mut ids: Vec<&String> = set.iter().collect();
        ids.sort();
        ids.hash(&mut hasher);
    }
    hasher.finish()
}

/// `text` as it goes to acpmux, or None when it holds no watch with [`PARAM`].
pub fn request(text: &str, phone: &str, state: &SessionExposure) -> Option<String> {
    // Every other request passes without a parse.
    if !text.contains(PARAM) {
        return None;
    }
    let mut value = serde_json::from_str::<Value>(text).ok()?;
    let now = view(state);
    let changed = match &mut value {
        Value::Array(items) => {
            let mut changed = false;
            for item in items {
                changed |= watch(item, phone, now);
            }
            changed
        }
        other => watch(other, phone, now),
    };
    changed.then(|| value.to_string())
}

fn watch(request: &mut Value, phone: &str, now: u64) -> bool {
    if request.get("method").and_then(Value::as_str) != Some("_acpmux/watch") {
        return false;
    }
    let Some(params) = request.get_mut("params").and_then(Value::as_object_mut) else { return false };
    let Some(follow) = params.remove(PARAM) else { return false };
    // A cursor the phone wrote beside it is not this host's to vouch for.
    params.remove("afterSeq");
    params.remove("listEpoch");
    let Some(holder) = follow.get("holder").and_then(Value::as_str) else { return true };
    if holder.is_empty() || holder.len() > HOLDER_BYTES_MOST {
        return true;
    }
    let key = (phone.to_owned(), holder.to_owned());
    let mut holders = HOLDERS.lock().unwrap_or_else(PoisonError::into_inner);
    let cursor =
        (follow.get("afterSeq").and_then(Value::as_u64), follow.get("listEpoch").and_then(Value::as_str));
    if let (Some(after), Some(epoch)) = cursor
        && holders.get(&key) == Some(&now)
    {
        params.insert("afterSeq".to_owned(), Value::from(after));
        params.insert("listEpoch".to_owned(), Value::from(epoch));
        return true;
    }
    // A list read from its first page: what the phone can see now is what it holds from here.
    if holders.len() >= HOLDERS_MOST && !holders.contains_key(&key) {
        holders.clear();
    }
    holders.insert(key, now);
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn open() -> SessionExposure {
        SessionExposure {
            available: true,
            configured: false,
            allowed: Default::default(),
            blocked: Default::default(),
        }
    }

    fn hiding(chat: &str) -> SessionExposure {
        SessionExposure { configured: true, blocked: [chat.to_owned()].into(), ..open() }
    }

    fn ask(follow: Value) -> String {
        json!({"jsonrpc":"2.0","id":2,"method":"_acpmux/watch","params":{"enabled":true,"limit":100,"_cmuxFollow":follow}})
            .to_string()
    }

    fn params(text: &str) -> Value {
        serde_json::from_str::<Value>(text).unwrap()["params"].clone()
    }

    /// A list read is remembered, and the follow after it reaches acpmux as its cursor.
    #[test]
    fn a_follow_after_a_list_read_reaches_acpmux_as_a_cursor() {
        let read = request(&ask(json!({"holder":"h-follow"})), "phone-a", &open()).unwrap();
        assert_eq!(params(&read), json!({"enabled":true,"limit":100}));
        let follow =
            request(&ask(json!({"holder":"h-follow","afterSeq":812,"listEpoch":"9f3a"})), "phone-a", &open())
                .unwrap();
        assert_eq!(params(&follow), json!({"enabled":true,"limit":100,"afterSeq":812,"listEpoch":"9f3a"}));
        // And the one after that: a follow keeps the list current under the same view.
        let again =
            request(&ask(json!({"holder":"h-follow","afterSeq":840,"listEpoch":"9f3a"})), "phone-a", &open())
                .unwrap();
        assert_eq!(params(&again)["afterSeq"], 840);
    }

    /// A chat turned off for phones since the list was read: no follow names it, so the cursor
    /// is left out and acpmux answers the list, which this host filters. The follow after that
    /// list is a follow again.
    #[test]
    fn a_change_of_what_the_phone_may_see_reads_the_list() {
        request(&ask(json!({"holder":"h-hide"})), "phone-a", &open()).unwrap();
        let cursor = json!({"holder":"h-hide","afterSeq":5,"listEpoch":"e"});
        let after_hide = request(&ask(cursor.clone()), "phone-a", &hiding("chat-1")).unwrap();
        assert_eq!(params(&after_hide), json!({"enabled":true,"limit":100}));
        let next = request(&ask(cursor.clone()), "phone-a", &hiding("chat-1")).unwrap();
        assert_eq!(params(&next)["afterSeq"], 5);
        // Turned on again: the chat comes back with a list, not a follow.
        let after_show = request(&ask(cursor), "phone-a", &open()).unwrap();
        assert_eq!(params(&after_show), json!({"enabled":true,"limit":100}));
    }

    /// A holder this host never saw read a list (the host restarted, another phone's holder, a
    /// second list on the same phone) is not followed.
    #[test]
    fn an_unknown_holder_reads_the_list() {
        let cursor = json!({"holder":"h-unknown","afterSeq":5,"listEpoch":"e"});
        assert_eq!(
            params(&request(&ask(cursor.clone()), "phone-a", &open()).unwrap()),
            json!({"enabled":true,"limit":100})
        );
        // That was a list read by phone-a: phone-b's same holder is still unknown.
        assert_eq!(
            params(&request(&ask(cursor), "phone-b", &open()).unwrap()),
            json!({"enabled":true,"limit":100})
        );
    }

    /// An old phone sends no `_cmuxFollow`: its requests pass as they are, a cursor of its own
    /// included (no phone in the field sends one). A watch that reads no list for the phone (a
    /// probe with no holder) changes nothing remembered.
    #[test]
    fn requests_without_the_parameter_pass_untouched() {
        let old =
            r#"{"jsonrpc":"2.0","id":2,"method":"_acpmux/watch","params":{"enabled":true,"limit":100}}"#;
        assert_eq!(request(old, "phone-a", &open()), None);
        let prompt =
            r#"{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"text":"what is _cmuxFollow"}}"#;
        assert_eq!(request(prompt, "phone-a", &open()), None);

        request(&ask(json!({"holder":"h-probe"})), "phone-a", &open()).unwrap();
        // The view changes, and a probe without a holder runs: the list was not read again.
        let probe = request(&ask(json!({})), "phone-a", &hiding("chat-2")).unwrap();
        assert_eq!(params(&probe), json!({"enabled":true,"limit":100}));
        let follow = request(
            &ask(json!({"holder":"h-probe","afterSeq":1,"listEpoch":"e"})),
            "phone-a",
            &hiding("chat-2"),
        )
        .unwrap();
        assert_eq!(params(&follow), json!({"enabled":true,"limit":100}), "a follow across a change of view");
    }

    /// A cursor the phone wrote itself beside the parameter is dropped: only this host's goes on.
    #[test]
    fn a_cursor_beside_the_parameter_is_not_passed() {
        let text = json!({"jsonrpc":"2.0","id":2,"method":"_acpmux/watch",
            "params":{"enabled":true,"afterSeq":9,"listEpoch":"x","_cmuxFollow":{"holder":"h-beside"}}})
        .to_string();
        assert_eq!(params(&request(&text, "phone-a", &open()).unwrap()), json!({"enabled":true}));
    }

    /// `initialize` and the watch in one batch, as a phone may send them.
    #[test]
    fn a_batch_is_rewritten_in_place() {
        let batch = format!(
            r#"[{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{}}}},{}]"#,
            ask(json!({"holder":"h-batch"}))
        );
        let out: Value = serde_json::from_str(&request(&batch, "phone-a", &open()).unwrap()).unwrap();
        assert_eq!(out[0]["method"], "initialize");
        assert_eq!(out[1]["params"], json!({"enabled":true,"limit":100}));
    }

    #[test]
    fn the_view_is_the_set_of_hidden_chats() {
        assert_eq!(view(&open()), view(&open()));
        assert_ne!(view(&open()), view(&hiding("a")));
        assert_ne!(view(&hiding("a")), view(&hiding("b")));
        let two = |first: &str, second: &str| SessionExposure {
            configured: true,
            blocked: [first.to_owned(), second.to_owned()].into(),
            ..open()
        };
        assert_eq!(view(&two("a", "b")), view(&two("b", "a")));
    }
}
