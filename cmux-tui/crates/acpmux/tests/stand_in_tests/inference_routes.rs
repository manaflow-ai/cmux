//! Exercise the app's WebSocket, the session handler and both actual child-process boundaries.
//! Only the model adapters are stand-ins. No account, model request or API key is needed.
#![cfg(unix)]

#[path = "../support/app_ws.rs"]
mod app_ws;

use acpmux::config::{CMUX_MODELS_MODELS, Config, StoreMode, add_cmux_models};
use acpmux::hub::Hub;
use acpmux::rpc::method;
use cmux_cloud_client::backend::Backend;
use serde_json::{Value, json};
use std::path::Path;

const MODEL: &str = "particle-ai/particle-1";
const SECOND: &str = "particle-ai/glm-5.3-flash";
const CLAUDE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");
const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");

// Observe what reached the subprocess, then use the regular Claude stdio stand-in.
const LOCAL: &str = r#"
import json, os, runpy, sys
sys.argv = sys.argv[1:]
def flag(name):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else None
with open(os.environ["SEEN"], "a") as log:
    print(json.dumps([flag("--model"), os.getenv("ANTHROPIC_CUSTOM_HEADERS"),
        json.loads(flag("--settings")), os.getenv("ACPMUX_INFERENCE_MODE"),
        os.getenv("ACPMUX_CHIEF_OWNER_MODEL"), os.getenv("ANTHROPIC_BASE_URL")]), file=log)
runpy.run_path(sys.argv[0], run_name="__main__")
"#;

// Deliberately tolerate missing metadata, like an older ACP bridge. The daemon must refuse
// the unsupported route before session/new and preserve it on every subsequent set_model.
const CLOUD: &str = r#"
import json, os, sys
for line in sys.stdin:
    msg = json.loads(line)
    if "id" not in msg or "method" not in msg:
        continue
    method, params = msg["method"], msg.get("params", {})
    result = {}
    if method == "initialize":
        result = {"protocolVersion": 1, "agentCapabilities": {}, "authMethods": [],
            "_meta": {"acpmux": {"features": json.loads(os.environ["FEATURES"])}}}
    elif method in ("session/new", "session/set_model", "session/prompt") or (
            method == "session/set_config_option" and params.get("configId") == "model"):
        mode = params.get("_meta", {}).get("acpmux", {}).get("inferenceMode")
        with open(os.environ["SEEN"], "a") as log:
            print(json.dumps([method, params.get("modelId", params.get("value")), mode]), file=log)
        if method == "session/new":
            result = {"sessionId": str(os.getpid())}
            result["modes"] = {"currentModeId": "normal",
                "availableModes": [{"id": "normal", "name": "Normal"}]}
            # The bridge can report another chat's last model before this chat has a thread.
            if mode:
                cached = os.environ["CACHED_MODEL"]
                result["models"] = {"currentModelId": cached,
                    "availableModels": [{"modelId": cached, "name": "Cached"}]}
        elif method == "session/prompt":
            result = {"stopReason": "end_turn"}
    print(json.dumps({"jsonrpc":"2.0", "id":msg["id"], "result":result}), flush=True)
"#;

async fn connect(root: &Path, supported: bool) -> app_ws::AppWs {
    let features = if supported { json!(["inferenceMode"]) } else { json!([]) };
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", FAKE]}, "cloud-v2": {
            "argv": ["python3", "-c", CLOUD], "family": "cloud-v2", "models": [MODEL, SECOND],
            "env": {"SEEN": root.join("cloud"), "FEATURES": features.to_string(),
                "CACHED_MODEL": MODEL}
        }},
        "webAskingModes": {"fake": ["normal", "strict"], "cloud-v2": ["normal", "strict"]},
        "permissionPolicy": "approve-all"
    }))
    .unwrap();
    add_cmux_models(
        &mut cfg.harnesses,
        Some("python3".into()),
        "/fixture/cmux",
        Some(Backend::Production.platform().into()),
    );
    let local = cfg.harnesses.get_mut("cmux").unwrap();
    local.argv.splice(1..1, ["-c".into(), LOCAL.into(), CLAUDE.into()]);
    local.env.insert("SEEN".into(), root.join("local").display().to_string());
    cfg.store.mode = StoreMode::Memory;
    let hub = Hub::new(cfg.clone(), acpmux::store::open(&cfg.store, root).unwrap());
    hub.set_vm_marker_root(root.to_owned());
    app_ws::AppWs::open(&app_ws::listen(&hub).await, true).await
}

