//! The menu bar menu has no Message the Chief and no Start Agent… row (Lawrence, 2026-12-03: "get rid
//! of message the chief from menubar", "get rid of start agent as well"). Both actions stay: the
//! command palette runs them, Message the Chief from Any App keeps its system-wide key, and Start
//! Agent… keeps ⌃⌘↩.
use cmux_action_catalog::status_menus::{MENU_BAR_ACTION_IDS, Strings, menu_bar_items};
use cmux_action_catalog::{CMD, CTRL, Decision, find};
use serde_json::{Value, json};

const MESSAGE_CHIEF: &str = "home.messageChiefPet";
const START_AGENT: &str = "palette.quickAgentChat";
const REMOVED_CLUTTER: &[&str] = &[
    "openTeamPicker",
    "sendFeedback",
    "help.documentation",
    "help.troubleshooting",
    "help.discord",
    "help.followOnX",
    "help.github",
    "updates.whatsNew",
    "about",
    "help.revealLogs",
    "help.copyLogs",
    "palette.auth.signOut",
];

fn row_ids(rows: &[Value], out: &mut Vec<String>) {
    for row in rows {
        for tag in ["action", "sessionAction"] {
            if let Some(id) = row[tag]["id"].as_str() {
                out.push(id.to_owned());
            }
        }
        if let Some(items) = row["computerUse"]["items"].as_array() {
            row_ids(items, out);
        }
    }
}

#[test]
fn the_menu_bar_menu_has_no_message_the_chief_or_start_agent_row() {
    let chat = json!({ "id": "c1", "title": "Fix the tests", "name": "Fix", "harness": "claude" });
    let states = [
        json!({}),
        json!({ "account": { "lines": ["Ada", "ada@example.com"], "team": "Manaflow", "teamSymbol": "person.2" } }),
        json!({
            "account": { "lines": ["Ada"] },
            "agentsWorking": 2,
            "agentsNeedingInput": 1,
            "updateReady": true,
            "unread": { "shown": [&chat], "more": 0 },
            "running": { "shown": [&chat], "more": 0 },
            "computerUse": { "sessions": [{ "id": "s" }] },
        }),
    ];
    for state in states {
        let mut ids = Vec::new();
        row_ids(&menu_bar_items(&state, &Strings::new(""), &|_| true), &mut ids);
        for gone in [MESSAGE_CHIEF, START_AGENT].into_iter().chain(REMOVED_CLUTTER.iter().copied())
        {
            assert!(!ids.iter().any(|id| id == gone), "the menu bar menu shows {gone} for {state}");
        }
    }
    for gone in [MESSAGE_CHIEF, START_AGENT].into_iter().chain(REMOVED_CLUTTER.iter().copied()) {
        assert!(!MENU_BAR_ACTION_IDS.contains(&gone), "MENU_BAR_ACTION_IDS still lists {gone}");
    }
}

#[test]
fn both_actions_stay_in_the_palette_and_start_agent_keeps_its_key() {
    for id in [MESSAGE_CHIEF, START_AGENT].into_iter().chain(REMOVED_CLUTTER.iter().copied()) {
        let action = find(id).expect(id);
        assert_eq!(action.surface_plan.palette, Decision::Offered, "{id}");
    }
    let shortcut = find(START_AGENT).unwrap().default_shortcut.expect("Start Agent… keeps ⌃⌘↩");
    assert_eq!((shortcut.key, shortcut.modifiers), ("\r", CTRL | CMD));
}
