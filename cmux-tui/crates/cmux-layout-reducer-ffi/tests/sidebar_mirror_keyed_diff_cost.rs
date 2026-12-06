//! What one structural change costs the app as the sidebar grows (RFD 0226
//! piece 6; Leo, 2026-12-06: "nobody seems to actually do the stuff that
//! lasts"). The window holds a projection and asks for a delta `since` its
//! generation. The delta's machine lists go as keyed edits (insert, remove,
//! move, replace) in place of one run of nodes between the prefix and suffix
//! two lists share, so a far move no longer carries every row it jumps over.
//!
//! One harness for before and after: it counts the edit units a delta carries
//! (before: nodes deleted plus nodes inserted in a splice; after: edits) and
//! the bytes of the whole redraw, at N = 50, 1,000 and 11,000, for a pin, a
//! single-row move to the next place, a far move, and a delete. It prints one
//! `SIDEBAR-KEYED-DIFF-COST` line per case and asserts the delta, folded on,
//! reads as a fresh full answer.

use std::time::Instant;

use cmux_layout_reducer::sidebar_doc::project::Projection;
use cmux_layout_reducer::sidebar_doc::project_delta::{self, Delta};
use cmux_layout_reducer::sidebar_doc::view::{LiveWorkspace, ViewRequest};
use cmux_layout_reducer::sidebar_doc::*;
use cmux_layout_reducer_ffi::sidebar_mirror::Mirror;
use serde_json::{Value, json};

const S: &str = "mini";
const SIZES: &[usize] = &[50, 1_000, 11_000];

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

fn item(n: usize) -> String {
    workspace_item_id(&WorkspaceRef::new(S, &format!("w{n}")))
}

/// The edit units one delta carries across its machine lists.
fn edit_units(delta: &Value) -> usize {
    delta["machines"].as_array().map_or(0, |machines| {
        machines
            .iter()
            .map(|m| match m["edits"].as_array() {
                Some(edits) => edits.len(),
                None => {
                    m["delete"].as_u64().unwrap_or(0) as usize
                        + m["insert"].as_array().map_or(0, Vec::len)
                }
            })
            .sum()
    })
}

struct Cost {
    units: usize,
    bytes: usize,
    micros: f64,
    apply_micros: f64,
}

fn cost(workspaces: usize, op: &dyn Fn(usize) -> Value) -> Cost {
    let mut mirror = Mirror::new();
    let loaded = mirror.load(&serde_json::to_vec(&doc(workspaces)).expect("doc"));
    assert_eq!(loaded["ok"], true, "{loaded}");
    let mut first = serde_json::to_value(&ViewRequest {
        live: live(workspaces),
        collapsed: Some(vec![]),
        ..Default::default()
    })
    .expect("request");
    first["delta"] = json!(true);
    let first = serde_json::to_vec(&first).expect("request");
    let drawn = mirror.project(&first);
    let generation = drawn["gen"].as_u64().expect("generation");
    let mut shown: Projection = serde_json::from_value(drawn["full"].clone()).expect("full");
    let intent = serde_json::to_vec(&json!({"idempotency_key": "k-1", "ops": [op(workspaces)]}))
        .expect("intent");
    let request = serde_json::to_vec(&json!({"delta": true, "since": generation, "collapsed": []}))
        .expect("request");
    let started = Instant::now();
    let reply = mirror.apply_intent(&intent);
    let redraw = mirror.project(&request);
    let micros = started.elapsed().as_secs_f64() * 1e6;
    assert_eq!(reply["ok"], true, "{reply}");
    let bytes = serde_json::to_vec(&redraw).expect("redraw").len();
    let delta_json = redraw["delta"].clone();
    let delta: Delta = serde_json::from_value(delta_json.clone()).expect("delta");
    let started = Instant::now();
    assert!(project_delta::apply(&mut shown, &delta), "the delta fits");
    let apply_micros = started.elapsed().as_secs_f64() * 1e6;
    let again = mirror.project(&first);
    let fresh: Projection = serde_json::from_value(again["full"].clone()).expect("fresh");
    assert_eq!(project_delta::normalized(&shown), project_delta::normalized(&fresh));
    Cost { units: edit_units(&delta_json), bytes, micros, apply_micros }
}

#[test]
fn a_structural_change_costs_its_size_not_the_list() {
    let cases: Vec<(&str, Box<dyn Fn(usize) -> Value>)> = vec![
        ("pin", Box::new(|n| json!({"op": "pin", "items": [item(n / 2)]}))),
        (
            "move_one_step",
            Box::new(|n| {
                json!({"op": "move", "items": [item(n / 2)],
                       "to": {"section": machine_section_id(S), "after": item(n / 2 + 1)}})
            }),
        ),
        (
            "move_far",
            Box::new(|n| {
                json!({"op": "move", "items": [item(0)],
                       "to": {"section": machine_section_id(S), "after": item(n - 1)}})
            }),
        ),
        ("delete", Box::new(|n| json!({"op": "item.delete", "id": item(n / 2)}))),
    ];
    let mut failures = Vec::new();
    for (name, op) in &cases {
        let costs: Vec<(usize, Cost)> = SIZES.iter().map(|&n| (n, cost(n, op.as_ref()))).collect();
        for (n, c) in &costs {
            println!(
                "SIDEBAR-KEYED-DIFF-COST {}",
                json!({
                    "case": name,
                    "workspaces": n,
                    "edit_units": c.units,
                    "redraw_bytes": c.bytes,
                    "intent_plus_redraw_us": c.micros.round(),
                    "fold_us": (c.apply_micros * 10.0).round() / 10.0,
                })
            );
        }
        let (small, large) = (&costs[0].1, &costs[costs.len() - 1].1);
        if large.units > small.units.max(1) * 2 || large.bytes > small.bytes * 2 {
            failures.push(format!(
                "{name}: {} units and {} bytes at {} rows vs {} and {} at {}",
                large.units,
                large.bytes,
                SIZES[SIZES.len() - 1],
                small.units,
                small.bytes,
                SIZES[0],
            ));
        }
    }
    // Every case prints before it fails, so the table is whole either way.
    assert!(failures.is_empty(), "these grow with N: {failures:#?}");
}
