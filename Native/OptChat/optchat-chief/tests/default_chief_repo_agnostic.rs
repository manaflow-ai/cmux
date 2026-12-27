//! Issue 74414: the default Chief a new user gets works in the user's own
//! repository. Nothing cmux ships to a fresh Chief (the system prompts, the
//! default profile, the built-in skills and tool packs, the tool descriptions)
//! may point it at cmux's own repository, its maintainers' checkout, branch,
//! build fleet or scripts: a new user's "send Claude on X" must not land in
//! cmux's source or file issues there. And when it does not know the user's
//! repository, the Chief asks for it instead of guessing.
//!
//! A person's own profile, AGENTS.md and memory are theirs and are not
//! checked here (`default_chief_keeps_existing.rs` keeps them byte for byte).

use chief_kernel::prompt::{self as kernel, Tools};
use optchat_chief::{prompt, skills, toolpacks};
use serde_json::json;

/// Text that ties a Chief to cmux's own development: its GitHub org and
/// repositories, the maintainers' repo and checkout paths, the dev branch, the
/// build fleet and the dev-build scripts.
const FORBIDDEN: [&str; 11] = [
    "manaflow",
    "cmuxterm-hq",
    "feat-cmux-next",
    "cmux-ci",
    "build-fleet",
    "glaeda",
    "~/work/cmux",
    "~/fun/cmux",
    "dev-backend.sh",
    "reload.sh",
    "cmux-platform",
];

/// The one allowed mention, word for word: What's New links a highlight to the
/// cmux pull request the release notes name (it is about the cmux app the
/// user runs, never a place to send work).
const WHATS_NEW_LINK: &str = "`https://github.com/manaflow-ai/cmux/pull/<pr>`";

/// The other: cmux-native-pane fetches the pane SDK (one folder, read only, into a cache) from the
/// commit the running cmux was built from. The skill names the repository once, in this line.
const PANE_SDK_SOURCE: &str = "SDK_REPO=manaflow-ai/cmux\n";

fn assert_repo_agnostic(what: &str, text: &str) {
    let text = text
        .replace(WHATS_NEW_LINK, "")
        .replace(PANE_SDK_SOURCE, "");
    let lower = text.to_lowercase();
    for word in FORBIDDEN {
        if let Some(at) = lower.find(word) {
            let start = lower[..at].rfind('\n').map_or(0, |i| i + 1);
            let end = lower[at..].find('\n').map_or(lower.len(), |i| at + i);
            panic!(
                "{what} ships cmux-specific text {word:?} to every new Chief: {:?}",
                &text[start..end]
            );
        }
    }
}

/// Every system text a default Chief and its subagents run with, for each way
/// a turn reaches its tools, with the default profile and with none.
fn shipped_prompts() -> Vec<(String, String)> {
    let mut out = Vec::new();
    let person = json!({"person": prompt::DEFAULT_PERSON}).to_string();
    let default_record =
        json!({"record": {"display_name": "Chief", "is_default": true}}).to_string();
    let tool_modes = [
        ("claude", json!({"mode": "mcp"})),
        (
            "claude",
            json!({"mode": "mcp", "profile_tool": true, "chiefs_tool": true}),
        ),
        (
            "codex",
            json!({"mode": "cli", "chief": "/h/optchat/bin/chief"}),
        ),
        (
            "pi-durable",
            json!({"mode": "cloud", "offered": ["send", "reply", "react", "stop", "spawn", "tell", "sleep", "zoom", "date"]}),
        ),
    ];
    for profile in ["{}", person.as_str(), default_record.as_str()] {
        for (engine, tools) in &tool_modes {
            let text = chief_kernel::render_system(profile, engine, &tools.to_string()).unwrap();
            out.push((
                format!("the Chief prompt ({engine}, {tools}, {profile})"),
                text,
            ));
        }
    }
    for tools in [
        Tools::Mcp,
        Tools::Cli("/h/optchat/bin/chief".into()),
        Tools::Cloud(vec!["send".into(), "spawn".into()]),
    ] {
        out.push((
            format!("the subagent prompt ({tools:?})"),
            kernel::subagent_system_text(Some(prompt::DEFAULT_PERSON), &tools),
        ));
    }
    out.push((
        "the compactor prompt".into(),
        kernel::compactor_system_text(),
    ));
    out.push(("CLAUDE.md".into(), kernel::claude_md(None)));
    out.push(("the turn checks".into(), chief_kernel::TURN_CHECKS.into()));
    for subagent in [false, true] {
        out.push((
            format!("the tool descriptions (subagent: {subagent})"),
            chief_kernel::tools::tool_list(subagent, &|_| true).to_string(),
        ));
    }
    out
}

