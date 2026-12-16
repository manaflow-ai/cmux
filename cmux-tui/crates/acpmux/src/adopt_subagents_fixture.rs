//! A Claude Code chat with background Agent calls, as Claude Code writes it on disk, for the
//! tests of adopted chats' subagents (`adopt_subagents_tests.rs`, `hub/adoption_subagents_tests.rs`).

use serde_json::json;
use std::io::Write as _;
use std::path::{Path, PathBuf};

/// Claude Code 2.1.337's shape (a reproduced chat, 2026-12-15): three background Agent calls,
/// each launched (`toolUseResult.isAsync`), each with its transcript and `meta.json` under
/// `<session>/subagents/`, the file's agent id another than the launch's.
#[allow(dead_code)]
pub(crate) fn background_session(dir: &Path, finished: [bool; 3]) -> PathBuf {
    let file = dir.join("s1.jsonl");
    let subagents = dir.join("s1/subagents");
    std::fs::create_dir_all(&subagents).unwrap();
    let mut lines = vec![json!({"type": "user", "timestamp": "2026-12-15T10:00:00.000Z",
        "message": {"role": "user", "content": "Run three background helpers and report."}})];
    let calls: Vec<(String, String, String)> = (1..=3)
        .map(|i| {
            (
                format!("toolu_01SAREPRO{i:04}"),
                format!("a{:016x}", 0xa11ce000u64 + i),
                format!("{:017x}", 0xbeef000u64 + i),
            )
        })
        .collect();
    let mut content = vec![json!({"type": "text", "text": "Starting three background helpers."})];
    for (i, (tool, _, _)) in calls.iter().enumerate() {
        content.push(json!({"type": "tool_use", "id": tool, "name": "Agent", "input": {
            "description": format!("Helper {} checks part {}", i + 1, i + 1),
            "subagent_type": "general-purpose",
            "prompt": format!("Check part {} and report one line.", i + 1),
            "run_in_background": true}}));
    }
    lines.push(json!({"type": "assistant", "timestamp": "2026-12-15T10:00:01.000Z",
        "message": {"role": "assistant", "content": content, "stop_reason": "tool_use"}}));
    for (i, (tool, public, inner)) in calls.iter().enumerate() {
        lines.push(json!({"type": "user", "timestamp": "2026-12-15T10:00:02.000Z",
            "message": {"role": "user", "content": [{"tool_use_id": tool, "type": "tool_result",
                "content": [{"type": "text", "text": format!("Async agent launched successfully.\nagentId: {public} (use SendMessage)")}]}]},
            "toolUseResult": {"isAsync": true, "status": "async_launched", "agentId": inner,
                "description": format!("Helper {} checks part {}", i + 1, i + 1)}}));
        std::fs::write(
            subagents.join(format!("agent-{public}.jsonl")),
            format!(
                "{}\n",
                json!({"type": "user", "isSidechain": true, "agentId": inner,
                "message": {"role": "user", "content": "Check part."}})
            ),
        )
        .unwrap();
        std::fs::write(
            subagents.join(format!("agent-{public}.meta.json")),
            json!({"agentType": "general-purpose", "description": format!("Helper {}", i + 1),
                "toolUseId": tool, "requestShape": "background", "finished": finished[i]})
            .to_string(),
        )
        .unwrap();
    }
    lines.push(json!({"type": "assistant", "timestamp": "2026-12-15T10:00:03.000Z",
        "message": {"role": "assistant", "stop_reason": "end_turn",
            "content": [{"type": "text", "text": "PARENT CHAT: all three helpers launched."}]}}));
    let mut f = std::fs::File::create(&file).unwrap();
    for line in lines {
        writeln!(f, "{line}").unwrap();
    }
    file
}
