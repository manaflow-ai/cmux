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
    // The person turned them on already: cmux repairs them, it does not offer them again.
    assert!(!needs_offer("antigravity", &context));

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

#[test]
fn only_cmuxs_own_part_of_a_config_counts_as_legacy() {
    let root = tempfile::tempdir().unwrap();
    let context = context(root.path());
    // The person's own hook calls the helper by name, outside cmux's block.
    let kimi = PROVIDERS.iter().copied().find(|p| p.id == "kimi").unwrap();
    let own = "[[hooks]]\nevent = \"Stop\"\ncommand = \"cmux-tui-hook kimi Stop\"\n";
    assert!(!holds_legacy_helper(kimi, own));
    let path = context.provider_path(kimi);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, own).unwrap();
    assert!(!refresh_with_context("kimi", &context), "a person's own hook is never rewritten");
    assert_eq!(fs::read_to_string(&path).unwrap(), own);
    // Antigravity: a group of the person's own is not cmux's.
    let agy = PROVIDERS.iter().copied().find(|p| p.id == "antigravity").unwrap();
    let mine = json!({"mine": {"Stop": [{"command": "cmux-tui-hook antigravity Stop"}]}});
    assert!(!holds_legacy_helper(agy, &mine.to_string()));
    assert!(holds_legacy_helper(agy, &legacy_antigravity_config().to_string()));
}

#[cfg(unix)]
#[test]
fn a_repair_cmux_starts_never_takes_a_helper_from_path() {
    let root = tempfile::tempdir().unwrap();
    let mut context = context(root.path());
    // `context` found a helper (as a PATH lookup would); this binary has none beside it.
    let bin = root.path().join("bin");
    fs::create_dir_all(&bin).unwrap();
    context.helper_launcher = Some(bin.join("cmux-tui"));
    let context = context.with_bundled_helper_only();
    assert_eq!(context.helper_source, None, "only a helper beside this binary is taken");
    // One beside it is.
    let beside = bin.join("cmux-tui-hook");
    fs::write(&beside, "#!/bin/sh\nexit 0\n").unwrap();
    use std::os::unix::fs::PermissionsExt as _;
    fs::set_permissions(&beside, fs::Permissions::from_mode(0o755)).unwrap();
    let mut again = crate::tests::context(root.path());
    again.helper_launcher = Some(bin.join("cmux-tui"));
    assert_eq!(again.with_bundled_helper_only().helper_source, Some(beside));
}

#[test]
fn another_agents_start_starts_no_check() {
    // Not a provider an older installer wrote: returns before any read or thread.
    for id in ["gemini", "claude", "codex", "nope"] {
        assert!(!refresh_legacy_hooks(id), "{id}");
    }
}
