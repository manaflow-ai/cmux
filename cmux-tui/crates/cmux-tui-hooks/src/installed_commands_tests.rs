use std::fs;
use std::path::Path;

use serde_json::Value;

use crate::tests::context;
use crate::{Action, Format, PROVIDERS, Plan, Provider, atomic_write, run_with_context};

/// Every `command` string of a provider's installed config, in file order.
pub(crate) fn installed_commands(provider: Provider, path: &Path) -> Vec<String> {
    let text = fs::read_to_string(path).unwrap();
    match provider.format {
        // `- command: "<the command, escaped as a JSON string>"`
        Format::RovoYaml => text
            .lines()
            .filter_map(|line| line.trim().strip_prefix("- command: "))
            .map(|quoted| serde_json::from_str::<String>(quoted).unwrap())
            .collect(),
        Format::KimiToml => {
            let root: toml::Value = toml::from_str(&text).unwrap();
            root["hooks"]
                .as_array()
                .unwrap()
                .iter()
                .map(|hook| hook["command"].as_str().unwrap().to_owned())
                .collect()
        }
        _ => {
            fn collect(value: &Value, out: &mut Vec<String>) {
                match value {
                    Value::Object(map) => {
                        for (key, value) in map {
                            match (key.as_str(), value) {
                                ("command", Value::String(command)) => out.push(command.clone()),
                                _ => collect(value, out),
                            }
                        }
                    }
                    Value::Array(values) => values.iter().for_each(|value| collect(value, out)),
                    _ => {}
                }
            }
            let mut out = Vec::new();
            collect(&serde_json::from_str(&text).unwrap(), &mut out);
            out
        }
    }
}

/// The class of the agy regression: every installed hook command of every
/// provider whose config holds shell commands must reach the helper a cmux
/// terminal exports in `CMUX_TUI_HOOK`, with no `cmux-tui-hook` on PATH (no
/// cmux install puts one there). Antigravity, Rovo Dev and Kimi named the
/// helper by bare name: `command not found`, so their agents never reported a
/// turn's end and never notified.
#[cfg(unix)]
#[test]
fn every_installed_hook_command_runs_the_terminals_helper() {
    let root = tempfile::tempdir().unwrap();
    let log = root.path().join("calls.log");
    let recorder = root.path().join("terminal helper/cmux-tui-hook");
    fs::create_dir_all(recorder.parent().unwrap()).unwrap();
    atomic_write(
        &recorder,
        format!("#!/bin/sh\nprintf '%s %s\\n' \"$1\" \"$2\" >> '{}'\n", log.display()).as_bytes(),
        Some(0o755),
    )
    .unwrap();
    let mut context = context(root.path());
    // Muse runs the installed helper by absolute path (it clears the hook
    // environment): the installed copy records too.
    context.helper_source = Some(recorder.clone());
    let command_providers = PROVIDERS.iter().copied().filter(|provider| {
        !matches!(provider.format, Format::Plugin { .. } | Format::HermesPlugin { .. })
    });
    let mut checked = Vec::new();
    for provider in command_providers {
        let plan = Plan { action: Action::Install, providers: vec![provider.id.into()] };
        let result = run_with_context(&plan, &context);
        assert!(!result.failed, "{}: {}", provider.id, result.value);
        let commands = installed_commands(provider, &context.provider_path(provider));
        assert!(!commands.is_empty(), "{}: no commands installed", provider.id);
        let _ = fs::remove_file(&log);
        for command in &commands {
            let status = std::process::Command::new("/bin/sh")
                .arg("-c")
                .arg(command)
                .env_clear()
                .env("PATH", "/usr/bin:/bin")
                .env("HOME", &context.home)
                .env("CMUX_TUI_HOOK", &recorder)
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status()
                .unwrap();
            assert!(status.success(), "{}: `{command}` exited {status}", provider.id);
        }
        let calls = fs::read_to_string(&log).unwrap_or_default();
        for event in provider.events {
            assert!(
                calls.lines().any(|line| line == format!("{} {event}", provider.id)),
                "{}: the {event} hook never reached the terminal's helper; commands: {commands:#?}",
                provider.id,
            );
        }
        checked.push(provider.id);
    }
    for id in ["antigravity", "rovodev", "kimi", "gemini", "codex", "claude", "muse"] {
        assert!(checked.contains(&id), "{id} was not checked: {checked:?}");
    }
}
