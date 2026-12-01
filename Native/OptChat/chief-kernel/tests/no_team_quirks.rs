//! The default Chief every cmux user gets carries no one team's setup
//! (https://github.com/manaflow-ai/cmux/issues/66314): its system prompt, in every engine
//! mode and for its subagents, names no team branch, repository, worktree script, gateway
//! or build fleet, and no person. The golden prompts (`tests/golden/*.txt`) are the
//! snapshot of that text, so they are checked too.

use chief_kernel::prompt::{Tools, subagent_system_text};
use chief_kernel::render_system;
use serde_json::json;

/// Words only the cmux team's own setup has. A rule that needs one belongs in that
/// person's profile (`optchat/person.md`) or memory, never in the default prompt.
pub const TEAM_ONLY: &[&str] = &[
    "feat-cmux-next",
    "cmuxterm-hq",
    "cmux_worktree",
    "git cow",
    "manaflow",
    // Private project names are not listed here (this repo is public): the
    // private-names check in CI reads them from the team's own repo.
    "cmux-ci",
    "glaeda",
    "#NEXT",
    "cmux classic",
    "claude-ayw",
    "--dangerously-skip-permissions",
    "/Users/cmux",
];

/// First names of people whose rules the default was tuned from.
const PEOPLE: &[&str] = &[
    "Austin", "Andrii", "Leo", "Lawrence", "Aziz", "Stanford", "Ramp",
];

fn has_word(text: &str, word: &str) -> bool {
    text.split(|c: char| !c.is_alphanumeric())
        .any(|w| w == word)
}

fn assert_generic(what: &str, text: &str) {
    for word in TEAM_ONLY {
        assert!(!text.contains(word), "{what} names team-only {word:?}");
    }
    for name in PEOPLE {
        assert!(!has_word(text, name), "{what} names {name:?}");
    }
}

#[test]
fn the_default_chief_prompt_has_no_team_quirks() {
    let profile = json!({}).to_string();
    for (engine, tools) in [
        ("claude", json!({"mode": "mcp"})),
        (
            "codex",
            json!({"mode": "cli", "chief": "/h/optchat/bin/chief"}),
        ),
        ("pi-durable", json!({"mode": "mcp"})),
    ] {
        let text = render_system(&profile, engine, &tools.to_string()).unwrap();
        assert_generic(&format!("{engine} {tools}"), &text);
    }
}

#[test]
fn every_subagent_prompt_has_no_team_quirks() {
    for tools in [
        Tools::Mcp,
        Tools::Cli("/h/optchat/bin/chief".into()),
        Tools::Cloud(vec![]),
    ] {
        let text = subagent_system_text(None, &tools);
        assert_generic(&format!("subagent {tools:?}"), &text);
    }
}

#[test]
fn the_prompt_snapshots_have_no_team_quirks() {
    let dir = format!("{}/tests/golden", env!("CARGO_MANIFEST_DIR"));
    let mut seen = 0;
    for entry in std::fs::read_dir(&dir).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().is_some_and(|e| e == "txt") {
            let text = std::fs::read_to_string(&path).unwrap();
            // The goldens render a test profile; only the shipped text is checked.
            let text = text.replace("Default project is cmux-next.", "");
            assert_generic(&path.display().to_string(), &text);
            seen += 1;
        }
    }
    assert!(seen >= 5, "found only {seen} golden prompts in {dir}");
}
