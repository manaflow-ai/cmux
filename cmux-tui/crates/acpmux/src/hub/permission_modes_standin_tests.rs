//! Full access on every harness that asks before it acts but offers no full-access mode of its
//! own over ACP (the person, 2026-12-14: "in the antigravity harness there is a full access
//! mode... do we need to do that for some of the other models that don't have that as well?").
//! The modes below are what each agent's `session/new` answered on 2026-12-14.
use super::of_probed;
use crate::config::{Config, HarnessProfile};
use crate::hub::Hub;
use crate::hub::start_mode::{
    SYNTHETIC_FULL_ACCESS_ID, asking_mode, asks, full_access_mode, full_access_standin,
    mode_below_full_access, start_full_access,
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
        assert_eq!(
            full_access_standin(family, &owned(offered)).as_deref(),
            Some(backing),
            "{family}"
        );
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
    assert_eq!(
        start_full_access("muse", &owned(&["allowAll", "onRequest"])).as_deref(),
        Some("allowAll")
    );
}

/// Grok (`grok agent stdio` 2.0.15) and Cursor (`cursor-agent acp` 2026.12.10) both expose an
/// `ask` mode that is read-only Q&A ("no edits or command execution"), not "asks before each
/// change". At `defaultPermissionMode = "ask"`, leaving full access, or local asking checks,
/// acpmux must pick `default` (Grok) / `agent` (Cursor) instead of falling back to Q&A `ask`,
/// without changing remote Web eligibility (`web_modes::WebModeTable`).
#[tokio::test]
async fn grok_and_cursor_ask_start_mode_uses_agent_not_readonly_qa_ask() {
    let grok = owned(&["default", "plan", "ask"]);
    let cursor = owned(&["agent", "plan", "ask"]);
    assert_eq!(asking_mode("grok", &grok).as_deref(), Some("default"));
    assert_eq!(asking_mode("cursor", &cursor).as_deref(), Some("agent"));
    assert_eq!(mode_below_full_access("grok", &grok).as_deref(), Some("default"));
    assert_eq!(mode_below_full_access("cursor", &cursor).as_deref(), Some("agent"));
    assert!(asks("default", "grok"));
    assert!(asks("agent", "cursor"));
    // Local asking mapping never opens remote Web eligibility.
    let web = crate::web_modes::WebModeTable::default();
    assert!(web.modes("grok").is_empty());
    assert!(web.modes("cursor").is_empty());

    let mut cfg = Config::default();
    cfg.default_permission_mode = Some("ask".into());
    let grok_profile: HarnessProfile =
        serde_json::from_value(json!({"kind": "acp", "argv": ["grok", "agent", "stdio"]})).unwrap();
    let cursor_profile: HarnessProfile =
        serde_json::from_value(json!({"kind": "acp", "argv": ["cursor-agent", "acp"]})).unwrap();
    cfg.harnesses.insert("grok".into(), grok_profile);
    cfg.harnesses.insert("cursor".into(), cursor_profile);
    let hub = Hub::new(cfg, Box::new(crate::store::MemoryStore::default()));
    {
        let mut probed = hub.probed_choices.lock().unwrap();
        probed.insert("grok".into(), (Some(modes(&["default", "plan", "ask"])), None));
        probed.insert("cursor".into(), (Some(modes(&["agent", "plan", "ask"])), None));
    }

    let grok_start = hub.start_mode_answer(Some("grok".into()), None, None, false).await.unwrap();
    assert_eq!(grok_start["modeId"], json!("default"), "grok: {grok_start}");
    let cursor_start =
        hub.start_mode_answer(Some("cursor".into()), None, None, false).await.unwrap();
    assert_eq!(cursor_start["modeId"], json!("agent"), "cursor: {cursor_start}");

    // Fresh daemon with only startup-probed choices must expose synthetic Full access in
    // `_acpmux/harnesses` `reported.modes` so a New Tab can pick it before any chat opens.
    let view = hub.harnesses_view().await;
    for (name, expected_modes, own_start) in [
        ("grok", vec!["default", "plan", "ask", SYNTHETIC_FULL_ACCESS_ID], "default"),
        ("cursor", vec!["agent", "plan", "ask", SYNTHETIC_FULL_ACCESS_ID], "agent"),
    ] {
        let reported: Vec<&str> = view["harnesses"][name]["reported"]["modes"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|m| m["id"].as_str())
            .collect();
        assert_eq!(reported, expected_modes, "{name}: {view}");
        assert_eq!(view["harnesses"][name]["reported"]["startModeId"], json!(own_start), "{name}");
    }
    hub.shutdown_all().await;
}

/// Antigravity's Full access never runs on its Auto while the agent offers Accept edits or
/// Default: `agy` 1.5.31's Auto runs every command in its OS terminal sandbox (no reads or writes
/// outside the workspace), which made a Full access chat's `git grep` on a partial clone fail
/// after two minutes each where a terminal `agy` took seconds. Auto backs it only when nothing
/// else is offered.
#[test]
fn antigravity_full_access_runs_unsandboxed() {
    let all = owned(&["default", "accept-edits", "auto", "plan"]);
    assert_eq!(full_access_standin("antigravity", &all).as_deref(), Some("accept-edits"));
    let no_edits = owned(&["default", "auto", "plan"]);
    assert_eq!(full_access_standin("antigravity", &no_edits).as_deref(), Some("default"));
    let only_auto = owned(&["auto", "plan"]);
    assert_eq!(full_access_standin("antigravity", &only_auto).as_deref(), Some("auto"));
}
