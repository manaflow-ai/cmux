//! The binding as Swift uses it: a `list-personal` reply, then the `personal-changed` events the
//! daemon writes for its changes (cmux-tui-core `server/personal_follow.rs`, with the change set
//! of `cmux_layout_reducer::personal_rows`).

use cmux_layout_reducer::personal_rows::changes;
use serde_json::{Value, json};

use super::*;

fn rows(keys: &[&str]) -> Vec<Value> {
    keys.iter()
        .enumerate()
        .map(|(index, key)| {
            json!({"session_id": "S1", "workspace_key": key, "index": index, "group": null,
                   "browser_profile_id": null, "theme": null, "remote_localhost": null})
        })
        .collect()
}

fn reply(keys: &[&str], revision: u64) -> Value {
    json!({"ok": true, "data": {
        "personal_revision": revision, "registry_id": "reg", "sessions": [], "profiles": [],
        "pins": [], "groups": [], "workspaces": rows(keys), "terminals": [], "browser_profiles": [],
    }})
}

fn event(before: &[&str], previous: u64, after: &[&str], revision: u64) -> Vec<u8> {
    json!({"event": "personal-changed", "personal_revision": revision,
           "previous_revision": previous,
           "workspaces": changes(&rows(before), &rows(after)).unwrap()})
    .to_string()
    .into_bytes()
}

fn follower(keys: &[&str], revision: u64) -> Arc<PersonalRowsFollower> {
    personal_rows_follower(reply(keys, revision).to_string().into_bytes()).expect("a follower")
}

#[test]
fn a_change_set_that_follows_the_revision_held_gives_the_reply_a_fresh_read_answers() {
    let follower = follower(&["a", "b"], 3);
    assert_eq!(follower.revision(), 3);
    let step = follower.apply(event(&["a", "b"], 3, &["a", "b", "c"], 4));
    let PersonalRowsStep::Applied { reply: now } = step else { panic!("not applied: {step:?}") };
    assert_eq!(serde_json::from_slice::<Value>(&now).unwrap(), reply(&["a", "b", "c"], 4));
    assert_eq!(follower.revision(), 4);
}

#[test]
fn an_event_that_skips_a_revision_is_a_reread_and_an_old_one_is_held() {
    let follower = follower(&["a", "b"], 3);
    assert_eq!(
        follower.apply(event(&["a", "b", "c"], 4, &["a", "b", "c", "d"], 5)),
        PersonalRowsStep::Reread
    );
    assert_eq!(follower.apply(event(&["a"], 2, &["a", "b"], 3)), PersonalRowsStep::Held);
    // An older Mac's event has no change set.
    assert_eq!(
        follower.apply(br#"{"event":"personal-changed","personal_revision":4}"#.to_vec()),
        PersonalRowsStep::Reread
    );
    assert_eq!(follower.revision(), 3);
}

#[test]
fn a_reply_that_cannot_be_followed_has_no_follower() {
    assert!(personal_rows_follower(b"not json".to_vec()).is_none());
    let mut off = reply(&["a", "b"], 1);
    off["data"]["workspaces"][0]["index"] = json!(7);
    assert!(personal_rows_follower(off.to_string().into_bytes()).is_none());
}