#[test]
fn nothing_shipped_to_a_new_chief_points_at_cmuxs_own_repository() {
    assert_repo_agnostic("the default profile (person.md)", prompt::DEFAULT_PERSON);
    for (what, text) in shipped_prompts() {
        assert_repo_agnostic(&what, &text);
    }
    for &(name, text) in skills::BUILTIN.iter() {
        assert_repo_agnostic(&format!("the built-in skill {name}"), text);
    }
    for &(name, pack, skill) in toolpacks::BUILTIN.iter() {
        assert_repo_agnostic(&format!("the tool pack {name} (pack.toml)"), pack);
        assert_repo_agnostic(&format!("the tool pack {name} (SKILL.md)"), skill);
    }
    for &(name, file, script) in toolpacks::BUILTIN_SCRIPTS.iter() {
        assert_repo_agnostic(&format!("the tool pack {name} script {file}"), script);
    }
}

#[test]
fn the_guard_catches_a_cmux_repo_mention() {
    for bad in [
        "File an issue on manaflow-ai/cmux.",
        "Work in ~/fun/cmuxterm-hq.",
        "Push to feat-cmux-next.",
        "Run `cmux-ci test`.",
    ] {
        let caught = std::panic::catch_unwind(|| assert_repo_agnostic("probe", bad));
        assert!(caught.is_err(), "{bad:?} was not caught");
    }
    assert_repo_agnostic("probe", &format!("Link it ({WHATS_NEW_LINK})."));
    assert_repo_agnostic(
        "probe",
        &format!("{PANE_SDK_SOURCE}git fetch origin \"$COMMIT\""),
    );
    for bad in [
        "SDK_REPO=manaflow-ai/cmux-platform",
        "Clone https://github.com/manaflow-ai/cmux and fix it.",
    ] {
        let caught = std::panic::catch_unwind(|| assert_repo_agnostic("probe", bad));
        assert!(caught.is_err(), "{bad:?} was not caught");
    }
}

/// Whitespace runs as one space, so a rule reads the same however it wraps.
fn flat(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[test]
fn the_chief_asks_for_the_repository_when_it_does_not_know_it() {
    for (engine, tools) in [
        ("claude", r#"{"mode": "mcp"}"#),
        (
            "codex",
            r#"{"mode": "cli", "chief": "/h/optchat/bin/chief"}"#,
        ),
    ] {
        let text = flat(&chief_kernel::render_system("{}", engine, tools).unwrap());
        for rule in [
            "cmux is the app you run in, not their project",
            "never guess: ask in one line which repository or folder the work is in",
            "ask which repository or folder in one line before you start, never guess one and never use cmux's own source",
            "unless the user asks for one or names one, and then only in their repository",
            "A write goes only where the user's work is",
        ] {
            assert!(
                text.contains(rule),
                "the {engine} Chief prompt lost {rule:?}"
            );
        }
    }
    let send = skills::BUILTIN
        .iter()
        .find(|(name, _)| *name == "send-agents")
        .map(|(_, text)| flat(text))
        .unwrap();
    for rule in [
        "cmux is the app you run in, not their project",
        "ask in one line which repository or folder the work is in",
        "and only in the repository the work is in",
    ] {
        assert!(send.contains(rule), "send-agents lost {rule:?}");
    }
}
