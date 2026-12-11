use super::*;

#[test]
fn resume_runs_the_harness_own_command() {
    let argv = |family| resume_argv(family, "abc").map(|argv| argv.join(" "));
    assert_eq!(argv("claude").as_deref(), Some("claude --resume abc"));
    assert_eq!(argv("codex").as_deref(), Some("codex resume abc"));
    assert_eq!(argv("antigravity").as_deref(), Some("agy --conversation abc"));
    // A family acpmux hands to no terminal has none, so its release is refused (`releasable`).
    assert_eq!(argv("opencode"), None);
}

// A Codex or Antigravity chat on a small model went on in its terminal on the default one (found
// live, 2026-12-03: a chat on the smallest model resumed on the largest).
#[test]
fn a_resume_keeps_the_chats_model_and_effort() {
    let words = |family, model, effort| resume_model_argv(family, model, effort).join(" ");
    assert_eq!(
        words("codex", Some("gpt-x-small"), Some("low")),
        "-m gpt-x-small -c model_reasoning_effort=low"
    );
    assert_eq!(words("codex", Some("gpt-x-small"), Some("default")), "-m gpt-x-small");
    assert_eq!(words("codex", None, Some("high")), "-c model_reasoning_effort=high");
    assert_eq!(words("codex", None, None), "");
    // Never a word that reads as another argument, or that a shell would split.
    assert_eq!(words("codex", Some("--dangerous"), Some("a b")), "");
    assert_eq!(words("codex", Some(""), Some("x;y")), "");
    // Antigravity's CLI takes the chat's own model and effort names (measured on 1.5.23).
    assert_eq!(
        words("antigravity", Some("gem-small"), Some("medium")),
        "--model gem-small --effort medium"
    );
    assert_eq!(words("antigravity", Some("orchestrator"), None), "--model orchestrator");
    // Claude Code resumes on the conversation's own model.
    assert_eq!(words("claude", Some("claude-small"), Some("low")), "");
}

#[test]
fn a_rollout_with_item_kinds_is_read_by_its_items() {
    let dir = std::env::temp_dir().join(format!("acpmux-release-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join("rollout.jsonl");
    let item = json!({"type": "response_item", "payload": {"type": "message", "role": "user",
        "content": [{"type": "input_text", "text": "hi"}],
        "internal_chat_message_metadata_passthrough": {"content_item_kinds": ["user.text"]}}});
    std::fs::write(&file, format!("{item}\n")).unwrap();
    let (len, items) = transcript_end(&file, true);
    assert_eq!(len, std::fs::metadata(&file).unwrap().len());
    assert!(items);
    assert!(!transcript_end(&file, false).1);
    assert_eq!(transcript_end(&dir.join("gone.jsonl"), true), (0, false));
    let _ = std::fs::remove_dir_all(&dir);
}