fn new_session(root: &Path, harness: &str, mode: &str) -> Value {
    json!({"cwd": root, "mcpServers": [], "_meta": {"acpmux": {
        "harness": harness, "model": MODEL, "inferenceMode": mode
    }}})
}

fn observed(path: &Path) -> Vec<Value> {
    std::fs::read_to_string(path)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect()
}

#[tokio::test]
async fn a_model_only_cloud_fork_cannot_share_unmarked_history() {
    let scratch = tempfile::tempdir().unwrap();
    let root = scratch.path();
    let mut app = connect(root, true).await;
    let new = json!({"cwd": root, "mcpServers": [], "_meta": {"acpmux": {"harness": "fake"}}});
    let reply = app.call(method::SESSION_NEW, new).await;
    let id = reply["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{reply}"));
    let prompt = json!({"sessionId": id, "prompt": [{"type": "text", "text": "earlier turns"}]});
    let answer = app.call(method::SESSION_PROMPT, prompt).await;
    assert!(answer["error"].is_null(), "{answer}");
    for model in CMUX_MODELS_MODELS {
        for prefix in ["", "claude/", "cloud-v2/claude/"] {
            let fork = json!({"sessionId": id, "mcpServers": [], "_meta": {"acpmux": {
                "live": true, "harness": "cloud-v2", "model": format!("{prefix}{model}")
            }}});
            let reply = app.call(method::SESSION_FORK, fork).await;
            assert_eq!(
                reply["error"]["message"], "Start a new chat to change the inference mode.",
                "{prefix}{model}: {reply}"
            );
        }
    }
    assert!(!root.join("cloud").exists(), "the fork started a bridge before refusing");
    let fork = json!({"sessionId": id, "mcpServers": [], "_meta": {"acpmux": {
        "live": true, "harness": "cloud-v2", "model": MODEL, "inferenceMode": "free_zdr"
    }}});
    let reply = app.call(method::SESSION_FORK, fork).await;
    assert!(reply["error"].is_null(), "{reply}");
    let cloud = observed(&root.join("cloud"));
    assert!(cloud.contains(&json!(["session/set_model", MODEL, "free_zdr"])), "{cloud:?}");
}

#[tokio::test]
async fn only_an_unstarted_cloud_chat_can_add_a_free_pin() {
    for started in [false, true] {
        let scratch = tempfile::tempdir().unwrap();
        let root = scratch.path();
        let mut app = connect(root, true).await;
        let new =
            json!({"cwd": root, "mcpServers": [], "_meta": {"acpmux": {"harness": "cloud-v2"}}});
        let reply = app.call(method::SESSION_NEW, new).await;
        let id = reply["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{reply}"));
        if started {
            let prompt = json!({"sessionId": id, "prompt": [{"type": "text", "text": "hello"}]});
            let reply = app.call(method::SESSION_PROMPT, prompt).await;
            assert!(reply["error"].is_null(), "{reply}");
        }
        let pick = json!({"sessionId": id, "modelId": MODEL,
            "_meta": {"acpmux": {"inferenceMode": "free"}}});
        let reply = app.call(method::SESSION_SET_MODEL, pick).await;
        assert_eq!(reply["error"].is_object(), started, "{reply}");
        let sent = json!(["session/set_model", MODEL, "free"]);
        assert_eq!(observed(&root.join("cloud")).contains(&sent), !started);
    }
}

