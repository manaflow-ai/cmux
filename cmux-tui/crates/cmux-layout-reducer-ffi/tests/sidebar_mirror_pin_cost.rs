//! What one pin costs the app across the Swift-to-Rust bridge as the sidebar
//! grows (RFD 0226 piece 4, slice 2; Leo, 2026-11-04: "never ... acceptable
//! ... linear time growth degradation"). A pin on the sidebar document path
//! (`sidebar-doc-v1`, the path the app takes while the daemon serves it) is
//! `apply_intent` with one `pin` op, then the redraw: `project` with the
//! window's view request. Today that request carries every live workspace and
//! the answer carries every row, so one pin moves O(N) bytes over the bridge.
//!
//! The bound: the bytes one pin moves at N = 5,000 stay within 2x of N = 50.
//! It prints one `SIDEBAR-PIN-COST` JSON line per size (bytes and microseconds).

use std::time::Instant;

use cmux_layout_reducer::sidebar_doc::view::{LiveWorkspace, ViewRequest};
use cmux_layout_reducer::sidebar_doc::*;
use cmux_layout_reducer_ffi::sidebar_mirror::Mirror;
use serde_json::json;

const S: &str = "mini";
const SIZES: &[usize] = &[50, 200, 1_100, 5_000];

/// `workspaces` loose workspaces in the machine section, and an empty Pinned.
fn doc(workspaces: usize) -> Doc {
    let mut sections = vec![Section::machine(S), Section::pinned()];
    for (section, key) in sections.iter_mut().zip(order_key::spread(2)) {
        section.order = key;
    }
    let machine = sections[0].id.clone();
    let items = (0..workspaces)
        .zip(order_key::spread(workspaces))
        .map(|(n, key)| {
            let reference = WorkspaceRef::new(S, &format!("w{n}"));
            let mut item =
                Item::new(&workspace_item_id(&reference), &machine, Body::Workspace { reference });
            item.order = key;
            item
        })
        .collect();
    Doc::from_parts(1, sections, items)
}

fn live(workspaces: usize) -> Vec<LiveWorkspace> {
    (0..workspaces)
        .map(|n| LiveWorkspace {
            session_id: S.into(),
            workspace_id: format!("w{n}"),
            title: Some(format!("workspace {n}")),
        })
        .collect()
}

struct PinCost {
    bytes: usize,
    micros: f64,
}

/// One pin as the app makes it today: the intent, then the full redraw.
fn pin_cost(workspaces: usize) -> PinCost {
    let mut mirror = Mirror::new();
    let loaded = mirror.load(&serde_json::to_vec(&doc(workspaces)).expect("doc"));
    assert_eq!(loaded["ok"], true, "{loaded}");
    let request = serde_json::to_vec(&ViewRequest {
        live: live(workspaces),
        collapsed: Some(vec![]),
        ..Default::default()
    })
    .expect("request");
    // The window's first draw; not part of the pin.
    let _ = mirror.project(&request);

    let target = workspace_item_id(&WorkspaceRef::new(S, "w0"));
    let intent = serde_json::to_vec(&json!({
        "idempotency_key": "pin-1",
        "ops": [{"op": "pin", "items": [target]}],
    }))
    .expect("intent");
    let started = Instant::now();
    let reply = serde_json::to_vec(&mirror.apply_intent(&intent)).expect("reply");
    let redraw = serde_json::to_vec(&mirror.project(&request)).expect("redraw");
    let micros = started.elapsed().as_secs_f64() * 1e6;
    assert!(
        String::from_utf8_lossy(&reply).contains("\"ok\":true"),
        "{}",
        String::from_utf8_lossy(&reply)
    );
    PinCost { bytes: intent.len() + reply.len() + request.len() + redraw.len(), micros }
}

#[test]
fn one_pin_moves_flat_bytes_over_the_bridge() {
    let costs: Vec<(usize, PinCost)> = SIZES.iter().map(|&n| (n, pin_cost(n))).collect();
    for (n, cost) in &costs {
        println!(
            "SIDEBAR-PIN-COST {}",
            json!({ "workspaces": n, "bridge_bytes": cost.bytes, "us": (cost.micros * 10.0).round() / 10.0 })
        );
    }
    let smallest = costs.first().expect("sizes").1.bytes;
    let largest = costs.last().expect("sizes").1.bytes;
    assert!(
        largest <= smallest * 2,
        "one pin moves {largest} bridge bytes at {} workspaces vs {smallest} at {}: it grows with N",
        SIZES.last().expect("sizes"),
        SIZES.first().expect("sizes"),
    );
}
