//! The mock's turns as acpmux records them: each turn through the real Codex-to-ACP translator
//! (what acpmux runs for `codex app-server`), wrapped in acpmux's journal records
//! (`{dir, kind, msg}`: `user_message`, `turn_started`, the translator's `session/update`s,
//! `permission_request`, `permission_decision`, `turn_result`). The iPhone's stress peer replays
//! these through its real acpmux client, so a phone chat is fed what a Mac relays.
//!
//! `CMUX_MOCK_CODEX_WRITE_TURNS=PATH cargo test -p cmux-mock-codex --test it_bridge -- acpmux_records::` writes
//! them (cmux-next-ios `StressCodexTurns.json`, see `scripts/stress-codex-turns.py`).

use super::support;

use std::collections::BTreeSet;

use cmux_mock_codex::content::PROMPTS;
use serde_json::{Value, json};
use support::Rig;

/// The turn shapes: `mock:` words force one, the plain ones are the mock's own mix.
const SHAPES: [&str; 14] = [
    "mock:all",
    "mock:approval mock:exec",
    "mock:approval mock:edit",
    "mock:error",
    "mock:long",
    "mock:plan mock:edit",
    "mock:web",
    "mock:exec mock:edit",
    "mock:quick",
    "mock:reasoning",
    "",
    "",
    "",
    "",
];

/// Where the recorded chat works: a project folder (the phone puts its own folder in its place).
pub const PROJECT: &str = "/Users/me/Development/api-server";

fn scratch() -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("projects-{}", std::process::id()));
    std::fs::create_dir_all(dir.join("api-server")).expect("scratch");
    dir
}

/// One run of `text` on a fresh rig: the client lines of the turn and the prompt's answer. The
/// rig's folder is written as `PROJECT`, and the prompt as `shown` (what a person types: the
/// chat's title is its prompt, and the words that force a shape are the recorder's, not theirs).
fn run(text: &str, shown: &str, allow: bool) -> (Vec<Value>, Value) {
    let root = scratch();
    let mut rig = Rig::new(&root);
    let cwd = root.join("api-server").to_string_lossy().into_owned();
    let sid = rig.new_session_in(1, &cwd);
    let before = rig.client.len();
    let answer = rig.prompt(2, &sid, text, allow);
    let lines = rig.client[before..].to_vec();
    let lines = serde_json::to_string(&lines)
        .unwrap_or_default()
        .replace(&cwd, PROJECT)
        .replace(text, shown);
    (serde_json::from_str(&lines).unwrap_or_default(), answer)
}

/// The option the rig picked for an ask (its first allow or reject option).
fn option(ask: &Value, allow: bool) -> String {
    let want = if allow { "allow" } else { "reject" };
    ask["params"]["options"]
        .as_array()
        .and_then(|o| o.iter().find(|o| o["kind"].as_str().is_some_and(|k| k.starts_with(want))))
        .and_then(|o| o["optionId"].as_str())
        .unwrap_or_default()
        .to_owned()
}

/// The client lines of one run as acpmux records, split at the first ask: (before and the ask,
/// from its decision on). The prompt's own answer is left out (the result goes in `result`).
fn records(lines: &[Value], allow: bool) -> (Vec<Value>, Vec<Value>) {
    let (mut head, mut tail) = (Vec::new(), Vec::new());
    let mut asked = false;
    for line in lines {
        if line["method"] == "session/update" {
            let kind = line["params"]["update"]["sessionUpdate"].as_str().unwrap_or_default();
            let record = json!({"dir": "in", "kind": kind, "msg": line});
            if asked { tail.push(record) } else { head.push(record) }
        } else if line["method"] == "session/request_permission" && !asked {
            let id = format!("p{}", line["id"]);
            head.push(json!({"dir": "mux", "kind": "permission_request", "msg": {"permissionId": id, "request": line["params"]}}));
            tail.push(json!({"dir": "mux", "kind": "permission_decision", "msg": {
                "permissionId": id, "outcome": {"outcome": "selected", "optionId": option(line, allow)},
            }}));
            asked = true;
        }
    }
    (head, tail)
}

