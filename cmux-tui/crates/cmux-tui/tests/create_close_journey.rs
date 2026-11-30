//! Lifecycle journey: create and close workspaces and tabs as the app drives them
//! (lifecycle-flows-audit part 5, Leo 2026-11-30: "there's prob a lot more lifecycle flows we need
//! to audit and just have down pat for everybody").
//!
//! PROBE: prints reply shapes; assertions follow.

#![cfg(unix)]

use crate::fault_support;

use std::time::Duration;

use fault_support::{FaultDir, NO_MAINTENANCE, Owner, request, v2};
use serde_json::json;

const READY_BOUND: Duration = Duration::from_secs(45);

#[test]
fn probe_shapes() {
    let dir = FaultDir::new("create-close-journey");
    let owner = Owner::start(&dir, "ccj", &[NO_MAINTENANCE], READY_BOUND);
    let s = dir.socket();
    let raw = |op: &str, p: serde_json::Value, k: &str| {
        let mut scoped = json!({"machine": "current", "session": "current"});
        for (n, v) in p.as_object().into_iter().flatten() {
            scoped[n] = v.clone();
        }
        let mut m = json!({"protocol": "cmux.protocol/2", "type": "request", "id": k,
                           "operation": op, "params": scoped});
        // Same rule as fault_support::v2: reads carry no idempotency_key.
        if ![".list", ".get", ".show", ".status"].iter().any(|x| op.ends_with(x)) {
            m["idempotency_key"] = json!(k);
        }
        let r = request(&s, m, Duration::from_secs(30));
        eprintln!("PROBE {op} {k} => {}", r.clone().unwrap_or_default());
        r.unwrap_or_default()
    };
    eprintln!("PROBE list0 {}", owner.data(json!({"cmd": "list-workspaces"})));
    let a = raw("workspace.create", json!({"name": "a", "initial_content": "terminal"}), "c-a");
    let a = a["result"]["value"]["workspace_id"].as_str().unwrap().to_string();
    let b = raw("workspace.create", json!({"name": "b", "initial_content": "empty"}), "c-b");
    let b = b["result"]["value"]["workspace_id"].as_str().unwrap().to_string();
    raw("workspace.create", json!({"name": "a", "initial_content": "terminal"}), "c-a");
    eprintln!("PROBE list1 {}", owner.data(json!({"cmd": "list-workspaces"})));
    raw("workspace.list", json!({}), "wl");
    raw("tab.list", json!({"workspace": a}), "tl-a");
    raw("tab.list", json!({"workspace": b}), "tl-b");
    let t = raw("tab.create_terminal", json!({"workspace": b, "name": "t1"}), "tc-b");
    raw("tab.create_browser", json!({"workspace": b, "url": "about:blank"}), "tb-b");
    raw("tab.list", json!({"workspace": b}), "tl-b2");
    let tid = t["result"]["value"]["tab_id"].as_str().map(str::to_string);
    eprintln!("PROBE tid {tid:?}");
    let tabs = raw("tab.list", json!({"workspace": a}), "tl-a2");
    let first = tabs["result"]["value"]
        .as_array()
        .or_else(|| tabs["result"]["value"]["tabs"].as_array())
        .and_then(|r| r.first().cloned());
    if let Some(first) = first {
        let id = first["id"].as_str().unwrap().to_string();
        raw("tab.close", json!({"tab": id}), "tx-a-last");
        raw("tab.close", json!({"tab": id}), "tx-a-last");
        raw("tab.close", json!({"tab": id}), "tx-a-last-newkey");
        raw("tab.list", json!({"workspace": a}), "tl-a3");
    }
    raw("workspace.focus", json!({"workspace": b}), "wf-b");
    raw("workspace.close", json!({"workspace": b, "report_closed_ids": true}), "wx-b");
    raw("workspace.close", json!({"workspace": b}), "wx-b");
    raw("workspace.close", json!({"workspace": b}), "wx-b-new");
    eprintln!("PROBE list2 {}", owner.data(json!({"cmd": "list-workspaces"})));
    raw("workspace.close", json!({"workspace": a}), "wx-a");
    eprintln!("PROBE list3 {}", owner.data(json!({"cmd": "list-workspaces"})));
    raw("chat.list", json!({}), "chl");
    raw("chat.new", json!({}), "chn");
    let _ = v2;
    owner.stop();
}
