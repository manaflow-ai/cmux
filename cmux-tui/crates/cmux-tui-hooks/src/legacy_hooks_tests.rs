use std::fs;

use serde_json::{Value, json};

use super::*;
use crate::installed_commands_tests::installed_commands;
use crate::resume_offer::needs_offer;
use crate::tests::context;
use crate::{COMMAND_MARKER, PROVIDERS, provider_status};

/// What an older build wrote to `~/.gemini/config/hooks.json` (2026-12-04 on
/// Lawrence's Mac), beside a group of the person's own.
fn legacy_antigravity_config() -> Value {
    let mut group = serde_json::Map::new();
    for event in
        ["SessionStart", "PreInvocation", "Stop", "turn-completion", "Notification", "SessionEnd"]
    {
        group.insert(
            event.into(),
            json!([{"command": format!("cmux-tui-hook antigravity {event}"), "timeout": 10, "type": "command"}]),
        );
    }
    json!({
        "cmux": group,
        "mine": {"Stop": [{"command": "say done", "type": "command"}]},
    })
}

#[cfg(unix)]
#[test]
fn a_legacy_antigravity_config_reads_partial_and_is_rewritten_keeping_the_persons_hooks() {
    let root = tempfile::tempdir().unwrap();
    let context = context(root.path());
    let provider = PROVIDERS.iter().copied().find(|p| p.id == "antigravity").unwrap();
    let path = context.provider_path(provider);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let legacy = legacy_antigravity_config();
    fs::write(&path, serde_json::to_vec_pretty(&legacy).unwrap()).unwrap();

    // Hooks that cannot run are not "installed".
    assert_eq!(provider_status(provider, &path, false).unwrap().0, "partial");

    assert!(refresh_with_context("antigravity", &context), "the legacy commands are rewritten");
    let root_after: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(root_after["mine"], legacy["mine"], "the person's own hooks are kept");
    let commands = installed_commands(provider, &path);
    assert!(commands.iter().any(|command| command == "say done"));
    for command in commands.iter().filter(|command| *command != "say done") {
        assert!(command.contains(COMMAND_MARKER), "{command}");
        assert!(command.contains("CMUX_TUI_HOOK"), "{command}");
    }
    assert_eq!(provider_status(provider, &path, false).unwrap().0, "installed");
    assert!(context.installed_helper().is_file(), "the refresh installs the helper too");
    assert!(!needs_offer("antigravity", &context), "nothing left to offer");
    // Idempotent: a current config is left alone.
    assert!(!refresh_with_context("antigravity", &context));
}

#[cfg(unix)]
#[test]
fn legacy_kimi_and_rovo_dev_configs_are_rewritten() {
    let root = tempfile::tempdir().unwrap();
    let context = context(root.path());
    let legacy = [
        (
            "kimi",
            "model = \"k2\"\n\n# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f begin\n[[hooks]]\nevent = \"Stop\"\ncommand = \"cmux-tui-hook kimi Stop\"\ntimeout = 5\n\n# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f end\n",
        ),
        (
            "rovodev",
            "theme: dark\n\n# cmux hooks rovodev begin\neventHooks:\n  events:\n    - name: on_complete\n      commands:\n        - command: \"cmux-tui-hook rovodev on_complete\"\n# cmux hooks rovodev end\n",
        ),
    ];
    for (id, content) in legacy {
        let provider = PROVIDERS.iter().copied().find(|p| p.id == id).unwrap();
        let path = context.provider_path(provider);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, content).unwrap();
        assert_eq!(provider_status(provider, &path, false).unwrap().0, "partial", "{id}");
        assert!(refresh_with_context(id, &context), "{id}");
        let after = fs::read_to_string(&path).unwrap();
        assert!(!holds_legacy_helper(provider, &after), "{id}: {after}");
        assert!(
            after.starts_with(content.lines().next().unwrap()),
            "{id} keeps the person's settings"
        );
        assert_eq!(provider_status(provider, &path, false).unwrap().0, "installed", "{id}");
        assert!(!refresh_with_context(id, &context), "{id}: idempotent");
    }
}

#[test]
fn a_config_without_legacy_commands_is_never_touched() {
    let root = tempfile::tempdir().unwrap();
    let context = context(root.path());
    // Absent config: nothing to refresh, nothing written.
    assert!(!refresh_with_context("antigravity", &context));
    let provider = PROVIDERS.iter().copied().find(|p| p.id == "antigravity").unwrap();
    assert!(!context.provider_path(provider).exists());
    // A provider whose commands were always right is never matched.
    let gemini = PROVIDERS.iter().copied().find(|p| p.id == "gemini").unwrap();
    assert!(!holds_legacy_helper(gemini, "\"cmux-tui-hook gemini Stop\""));
    // Unknown ids are ignored.
    assert!(!refresh_with_context("nope", &context));
}