/// The turn's end as acpmux records it.
fn result(answer: &Value) -> Value {
    match answer.get("error") {
        Some(error) => json!({"status": "failed", "errorText": error["message"]}),
        None if answer["result"]["stopReason"] == "cancelled" => json!({"status": "cancelled"}),
        None => json!({"status": "completed"}),
    }
}

fn turns() -> Vec<Value> {
    SHAPES
        .iter()
        .enumerate()
        .map(|(index, words)| {
            let shown = PROMPTS[index % PROMPTS.len()];
            let text = if words.is_empty() { shown.to_owned() } else { format!("{shown} {words}") };
            let (lines, answer) = run(&text, shown, true);
            let (head, after_allow) = records(&lines, true);
            let asks = head.iter().any(|r| r["kind"] == "permission_request");
            let mut turn = json!({"prompt": shown, "records": head, "result": result(&answer)});
            if asks {
                let (declined_lines, declined) = run(&text, shown, false);
                let (_, after_decline) = records(&declined_lines, false);
                turn["afterAllow"] = json!({"records": after_allow, "result": result(&answer)});
                turn["afterDecline"] =
                    json!({"records": after_decline, "result": result(&declined)});
            }
            turn
        })
        .collect()
}

#[test]
fn the_turns_cover_every_codex_event_and_say_nothing_of_a_mock() {
    let turns = turns();
    let all: Vec<&Value> = turns
        .iter()
        .flat_map(|t| {
            let mut r: Vec<&Value> = t["records"].as_array().into_iter().flatten().collect();
            for branch in ["afterAllow", "afterDecline"] {
                r.extend(t[branch]["records"].as_array().into_iter().flatten());
            }
            r
        })
        .collect();
    let kinds: BTreeSet<&str> = all.iter().filter_map(|r| r["kind"].as_str()).collect();
    for want in [
        "agent_message_chunk",
        "agent_thought_chunk",
        "tool_call",
        "tool_call_update",
        "permission_request",
        "permission_decision",
    ] {
        assert!(kinds.contains(want), "no {want} record: {kinds:?}");
    }
    let tool_kinds: BTreeSet<&str> = all
        .iter()
        .filter(|r| r["kind"] == "tool_call")
        .filter_map(|r| r["msg"]["params"]["update"]["kind"].as_str())
        .collect();
    for want in ["execute", "edit", "fetch"] {
        assert!(tool_kinds.contains(want), "no {want} tool call: {tool_kinds:?}");
    }
    let text = serde_json::to_string(&all).unwrap_or_default();
    assert!(text.contains("\"type\":\"diff\""), "no diff");
    assert!(turns.iter().any(|t| t["result"]["status"] == "failed"), "no failed turn");
    assert!(turns.iter().any(|t| t.get("afterDecline").is_some()), "no declined approval");
    // What a UI shows (prompts, answers, tools, errors) is Codex's, never the mock's.
    if let Ok(path) = std::env::var("CMUX_MOCK_CODEX_WRITE_TURNS") {
        let doc = json!({"source": "Codex app-server turns through acpmux's Codex bridge, as acpmux records", "cwd": PROJECT, "turns": turns});
        std::fs::write(&path, serde_json::to_string(&doc).unwrap_or_default())
            .expect("write the turns");
    }
    let shown = serde_json::to_string(&turns).unwrap_or_default();
    let named: Vec<&str> = shown
        .to_lowercase()
        .match_indices("mock")
        .map(|(at, _)| &shown[at.saturating_sub(60)..(at + 40).min(shown.len())])
        .take(5)
        .collect();
    assert!(named.is_empty(), "a record names the mock: {named:#?}");
}
