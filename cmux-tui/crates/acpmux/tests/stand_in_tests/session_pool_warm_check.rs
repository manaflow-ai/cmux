//! The pool never hands a chat a warmed agent whose model route fails (`hub/pool/start.rs`
//! `warm_claude`).

#![cfg(unix)]

use crate::session_pool::{Daemon, taken};
use serde_json::json;

/// A pooled Claude Code whose warm call answers with its own API error (its route cannot reach
/// the model: "Your account can't receive replies") is ended, never handed to a chat: the
/// person's create starts cold on a fresh agent instead of taking one whose first turn retries
/// for minutes and fails (12-18, a phone chat).
#[tokio::test(flavor = "multi_thread")]
async fn a_pooled_claude_whose_warm_call_is_an_api_error_is_never_handed_out() {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");
    let fakeb = json!({"kind": "claude-stdio", "family": "claude", "argv": ["python3", fake],
        "env": {"FAKE_CLAUDE_SIDE_ANSWER": "(API error: Your account can't receive replies from Claude right now.)"}});
    let daemon = Daemon::with_fakeb_proven("warmerr", &fakeb);
    let mut rpc = daemon.rpc().await;
    rpc.prove().await;
    let hint = json!({"harness": "fakeb", "cwd": daemon.home, "wait": true});
    assert_eq!(rpc.call("_acpmux/prewarm", hint).await["accepted"], true);
    let status = rpc.call("_acpmux/status", json!({})).await;
    let ready = status["pool"]["entries"]
        .as_array()
        .unwrap()
        .iter()
        .any(|e| e["harness"] == "fakeb" && e["state"] == "ready");
    assert!(!ready, "an agent whose warm call failed was pooled: {status}");
    let created = rpc.call("session/new",
        json!({"cwd": daemon.home, "mcpServers": [], "_meta": {"acpmux": {"harness": "fakeb"}}})).await;
    let id = created["sessionId"].as_str().expect("session id");
    assert!(!taken(&daemon, id), "{created}");
    assert_eq!(created["_meta"]["acpmux"]["startPool"], "cold", "{created}");
}
