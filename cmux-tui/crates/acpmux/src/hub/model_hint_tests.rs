use super::{hint_text, looks_like_claude_model_id};

#[test]
fn claude_model_shapes() {
    for id in [
        "claude-opus-5-5",
        "claude-sonnet-4-6",
        "claude-haiku-4-5-20251001",
        "claude-opus-4-7[1m]",
        "claude-3-5-sonnet-20241022",
        "opus",
        "sonnet[1m]",
        "haiku",
    ] {
        assert!(looks_like_claude_model_id(id), "{id}");
    }
    for name in
        ["claude-pool", "claude-pool-pipe", "claude", "claude-opus", "claude-work", "claude-"]
    {
        assert!(!looks_like_claude_model_id(name), "{name}");
    }
}

#[test]
fn harness_profile_gets_no_claude_model_suggestion() {
    let err = "unknown harness \"claude-pool\"".to_owned();
    let out = hint_text(err, "claude-pool", &[], Some("claude"));
    assert!(!out.contains("claude/claude-pool"), "{out}");
    assert!(!out.contains("is a model id"), "{out}");
    assert!(out.contains("harness profile this host does not have"), "{out}");
    assert!(out.contains("-m claude/claude-opus-5-5 -e medium"), "{out}");
    assert!(!out.contains("fable"), "{out}");
}

#[test]
fn a_missing_harness_names_its_next_step() {
    let codex = hint_text("unknown harness \"codex\"".into(), "codex", &[], None);
    assert!(codex.contains("`cmux harness install codex`"), "{codex}");
    // Installable from the Harnesses page since #69805, as codex is.
    let agy = hint_text("unknown harness \"antigravity\"".into(), "antigravity/x", &[], None);
    assert!(agy.contains("`cmux harness install antigravity`"), "{agy}");
    let gemini = hint_text("unknown harness \"gemini\"".into(), "gemini", &[], None);
    assert!(gemini.contains("`cmux harness add gemini --example gemini`"), "{gemini}");
    for (agent, next) in [
        ("grok", "`cmux harness add ID --registry`"),
        ("cursor", "`cmux harness add cursor --example cursor`"),
    ] {
        let out = hint_text(format!("unknown harness {agent:?}"), &format!("{agent}/x"), &[], None);
        assert!(out.contains(&format!("{agent:?} is not set up here")), "{out}");
        assert!(out.contains(next), "{out}");
    }
    let grok = hint_text("unknown harness \"grok\"".into(), "grok/x", &[], None);
    assert!(grok.contains("\"grok\" is not set up here"), "{grok}");
    assert!(grok.contains("`cmux harness add ID --registry`"), "{grok}");
    assert_eq!(hint_text("bad".into(), "a b", &[], None), "bad");
}

#[test]
fn real_model_id_still_suggests_claude_spelling() {
    assert!(looks_like_claude_model_id("claude-opus-5-5"));
    let hits = vec!["claude/claude-opus-5-5".to_owned()];
    let out = hint_text("unknown harness".into(), "claude-opus-5-5", &hits, Some("claude"));
    assert!(
        out.contains("\"claude-opus-5-5\" is a model id: write claude/claude-opus-5-5"),
        "{out}"
    );
}

#[test]
fn other_names_keep_the_bare_error() {
    assert_eq!(
        hint_text("unknown harness \"gpt\"".into(), "gpt", &[], None),
        "unknown harness \"gpt\""
    );
}
