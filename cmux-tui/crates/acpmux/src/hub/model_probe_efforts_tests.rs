use super::*;

#[test]
fn the_walk_asks_for_every_listed_model_but_the_running_one() {
    let options = [json!({
        "id": "model", "category": "model", "type": "select", "currentValue": "opencode/big-pickle",
        "options": [
            {"value": "opencode/big-pickle", "name": "Big Pickle"},
            {"value": "openrouter/openai/gpt-5.5", "name": "GPT-5.5"},
        ],
    })];
    assert_eq!(listed_models(&options), ["openrouter/openai/gpt-5.5"]);
    assert!(walks_models("opencode"));
    assert!(!walks_models("claude"));
}

fn on_path(names: &'static [&'static str]) -> impl Fn(&str) -> Option<String> {
    move |name| names.contains(&name).then(|| format!("/opt/bin/{name}"))
}

/// The 2026-12-13 live sweep: OpenRouter answered levels for 217 of its 352 models once each was
/// selected, but its profile's family is `openrouter` (and Copilot's through OpenCode is
/// `github-copilot`), so a walk gated on the family `opencode` skipped both. What the probe runs
/// decides: OpenCode's own `acp`.
#[test]
fn opencode_backed_provider_harnesses_are_walked() {
    let found = crate::config::discover_harnesses_from(None, &on_path(&["opencode"]));
    for name in ["opencode", "openrouter", "github-copilot"] {
        let profile = found.get(name).unwrap_or_else(|| panic!("{name} discovered"));
        assert!(probe_walks(name, profile), "{name}: runs {:?} and is not walked", profile.argv);
    }
}

/// pi-acp 0.0.36 names the levels of the model it runs alone: Opus 5.5 low..max, Opus 4.x and Haiku
/// 4.5 off and minimal besides. Switching a model on its throwaway session persists nothing (pi's RPC
/// `set_model` calls `setModel` without `persist`), so its probe walks it too.
#[test]
fn pi_is_walked() {
    let found = crate::config::discover_harnesses_from(None, &on_path(&["pi", "pi-acp"]));
    let pi = found.get("pi").expect("pi discovered");
    assert!(probe_walks("pi", pi));
}

/// A harness whose model switch may be the person's saved default is never walked.
#[test]
fn other_harnesses_are_not_walked() {
    let found = crate::config::discover_harnesses_from(
        None,
        &on_path(&["gemini", "claude", "kiro-cli", "grok", "copilot"]),
    );
    for (name, profile) in &found {
        assert!(!probe_walks(name, profile), "{name} ({:?}) is walked", profile.argv);
    }
}

/// A stand-in pi-acp: `session/new` runs Opus 5.5 (low..max); selecting Haiku 4.5 answers its own
/// `thought_level` levels with `off` and `minimal`, as the real adapter does.
const FAKE_PI: &str = r#"
import json, sys
levels = {"anthropic/claude-opus-5-5": ["low", "medium", "high", "xhigh", "max"],
          "anthropic/claude-haiku-4-5": ["off", "minimal", "low", "medium", "high"]}
def options(model):
    return [{"type": "select", "id": "model", "category": "model", "currentValue": model,
             "options": [{"value": m, "name": m} for m in levels]},
            {"type": "select", "id": "thought_level", "category": "thought_level", "currentValue": "low",
             "options": [{"value": v, "name": "Thinking: " + v} for v in levels[model]]}]
for line in sys.stdin:
    msg = json.loads(line)
    if "id" not in msg:
        continue
    params = msg.get("params") or {}
    if msg["method"] == "session/set_config_option":
        result = {"configOptions": options(params["value"])}
    else:
        result = {}
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": result}) + "\n")
    sys.stdout.flush()
"#;

#[tokio::test]
async fn the_walk_reads_pi_levels_per_model() {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("fake_pi.py");
    std::fs::write(&script, FAKE_PI).unwrap();
    let profile: crate::config::HarnessProfile =
        serde_json::from_value(json!({"argv": ["/usr/bin/env", "python3", script]})).unwrap();
    let (inbound, _rx) = tokio::sync::mpsc::channel(16);
    let tap: crate::agent::Tap = std::sync::Arc::new(|_, _, _| true);
    let child = crate::agent::ChildAgent::spawn("pi", &profile, dir.path(), inbound, tap)
        .await
        .expect("the stand-in agent starts");
    let session_new = json!({
        "sessionId": "s1",
        "configOptions": [{
            "type": "select", "id": "model", "category": "model",
            "currentValue": "anthropic/claude-opus-5-5",
            "options": [
                {"value": "anthropic/claude-opus-5-5", "name": "Opus 5.5"},
                {"value": "anthropic/claude-haiku-4-5", "name": "Haiku 4.5"},
            ],
        }],
    });
    let walked = walk(&child, &session_new).await;
    child.kill().await;
    assert_eq!(
        walked.get("anthropic/claude-haiku-4-5").map(Vec::as_slice),
        Some(&["off", "minimal", "low", "medium", "high"].map(str::to_owned)[..]),
    );
}
