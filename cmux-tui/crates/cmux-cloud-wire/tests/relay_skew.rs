//! Version skew on the owner stream (compat rules: readers skip what they do
//! not know; a snapshot reload is for a sequence gap, never for novelty).
//! A newer owner's write kind, frame kind or field makes a relay skip it, not
//! reload the stream; a mirror that keeps rows still resyncs, since it never
//! applies part of an op.

use cmux_cloud_wire::{ClientOut, OwnerFrame, StreamMirror};
use serde_json::{Value, json};

fn event(seq: u64, writes: Value) -> Value {
    json!({
        "t": "event",
        "stream": "kv:team_x",
        "seq": seq,
        "tx": format!("tx{seq}"),
        "op": "kv.set",
        "params": {},
        "effects": {"state": {"revision": seq}, "writes": writes},
    })
}

fn upsert(key: &str) -> Value {
    json!({"op": "upsert", "table": "kv", "key": key, "row": {"v": 1}})
}

fn newer_write() -> Value {
    json!({"op": "truncate", "table": "kv", "key": "*"})
}

fn snapshot_requests(out: &[ClientOut]) -> usize {
    out.iter().filter(|o| matches!(o, ClientOut::SnapshotRequest { .. })).count()
}

fn positioned(mirror: &mut StreamMirror) {
    let snap = json!({"t": "snapshot", "stream": "kv:team_x", "seq": 0, "state": {"revision": 0}});
    mirror.receive(OwnerFrame::from_value(snap).unwrap());
}

#[test]
fn a_relay_skips_a_newer_owners_write_kind_and_keeps_its_position() {
    let mut relay = StreamMirror::new("relay", json!({})).without_rows();
    positioned(&mut relay);
    let got = relay.receive_value(event(1, json!([upsert("a"), newer_write()])), 0);
    assert_eq!(snapshot_requests(&got.send), 0, "novelty must not reload the stream");
    assert_eq!(relay.seq(), 1);
    assert_eq!(relay.state(), &json!({"revision": 1}));
    assert_eq!(relay.desyncs(), 0);
    assert_eq!(relay.skipped_writes(), 1);
    assert!(!relay.is_awaiting_snapshot());
    // The next event applies in order: nothing was lost.
    let got = relay.receive_value(event(2, json!([upsert("b")])), 0);
    assert_eq!(snapshot_requests(&got.send), 0);
    assert_eq!(relay.seq(), 2);
}

#[test]
fn a_relay_still_reloads_on_a_sequence_gap() {
    let mut relay = StreamMirror::new("relay", json!({})).without_rows();
    positioned(&mut relay);
    let got = relay.receive_value(event(3, json!([upsert("a")])), 0);
    assert_eq!(snapshot_requests(&got.send), 1);
    assert!(relay.is_awaiting_snapshot());
}

#[test]
fn a_relay_skips_a_newer_owners_frame_kind_and_fields() {
    let mut relay = StreamMirror::new("relay", json!({})).without_rows();
    positioned(&mut relay);
    let got =
        relay.receive_value(json!({"t": "presence-v2", "stream": "kv:team_x", "who": ["a"]}), 0);
    assert_eq!(snapshot_requests(&got.send), 0);
    let mut newer = event(1, json!([upsert("a")]));
    newer["lineage"] = json!({"from": "region-b"});
    let got = relay.receive_value(newer, 0);
    assert_eq!(snapshot_requests(&got.send), 0);
    assert_eq!(relay.seq(), 1);
}

#[test]
fn a_mirror_that_keeps_rows_resyncs_rather_than_applying_part_of_an_op() {
    let mut mirror = StreamMirror::new("client", json!({}));
    positioned(&mut mirror);
    let got = mirror.receive_value(event(1, json!([upsert("a"), newer_write()])), 0);
    assert_eq!(snapshot_requests(&got.send), 1);
    assert_eq!(mirror.seq(), 0);
    assert_eq!(mirror.desyncs(), 1);
    assert_eq!(mirror.skipped_writes(), 0);
}
