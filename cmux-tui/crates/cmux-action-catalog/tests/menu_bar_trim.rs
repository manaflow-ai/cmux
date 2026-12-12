//! The menu bar menu has no Start Agent… row (Lawrence, 2026-12-03: "get rid of start agent as
//! well"). The action stays: the command palette runs it, and it keeps ⌃⌘↩. Message the Chief left
//! with the Chief pet (2026-12-07): no catalog action has that id.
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
fn start_agent_stays_in_the_palette_with_its_key_and_message_the_chief_is_gone() {
    assert!(find(MESSAGE_CHIEF).is_none(), "{MESSAGE_CHIEF} left with the Chief pet");
    for id in [START_AGENT].into_iter().chain(REMOVED_CLUTTER.iter().copied()) {
        let action = find(id).expect(id);
        assert_eq!(action.surface_plan.palette, Decision::Offered, "{id}");
    }
    let shortcut = find(START_AGENT).unwrap().default_shortcut.expect("Start Agent… keeps ⌃⌘↩");
    assert_eq!((shortcut.key, shortcut.modifiers), ("\r", CTRL | CMD));
}