#[tokio::test]
async fn the_panes_inference_choice_reaches_local_and_cloud_processes() {
    for mode in ["free", "free_zdr", "zdr"] {
        let scratch = tempfile::tempdir().unwrap();
        let root = scratch.path();
        let mut app = connect(root, true).await;
        for harness in ["cmux", "cloud-v2"] {
            let reply = app.call(method::SESSION_NEW, new_session(root, harness, mode)).await;
            let id = reply["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{reply}"));
            let prompt = json!({"sessionId": id, "prompt": [{"type": "text", "text": "hello"}]});
            let answer = app.call(method::SESSION_PROMPT, prompt).await;
            assert!(answer["error"].is_null(), "{harness} {mode}: {answer}");
            let other = if mode == "free" { "zdr" } else { "free" };
            let change = json!({"sessionId": id, "modelId": SECOND,
                "_meta": {"acpmux": {"inferenceMode": other}}});
            let refused = app.call(method::SESSION_SET_MODEL, change).await;
            assert!(refused["error"].is_object(), "{refused}");
            if harness == "cloud-v2" {
                let change = json!({"sessionId": id, "modelId": SECOND});
                let reply = app.call(method::SESSION_SET_MODEL, change).await;
                assert!(reply["error"].is_null(), "{reply}");
                let pick = json!({"sessionId": id, "configId": "model", "value": MODEL});
                let reply = app.call(method::SESSION_SET_CONFIG_OPTION, pick).await;
                assert!(reply["error"].is_null(), "{reply}");
            }
        }
        let local = observed(&root.join("local"));
        let header = format!("x-cmux-inference-mode: {mode}");
        assert_eq!(local[0][0], MODEL);
        for headers in [&local[0][1], &local[0][2]["env"]["ANTHROPIC_CUSTOM_HEADERS"]] {
            let modes: Vec<_> = headers
                .as_str()
                .unwrap()
                .lines()
                .filter(|line| line.to_ascii_lowercase().starts_with("x-cmux-inference-mode:"))
                .collect();
            assert_eq!(modes, [header.as_str()]);
        }
        let pinned = format!("{}/v1/inference/pinned", Backend::Production.platform());
        assert_eq!(local[0][2]["env"]["ANTHROPIC_BASE_URL"], pinned);
        assert_eq!(local[0][5], pinned);
        assert_eq!(local[0][2]["apiKeyHelper"], "'/fixture/cmux' auth token --inference");
        assert!(local[0][3].is_null() && local[0][4].is_null());
        let cloud = observed(&root.join("cloud"));
        assert!(
            cloud.starts_with(&[
                json!(["session/new", null, mode]),
                json!(["session/set_model", MODEL, mode]),
                json!(["session/prompt", null, null]),
            ]),
            "{cloud:?}"
        );
        assert!(cloud.contains(&json!(["session/set_model", SECOND, mode])), "{cloud:?}");
        assert!(cloud.contains(&json!(["session/set_config_option", MODEL, mode])), "{cloud:?}");
        assert!(cloud.iter().all(|row| row[0] == "session/prompt" || row[2] == mode), "{cloud:?}");
    }
}

#[tokio::test]
async fn a_cached_cloud_model_is_applied_once_when_picked_after_start() {
    let scratch = tempfile::tempdir().unwrap();
    let root = scratch.path();
    let mut app = connect(root, true).await;
    let params = json!({"cwd": root, "mcpServers": [], "_meta": {"acpmux": {
        "harness": "cloud-v2", "inferenceMode": "free"
    }}});
    let reply = app.call(method::SESSION_NEW, params).await;
    let id = reply["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{reply}"));
    for _ in 0..2 {
        let pick = json!({"sessionId": id, "modelId": MODEL});
        let reply = app.call(method::SESSION_SET_MODEL, pick).await;
        assert!(reply["error"].is_null(), "{reply}");
    }
    assert_eq!(
        observed(&root.join("cloud")),
        [json!(["session/new", null, "free"]), json!(["session/set_model", MODEL, "free"])]
    );
}

#[tokio::test]
async fn an_old_bridge_cannot_silently_drop_a_panes_inference_choice() {
    let scratch = tempfile::tempdir().unwrap();
    let root = scratch.path();
    let mut app = connect(root, false).await;
    let refused = app.call(method::SESSION_NEW, new_session(root, "cloud-v2", "zdr")).await;
    assert!(refused["error"].is_object(), "{refused}");
    assert!(!root.join("cloud").exists());
}

#[tokio::test]
async fn picking_an_inference_model_later_still_checks_the_running_bridge() {
    for supported in [false, true] {
        let scratch = tempfile::tempdir().unwrap();
        let root = scratch.path();
        let mut app = connect(root, supported).await;
        let params = json!({"cwd": root, "mcpServers": [], "_meta": {"acpmux": {
            "harness": "cloud-v2"
        }}});
        let reply = app.call(method::SESSION_NEW, params).await;
        let id = reply["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{reply}"));
        let pick = json!({"sessionId": id, "modelId": MODEL,
            "_meta": {"acpmux": {"inferenceMode": "free_zdr"}}});
        let answer = app.call(method::SESSION_SET_MODEL, pick).await;
        assert_eq!(answer["error"].is_null(), supported, "{answer}");
        let cloud = observed(&root.join("cloud"));
        let picked = json!(["session/set_model", MODEL, "free_zdr"]);
        assert_eq!(cloud.contains(&picked), supported, "{cloud:?}");
    }
}
