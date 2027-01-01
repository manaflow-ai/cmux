use super::*;
use std::io::Write;

/// Removes a test's temp folder when the test ends, passed or not: the transcript in it is
/// past a quarter of a gigabyte.
struct Removed(std::path::PathBuf);

impl Drop for Removed {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A made-up Claude Code conversation whose transcript is just past the size a chat's
/// transcript rolls over at (256 MiB): old prompts, then a compaction, its summary and one
/// more turn. The bytes are real: the bound is the daemon environment's, which one test of
/// this binary cannot set for itself alone. Returns the temp root, the Claude home and the
/// conversation's id.
fn claude_chat_past_the_size_bound() -> (std::path::PathBuf, std::path::PathBuf, String) {
    let root = std::path::PathBuf::from("/tmp")
        .join(format!("acpmux-adopt-rollover-{}", uuid::Uuid::now_v7()));
    let claude = root.join("claude");
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let chat = session_id();
    let line = |record: Value| {
        let mut record = record;
        record["sessionId"] = json!(chat);
        record["cwd"] = json!(project);
        record["isSidechain"] = json!(false);
        record["timestamp"] = json!("2026-10-02T10:00:00.000Z");
        format!("{record}\n")
    };
    let said = |uuid: &str, text: &str| {
        line(json!({"type": "user", "uuid": uuid, "message": {"role": "user", "content": text}}))
    };
    let transcript = claude.join(format!("projects/p/{chat}.jsonl"));
    std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
    let mut out =
        std::io::BufWriter::with_capacity(1 << 20, std::fs::File::create(&transcript).unwrap());
    let old = said("old", &"z".repeat(4000));
    for _ in 0..(256 << 20) / old.len() + 1 {
        out.write_all(old.as_bytes()).unwrap();
    }
    let newest = [
        line(json!({"type": "system", "subtype": "compact_boundary", "uuid": "b",
            "parentUuid": null, "logicalParentUuid": "old", "content": "Conversation compacted"})),
        line(json!({"type": "user", "uuid": "s", "parentUuid": "b", "isCompactSummary": true,
            "message": {"role": "user", "content": "This session continues from an earlier one."}})),
        said("p", "What does the helper do?"),
        line(json!({"type": "assistant", "uuid": "a", "parentUuid": "p", "message": {
            "role": "assistant", "content": [{"type": "text", "text": "It trims the name."}]}})),
    ];
    for part in newest {
        out.write_all(part.as_bytes()).unwrap();
    }
    out.flush().unwrap();
    (root, claude, chat)
}

/// The transcripts in the Claude home's project folder, by file name.
fn transcripts(claude: &std::path::Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(claude.join("projects/p"))
        .unwrap()
        .flatten()
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    names
}

/// A Claude Code chat whose transcript is past the size bound opens. As its agent starts,
/// acpmux continues the conversation on a copy of its newest part (`transcript_rollover.rs`
/// `rollover_at_start`), so the chat runs on the copy's id: the chat recorded that copy as the
/// continuation of the id that was asked for, which is no fresh conversation posing as it.
/// Opening the same id again opens that chat: no second chat, and no second copy.
///
/// Red on the base: the start's own id change read as a fresh conversation, so the chat was
/// removed ("claude could not resume session") on every try, and each try left its copy.
#[tokio::test]
async fn adopt_of_a_claude_chat_past_the_size_bound_opens_once_on_its_continuation() {
    let (root, claude, chat) = claude_chat_past_the_size_bound();
    let _removed = Removed(root);
    let original = claude.join(format!("projects/p/{chat}.jsonl"));
    let size = std::fs::metadata(&original).unwrap().len();
    assert!(size >= 256 << 20, "the made-up transcript is past the bound: {size}");
    let (hub, mut c) = super::super::fork_through::claude_setup(&claude, &[]).await;

    let opened = c.request(method::SESSION_NEW, adopt("claude", &chat)).await;
    let opened = opened.unwrap_or_else(|e| panic!("the chat opens: {e}"));
    let id = opened["sessionId"].as_str().unwrap().to_owned();
    let meta = hub.resolve(&id).unwrap().meta();
    let now = meta.agent_session_id.clone().expect("the chat runs on a conversation");
    assert_ne!(now, chat, "the chat continues on a copy");
    assert_eq!(meta.previous_agent_session_ids, vec![chat.clone()]);
    let mut both = vec![format!("{chat}.jsonl"), format!("{now}.jsonl")];
    both.sort();
    assert_eq!(transcripts(&claude), both);

    // The same id again: the chat that is open, not a second one on the same transcript.
    let again = c.request(method::SESSION_NEW, adopt("claude", &chat)).await.unwrap();
    assert_eq!(again["sessionId"], json!(id));
    assert_eq!(hub.sessions().len(), 1);
    assert_eq!(transcripts(&claude), both, "one continuation, however often the chat opens");

    // The chat takes a turn, on the continuation: the original is never written.
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "hello"}]}),
    )
    .await
    .unwrap();
    assert_eq!(std::fs::metadata(&original).unwrap().len(), size, "the original is unchanged");
    assert_eq!(hub.resolve(&id).unwrap().meta().agent_session_id, Some(now));
}
