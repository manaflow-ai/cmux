use super::*;
use crate::background_cli::{Asker, Gate};
use serde_json::json;
use std::sync::{Arc, Mutex};

fn profile(value: serde_json::Value) -> HarnessProfile {
    serde_json::from_value(value).unwrap()
}

fn names(agents: &[(String, HarnessProfile)]) -> Vec<&str> {
    agents.iter().map(|(name, _)| name.as_str()).collect()
}

/// One launch ran ~25 probes in whatever order their tasks woke, Antigravity's 7 minutes in.
/// The order is now the person's: the default harness, then harnesses with chats (newest first),
/// then Antigravity, Claude and Codex, then the rest by name, the same on every run.
#[test]
fn the_person_s_harnesses_take_the_gate_first() {
    // The catalog's order (a BTreeMap: by name).
    let agents: Vec<(String, HarnessProfile)> = [
        ("acme", json!({"argv": ["acme-acp"]})),
        ("antigravity", json!({"argv": ["agy", "acp"]})),
        ("claude-acp", json!({"argv": ["claude-agent-acp"], "family": "claude"})),
        ("codex-app-server", json!({"argv": ["codex-app-server"], "family": "codex"})),
        ("cursor", json!({"argv": ["cursor-agent", "acp"]})),
        ("gemini-next", json!({"argv": ["other-acp"]})),
        ("hermes", json!({"argv": ["hermes", "acp"]})),
        ("omp", json!({"argv": ["omp", "acp"], "family": "omp"})),
        ("zeta", json!({"argv": ["zeta-acp"]})),
    ]
    .into_iter()
    .map(|(name, value)| (name.to_owned(), profile(value)))
    .collect();
    let used = HashMap::from([("hermes".to_owned(), 5), ("cursor".to_owned(), 9)]);
    let ordered = probe_order(agents.clone(), Some("zeta"), &used);
    assert_eq!(
        names(&ordered),
        [
            "zeta",
            "cursor",
            "hermes",
            "antigravity",
            "claude-acp",
            "codex-app-server",
            "acme",
            "gemini-next",
            "omp"
        ]
    );
    // Deterministic: the same order out whatever order they came in.
    let mut reversed = agents;
    reversed.reverse();
    let again = probe_order(reversed, Some("zeta"), &used);
    assert_eq!(names(&again), names(&ordered));

    // No default, no chats: Antigravity, Claude and Codex lead.
    let plain = probe_order(
        vec![
            ("acme".to_owned(), profile(json!({"argv": ["acme-acp"]}))),
            ("agy".to_owned(), profile(json!({"argv": ["agy", "acp"]}))),
        ],
        None,
        &HashMap::new(),
    );
    assert_eq!(names(&plain), ["agy", "acme"]);
}

/// Every probe of a sweep wakes on the same event, so which reached the gate first was a race.
/// With turns, they queue in the sweep's order whatever order their tasks get there in.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn probes_queue_at_the_gate_in_their_turns_order() {
    let gate = Arc::new(Gate::new(1));
    let held = gate.slot(Asker::Background).await.expect("a free slot");
    let mut turns = Turns::default();
    let all: Vec<Turn> = (0..6).map(|_| turns.next()).collect();
    let order = Arc::new(Mutex::new(Vec::new()));
    let mut handles = Vec::new();
    // Spawned last first, and the later a turn, the sooner its task reaches the gate.
    for (i, turn) in all.into_iter().enumerate().rev() {
        let (gate, order) = (gate.clone(), order.clone());
        handles.push(tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(5 * (6 - i as u64))).await;
            if i == 2 {
                // A probe whose task ends before the gate holds nobody up.
                drop(turn);
                return;
            }
            let _slot = turn.slot_in(&gate, Asker::Background).await;
            order.lock().unwrap().push(i);
            tokio::task::yield_now().await;
        }));
    }
    // Every probe is queued behind the held slot (the last one's turn came through).
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    assert!(order.lock().unwrap().is_empty());
    drop(held);
    for handle in handles {
        handle.await.unwrap();
    }
    assert_eq!(*order.lock().unwrap(), [0, 1, 3, 4, 5]);
}

/// The picker refreshes the tab it shows (`_acpmux/models {refresh: true, harnesses}`): only that
/// harness is asked again, never every harness's CLI at once (~25 on one Mac).
#[tokio::test]
async fn a_refresh_naming_one_harness_probes_only_that_one() {
    let script = r#"
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    m, i = msg.get("method"), msg.get("id")
    if i is None:
        continue
    if m == "initialize":
        result = {"protocolVersion": 1, "agentCapabilities": {}, "authMethods": []}
    elif m == "session/new":
        result = {"sessionId": "s1", "models": {"availableModels": [{"modelId": "m1", "name": "M1"}], "currentModelId": "m1"}}
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": i, "result": result}), flush=True)
"#;
    let mut cfg: crate::config::Config = serde_json::from_value(json!({"harnesses": {
        "alpha": {"argv": ["python3", "-c", script]},
        "beta": {"argv": ["python3", "-c", script]},
    }}))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = crate::hub::Hub::new(cfg, store);
    hub.refresh_models_of(std::collections::BTreeSet::from(["alpha".to_owned()])).await;
    let ids: Vec<String> = hub
        .model_lists
        .acp_list("alpha")
        .expect("alpha probed")
        .models
        .into_iter()
        .map(|m| m.0)
        .collect();
    assert_eq!(ids, ["m1"]);
    assert!(hub.model_lists.acp_list("beta").is_none(), "beta was not asked");
}

/// A person's probe takes no slot and waits on no turn but the one before it.
#[tokio::test]
async fn a_person_s_turn_takes_no_slot() {
    let gate = Gate::new(1);
    let _held = gate.slot(Asker::Background).await;
    let mut turns = Turns::default();
    let (first, second) = (turns.next(), turns.next());
    assert!(first.slot_in(&gate, Asker::Person).await.is_none());
    assert!(second.slot_in(&gate, Asker::Person).await.is_none());
}
