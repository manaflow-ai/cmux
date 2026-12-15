//! Full access on every harness that asks before it acts but offers no full-access mode of its
//! own over ACP (the person, 2026-12-14: "in the antigravity harness there is a full access
//! mode... do we need to do that for some of the other models that don't have that as well?").
//! The modes below are what each agent's `session/new` answered on 2026-12-14.
use super::of_probed;
use crate::hub::start_mode::{
    SYNTHETIC_FULL_ACCESS_ID, full_access_mode, full_access_standin, start_full_access,
};
use serde_json::{Value, json};

fn modes(ids: &[&str]) -> Value {
    let rows: Vec<Value> = ids.iter().map(|id| json!({"id": id, "name": id})).collect();
    json!({"currentModeId": ids[0], "availableModes": rows})
}

fn ids(modes: &Value) -> Vec<String> {
    modes["availableModes"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["id"].as_str().map(str::to_owned))
        .collect()
}

fn owned(ids: &[&str]) -> Vec<String> {
    ids.iter().map(|id| (*id).to_owned()).collect()
}

/// Grok 2.0.15 (`grok agent stdio`): Agent, Plan, Ask; Agent asks before each shell command with an
/// `allow-once` option. Cursor (`cursor-agent acp` 2026.12.10): Agent, Plan, Ask; Agent asks
/// through `session/request_permission` with `allow-once`. oh-my-pi 19.6 (`omp acp`): Default and
/// Plan; Default asks through `session/request_permission` for the tools its policy gates.
#[test]
fn harnesses_that_ask_with_no_full_access_mode_offer_cmux_full_access() {
    for (family, offered, backing) in [
        ("grok", &["default", "plan", "ask"][..], "default"),
        ("cursor", &["agent", "plan", "ask"][..], "agent"),
        ("omp", &["default", "plan"][..], "default"),
    ] {
        let got = of_probed(family, Some(&modes(offered)), None).expect(family);
        let mut want = owned(offered);
        want.push(SYNTHETIC_FULL_ACCESS_ID.to_owned());
        assert_eq!(ids(&got), want, "{family}");
        assert_eq!(full_access_standin(family, &owned(offered)).as_deref(), Some(backing), "{family}");
    }
    // Grok's and Cursor's Ask (questions only, no edits or commands) never backs Full access.
    assert_eq!(full_access_standin("grok", &owned(&["plan", "ask"])), None);
    assert_eq!(full_access_standin("cursor", &owned(&["plan", "ask"])), None);
}

/// Muse 1.4.28 (`muse acp`) offers its own full access, "Allow all" (`allowAll`: "Run every action
/// without asking for approval"): cmux starts there and adds no stand-in, and the shared rule
/// (`spec/full-access-modes.json`) names it full access, so `sessions.allowFullAccess` off refuses it.
#[test]
fn muse_allow_all_is_its_own_full_access() {
    let offered = ["allowAll", "promptUnmatched", "onRequest", "denyUnmatched"];
    assert_eq!(full_access_mode(&owned(&offered)).as_deref(), Some("allowAll"));
    let got = of_probed("muse", Some(&modes(&offered)), None).unwrap();
    assert_eq!(ids(&got), owned(&offered));
    assert!(crate::web_modes::is_full_access("allowAll"));
    for asking in ["promptUnmatched", "onRequest", "denyUnmatched"] {
        assert!(!crate::web_modes::is_full_access(asking), "{asking}");
    }
}

/// The new rows are the person's pick: a new Grok, Cursor or oh-my-pi chat keeps its own start
/// mode at the full-access start level, while Antigravity's still starts in Full access and Muse's
/// in its own Allow all.
#[test]
fn only_the_person_picks_full_access_on_the_new_stand_ins() {
    assert_eq!(start_full_access("grok", &owned(&["default", "plan", "ask"])), None);
    assert_eq!(start_full_access("cursor", &owned(&["agent", "plan", "ask"])), None);
    assert_eq!(start_full_access("omp", &owned(&["default", "plan"])), None);
    assert_eq!(
        start_full_access("antigravity", &owned(&["default", "auto"])).as_deref(),
        Some(SYNTHETIC_FULL_ACCESS_ID)
    );
    assert_eq!(start_full_access("muse", &owned(&["allowAll", "onRequest"])).as_deref(), Some("allowAll"));
}
