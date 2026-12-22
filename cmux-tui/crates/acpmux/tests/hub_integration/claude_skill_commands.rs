//! Claude Code skills in the slash command list: the pane's picker labels a
//! command "Skill" when its `available_commands_update` entry carries
//! `_meta.kind: "skill"` (codex-acp's convention). Claude Code names its
//! skills in system/init (`skills`), so acpmux tags those entries.

use super::*;

/// A skill's entry is tagged and a built-in command's is not, and a turn's
/// system/init that changes nothing sends no new list.
#[tokio::test]
async fn claude_skills_are_tagged_in_the_command_list() {
    let root = std::env::temp_dir().join(format!("acpmux-skills-{}", uuid::Uuid::now_v7()));
    let claude = root.join("claude");
    std::fs::create_dir_all(&claude).unwrap();
    let (hub, mut c) = claude_setup(&claude, &[("FAKE_CLAUDE_SKILLS", "1")]).await;
    // New Tab watches metadata without attaching the deferred chat. A late publication must
    // wake its read of commands rather than waiting for the first attach.
    let mut watcher = connect(&hub).await;
    watcher.request(method::MUX_WATCH, json!({})).await.unwrap();
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    for text in ["first", "second"] {
        let prompt = json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]});
        c.request(method::SESSION_PROMPT, prompt).await.unwrap();
    }
    watcher
        .wait_for(method::MUX_SESSION_CHANGED, |p| p["sessionId"] == id && p["kind"] == "commands")
        .await;
    let read = watcher
        .request(
            method::MUX_EVENTS,
            json!({"sessionId": id, "limit": 1, "kinds": ["available_commands_update"]}),
        )
        .await
        .unwrap();
    assert_eq!(read["events"].as_array().unwrap().len(), 1);
    let lists: Vec<Value> = hub
        .events(&id, 0, 10_000)
        .unwrap()
        .into_iter()
        .filter(|e| e.kind == "available_commands_update")
        .filter_map(|e| e.msg.pointer("/params/update/availableCommands").cloned())
        .collect();
    let entry = |list: &Value, name: &str| {
        list.as_array()
            .and_then(|l| l.iter().find(|c| c["name"] == name).cloned())
            .unwrap_or_else(|| panic!("no {name} in {list}"))
    };
    let tagged: Vec<&Value> =
        lists.iter().filter(|l| entry(l, "demo-skill")["_meta"]["kind"] == "skill").collect();
    assert_eq!(tagged.len(), 1, "one tagged list across both turns: {lists:?}");
    let last = lists.last().unwrap();
    assert_eq!(entry(last, "demo-skill")["_meta"]["kind"], "skill", "{last}");
    assert_eq!(entry(last, "demo-skill")["description"], "A demo skill (user)", "{last}");
    assert!(entry(last, "compact").get("_meta").is_none(), "{last}");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
}

/// The iPhone's chat reads (cmux-next-ios `AcpmuxSessionSource.chatKinds`): `transcript` leaves
/// out `available_commands_update` (`hub/paging.rs`), so the phone names the kind.
const PHONE_CHAT_KINDS: [&str; 8] = [
    "transcript",
    "queue_updated",
    "queue_order",
    "queue_paused",
    "queue_resumed",
    "claude.system.api_retry",
    "bookmarks",
    "available_commands_update",
];

/// iPhone report (2026-12-17): a chat's `/` menu on the phone listed only cmux's own three
/// commands, never the agent's skills. The phone's attach names the kinds above; it must hear
/// a list the agent sends later live, and a later attach must name the newest list in its
/// session (`session.availableCommands`), since the agent sent it before the page it opens on.
#[tokio::test]
async fn a_phone_attach_hears_and_reopens_on_the_agents_skills() {
    let root = std::env::temp_dir().join(format!("acpmux-phone-skills-{}", uuid::Uuid::now_v7()));
    let claude = root.join("claude");
    std::fs::create_dir_all(&claude).unwrap();
    let (hub, mut c) = claude_setup(&claude, &[("FAKE_CLAUDE_SKILLS", "1")]).await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let mut phone = connect(&hub).await;
    phone
        .request(
            method::MUX_ATTACH,
            json!({"sessionId": id, "limit": 0, "eventStream": true, "kinds": PHONE_CHAT_KINDS}),
        )
        .await
        .unwrap();
    let prompt = json!({"sessionId": id, "prompt": [{"type": "text", "text": "first"}]});
    c.request(method::SESSION_PROMPT, prompt).await.unwrap();
    let has_skill = |list: &Value| {
        list.as_array().is_some_and(|l| {
            l.iter().any(|c| c["name"] == "demo-skill" && c["_meta"]["kind"] == "skill")
        })
    };
    let heard = phone
        .wait_for(method::MUX_EVENT, |p| {
            p["sessionId"] == id.as_str()
                && p["kind"] == "available_commands_update"
                && has_skill(&p["msg"]["params"]["update"]["availableCommands"])
        })
        .await;
    assert_eq!(
        heard["msg"]["params"]["update"]["sessionUpdate"], "available_commands_update",
        "{heard}"
    );

    // Reopened on a page with no command record, the session names the newest list.
    let mut reopened = connect(&hub).await;
    let page = reopened
        .request(
            method::MUX_ATTACH,
            json!({"sessionId": id, "limit": 1, "kinds": ["user_message"], "eventStream": true}),
        )
        .await
        .unwrap();
    let kept = &page["session"]["availableCommands"];
    assert_eq!(kept["sessionUpdate"], "available_commands_update", "{page}");
    assert!(has_skill(&kept["availableCommands"]), "{kept}");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
}
