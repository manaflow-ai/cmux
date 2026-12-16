//! The agent mark table (design/agent-icons/manifest.json): Claude Code and Codex
//! draw the Claude spark and the OpenAI logo by default, and their own app marks
//! only while official agent icons are on (Austin, 2026-12-15: the Mac keeps the
//! old marks unless a person opts in).

use super::{brand_for, official_brand_for};

#[test]
fn brand_default_marks_are_the_claude_spark_and_the_openai_logo() {
    assert_eq!(brand_for("claude"), Some("claude"));
    assert_eq!(brand_for("acp:claude-code"), Some("claude"));
    assert_eq!(brand_for("claudecode"), Some("claude"));
    assert_eq!(brand_for("/usr/local/bin/codex"), Some("openai"));
    assert_eq!(brand_for("codex-acp"), Some("openai"));
    assert_eq!(brand_for("claude-model"), Some("claude"));
}

#[test]
fn brand_official_marks_switch_only_the_agents_own_ids() {
    assert_eq!(official_brand_for("Claude"), Some("claudecode"));
    assert_eq!(official_brand_for("acp:claude"), Some("claudecode"));
    assert_eq!(official_brand_for("claude-sr"), Some("claudecode"));
    assert_eq!(official_brand_for("/usr/local/bin/codex"), Some("codex"));
    assert_eq!(official_brand_for("codex-acp"), Some("codex"));
    // A Claude model's spark, the OpenAI provider and ChatGPT keep their marks.
    assert_eq!(official_brand_for("claude-model"), Some("claude"));
    assert_eq!(official_brand_for("openai"), Some("openai"));
    assert_eq!(official_brand_for("chatgpt"), Some("openai"));
    // Everything else resolves as brand_for does, ids known to have no mark included.
    assert_eq!(official_brand_for("cursor-agent"), Some("cursor"));
    assert_eq!(official_brand_for("campfire"), None);
    assert_eq!(official_brand_for(""), None);
}
