//! Differential parity oracles (FNV-1a checksums, zero mismatches) and paired
//! interleaved release benchmarks comparing BEFORE vs AFTER implementations.

use crate::detail::{self, Cause};
use crate::model::Health;
use crate::ops;
use crate::{Kind, RepairAction};
use serde_json::{Map, Value, json};

const FNV_OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
const FNV_PRIME: u64 = 0x0100_0000_01b3;

fn fnv1a_update(mut hash: u64, bytes: &[u8]) -> u64 {
    for &b in bytes {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(FNV_PRIME);
    }
    hash
}

fn fnv1a_str(hash: u64, s: &str) -> u64 {
    let h = fnv1a_update(hash, &(s.len() as u64).to_le_bytes());
    fnv1a_update(h, s.as_bytes())
}

struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed)
    }

    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn range(&mut self, bound: usize) -> usize {
        (self.next_u64() as usize) % bound
    }
}

use super::{before_detail, before_model, before_ops};

#[test]
fn detail_formatters_bit_exact_parity() {
    let mut before_hash = FNV_OFFSET;
    let mut after_hash = FNV_OFFSET;
    let mut rng = Rng::new(0x5eed_cafe_1234_5678);

    let byte_samples = [
        0u64,
        1,
        999,
        1_000,
        1_049,
        1_050,
        1_100,
        999_949,
        999_950,
        1_000_000,
        500_000_000,
        999_949_999,
        999_950_000,
        1_000_000_000,
        12_400_000_000,
        59_000_000_000,
        999_999_999_999_999,
        1_000_000_000_000_000,
        u64::MAX / 2,
    ];
    for &b in &byte_samples {
        let lhs = before_detail::human_bytes(b);
        let rhs = detail::human_bytes(b);
        assert_eq!(lhs, rhs, "human_bytes mismatch at {b}");
        before_hash = fnv1a_str(before_hash, &lhs);
        after_hash = fnv1a_str(after_hash, &rhs);
    }
    for _ in 0..500 {
        let b = rng.next_u64() % 10_000_000_000_000;
        let lhs = before_detail::human_bytes(b);
        let rhs = detail::human_bytes(b);
        assert_eq!(lhs, rhs, "fuzz human_bytes mismatch at {b}");
        before_hash = fnv1a_str(before_hash, &lhs);
        after_hash = fnv1a_str(after_hash, &rhs);
    }

    let ms_samples = [0u64, 999, 1_000, 119_999, 120_000, 149_999, 150_000, 360_000, 600_000];
    for &ms in &ms_samples {
        let lhs = before_detail::duration(ms);
        let rhs = detail::duration(ms);
        assert_eq!(lhs, rhs, "duration mismatch at {ms}");
        before_hash = fnv1a_str(before_hash, &lhs);
        after_hash = fnv1a_str(after_hash, &rhs);
    }

    let causes = [
        Cause::Healthy,
        Cause::PageSilent { ms: 12_500 },
        Cause::PageInput { ms: 185_000 },
        Cause::PagesStalled { ms: 42_000 },
        Cause::PageCrashed,
        Cause::PageLoading { ms: 9_000 },
        Cause::RendererUnresponsive { ms: 130_000 },
        Cause::RendererCrashed,
        Cause::AcpmuxDisconnected,
        Cause::AcpmuxSilent { ms: 65_000 },
        Cause::HostListenerMissing,
        Cause::HostLoadFailed,
        Cause::DaemonLoop { starts: 4, span_ms: 95_000 },
        Cause::DaemonRestoring { bytes: 0, total: 0 },
        Cause::DaemonRestoring { bytes: 500_000, total: 1_000_000 },
        Cause::DaemonRestoring { bytes: 1_200_000, total: 1_000_000 },
        Cause::DaemonRestoring { bytes: 12_400_000_000, total: 0 },
        Cause::DaemonStalled { bytes: 59_000_000_000, ms: 240_000 },
        Cause::DaemonOversize { bytes: 450_000_000 },
        Cause::DaemonOversize { bytes: 59_400_000_000 },
        Cause::RosterSlow { ms: 15_000 },
        Cause::RosterStuck { ms: 310_000 },
    ];
    let kinds = [
        Kind::Page,
        Kind::Renderer,
        Kind::SessionDaemon,
        Kind::Acpmux,
        Kind::PageHost,
        Kind::Roster,
    ];
    let actions = [
        RepairAction::ProbePage,
        RepairAction::ReloadPage,
        RepairAction::RestartRenderer,
        RepairAction::Reconnect,
        RepairAction::RestartConnection,
        RepairAction::RestartPageHost,
        RepairAction::HoldReplace,
        RepairAction::None,
    ];
    for &c in &causes {
        let lhs = before_detail::cause(c);
        let rhs = detail::cause(c);
        assert_eq!(lhs, rhs, "cause mismatch for {c:?}");
        before_hash = fnv1a_str(before_hash, &lhs);
        after_hash = fnv1a_str(after_hash, &rhs);

        let b_lhs = before_detail::busy(c, 60_000);
        let b_rhs = detail::busy(c, 60_000);
        assert_eq!(b_lhs, b_rhs);
        before_hash = fnv1a_str(before_hash, &b_lhs);
        after_hash = fnv1a_str(after_hash, &b_rhs);

        for &k in &kinds {
            let f_lhs = before_detail::failed(k, c, 3);
            let f_rhs = detail::failed(k, c, 3);
            assert_eq!(f_lhs, f_rhs);
            before_hash = fnv1a_str(before_hash, &f_lhs);
            after_hash = fnv1a_str(after_hash, &f_rhs);
            for &a in &actions {
                let r_lhs = before_detail::repairing(k, c, a, 2, 3);
                let r_rhs = detail::repairing(k, c, a, 2, 3);
                assert_eq!(r_lhs, r_rhs);
                before_hash = fnv1a_str(before_hash, &r_lhs);
                after_hash = fnv1a_str(after_hash, &r_rhs);
            }
        }
    }
    for &k in &kinds {
        for &a in &actions {
            assert_eq!(
                before_detail::receipt_started(k, a, 1, 3),
                detail::receipt_started(k, a, 1, 3)
            );
        }
    }
    assert_eq!(before_detail::receipt_gave_up(3), detail::receipt_gave_up(3));
    assert_eq!(before_hash, after_hash);
}

#[test]
fn health_state_machine_fuzz_parity() {
    let mut before = before_model::Health::new();
    let mut after = Health::new();
    let mut rng = Rng::new(0xdead_beef_f00d_cafe);
    let mut now = 0u64;
    let mut before_hash = FNV_OFFSET;
    let mut after_hash = FNV_OFFSET;

    let ids: Vec<String> = (0..64).map(|i| format!("part:{i}")).collect();
    let kinds = [
        Kind::Page,
        Kind::Page,
        Kind::Page,
        Kind::Renderer,
        Kind::SessionDaemon,
        Kind::Acpmux,
        Kind::PageHost,
        Kind::Roster,
    ];
    let events = [
        "crashed",
        "busy",
        "navigationStarted",
        "loaded",
        "unresponsive",
        "responsive",
        "connected",
        "disconnected",
        "loadFailed",
        "listenerMissing",
        "started",
        "ready",
        "exited",
        "restoreProgress",
        "restoreStarted",
        "restoreFinished",
        "unknownFutureEvent",
    ];
    let repair_actions = [
        RepairAction::ProbePage,
        RepairAction::ReloadPage,
        RepairAction::RestartRenderer,
        RepairAction::Reconnect,
        RepairAction::RestartConnection,
        RepairAction::RestartPageHost,
        RepairAction::HoldReplace,
    ];

    for step in 0..8_000 {
        // Occasionally inject an observer stall jump.
        let dt = if step % 317 == 0 { 15_000 } else { (rng.next_u64() % 2_500) + 1 };
        now = now.saturating_add(dt);
        let id = &ids[rng.range(ids.len())];
        match rng.range(12) {
            0 => {
                let kind = kinds[rng.range(kinds.len())];
                let vis = rng.range(4) != 0;
                let init_now = if rng.range(5) == 0 { None } else { Some(now) };
                let label = format!("Label {step}");
                before.register(id, kind, &label, init_now, vis);
                after.register(id, kind, &label, init_now, vis);
            }
            1 => {
                before.unregister(id);
                after.unregister(id);
            }
            2 | 3 => {
                before.beat(id, now);
                after.beat(id, now);
            }
            4 => {
                before.rest(id, now);
                after.rest(id, now);
            }
            5 => {
                let sent = (rng.next_u64() % 20) + 1;
                let handled = rng.next_u64() % (sent + 1);
                before.input(id, sent, handled, now);
                after.input(id, sent, handled, now);
            }
            6 => {
                let vis = rng.range(2) == 0;
                before.visibility(id, vis, now);
                after.visibility(id, vis, now);
            }
            7 => {
                let ev = events[rng.range(events.len())];
                let val = if rng.range(2) == 0 {
                    Some((rng.next_u64() % 100_000_000) * 100)
                } else {
                    None
                };
                before.event(id, ev, now, val);
                after.event(id, ev, now, val);
            }
            8 => {
                let sz = (rng.next_u64() % 80) * 1_000_000_000;
                before.size(id, sz, now);
                after.size(id, sz, now);
            }
            9 => {
                let b_acts = before.tick(now);
                let a_acts = after.tick(now);
                assert_eq!(b_acts, a_acts, "tick actions mismatch at step {step} now={now}");
                for act in &b_acts {
                    let ok = rng.range(3) == 0;
                    before.repair_result(&act.id, act.action, Some(act.token), ok, now);
                    after.repair_result(&act.id, act.action, Some(act.token), ok, now);
                }
            }
            10 => {
                let act = repair_actions[rng.range(repair_actions.len())];
                let ok = rng.range(2) == 0;
                let tok = if rng.range(2) == 0 { Some(rng.next_u64() % 6) } else { None };
                before.repair_result(id, act, tok, ok, now);
                after.repair_result(id, act, tok, ok, now);
            }
            _ => {
                let b_acts = before.repair_now(id, now);
                let a_acts = after.repair_now(id, now);
                assert_eq!(b_acts, a_acts, "repair_now mismatch at step {step}");
                let pend_id = format!("p:{}", rng.range(12));
                if rng.range(2) == 0 {
                    before.pending(&pend_id, "Action", now);
                    after.pending(&pend_id, "Action", now);
                } else {
                    before.pending_done(&pend_id);
                    after.pending_done(&pend_id);
                }
            }
        }

        let b_next = (before.next_tick_ms(), before.next_tick_id().map(str::to_owned));
        let a_next = (after.next_tick_ms(), after.next_tick_id().map(str::to_owned));
        assert_eq!(b_next, a_next, "next_tick mismatch at step {step} now={now}");
        assert_eq!(before.observer_stalls(), after.observer_stalls(), "stalls mismatch at {step}");

        if step % 25 == 0 {
            let b_snap = before.snapshot();
            let a_snap = after.snapshot();
            assert_eq!(b_snap, a_snap, "snapshot mismatch at step {step}");
            let b_bytes =
                serde_json::to_vec(&serde_json::to_value(&b_snap).expect("v")).expect("j");
            let a_bytes = after.write_snapshot_json().expect("json");
            assert_eq!(b_bytes, a_bytes, "snapshot json bytes mismatch at step {step}");
            before_hash = fnv1a_update(before_hash, &b_bytes);
            after_hash = fnv1a_update(after_hash, &a_bytes);
        }
    }
    assert_eq!(before_hash, after_hash);
}

#[test]
fn ops_call_and_call_json_byte_exact_parity() {
    let mut b_val_h = before_model::Health::new();
    let mut a_val_h = Health::new();
    let mut b_bin_h = before_model::Health::new();
    let mut a_bin_h = Health::new();
    let mut before_hash = FNV_OFFSET;
    let mut after_hash = FNV_OFFSET;

    // 1. Edge cases & malformed inputs for `call_json` (exact error-code & byte parity).
    let edge_cases: &[(&str, &[u8])] = &[
        ("snapshot", b""),
        ("snapshot", b"{}"),
        ("snapshot", b"{\"ignored\": [1, 2, true]}"),
        ("snapshot", b"[1]"),
        ("snapshot", b"123"),
        ("snapshot", b"not json"),
        ("snapshot", b"   "),
        ("inject", b""),
        ("inject", b"{\"id\":\"p\",\"fault\":\"hang\"}"),
        ("inject", b"[1]"),
        ("unknownOp", b""),
        ("unknownOp", b"{}"),
        ("unknownOp", b"[1]"),
        ("unknownOp", b"{bad"),
        ("beat", b""),
        ("beat", b"{}"),
        ("beat", b"[1]"),
        ("beat", b"{\"id\":\"p\",\"nowMs\":-1}"),
        ("beat", b"{\"id\":\"p\",\"nowMs\":-0.0}"),
        ("beat", b"{\"id\":\"p\",\"nowMs\":12.9}"),
        ("beat", b"{\"id\":\"p\",\"nowMs\":1e4}"),
        ("beat", b"{\"id\":\"p\",\"nowMs\":\"10\"}"),
        ("beat", b"{\"id\":\"p\",\"rest\":null,\"nowMs\":10}"),
        ("beat", b"{\"id\":\"p\\\"q\\\\r\\n\",\"nowMs\":10}"),
        ("register", b"{\"id\":\"p\\\"1\",\"kind\":\"page\",\"label\":\"L\\t1\",\"nowMs\":0.0}"),
        ("register", b"{\"id\":\"p2\",\"kind\":\"page\",\"label\":null,\"nowMs\":0}"),
        ("register", b"{\"id\":\"p2\",\"kind\":\"page\",\"visible\":null,\"nowMs\":0}"),
        ("register", b"{\"id\":\"p2\",\"kind\":\"page\",\"nowMs\":null}"),
        ("register", b"{\"id\":\"p2\",\"kind\":\"toaster\"}"),
        ("tick", b"{\"nowMs\":5000}"),
        ("tick", b"{\"id\":null,\"nowMs\":5000}"),
        ("tick", b"{}"),
        ("repairResult", b"{\"id\":\"p\\\"1\",\"action\":\"probePage\",\"token\":null,\"ok\":false,\"nowMs\":10000}"),
        ("repairResult", b"{\"id\":\"p\\\"1\",\"action\":\"probePage\",\"token\":1.0,\"ok\":false,\"nowMs\":10000}"),
        ("repairResult", b"{\"id\":\"p\\\"1\",\"action\":\"probePage\",\"token\":-1,\"ok\":false,\"nowMs\":10000}"),
        ("event", b"{\"id\":\"p\\\"1\",\"event\":\"loaded\",\"nowMs\":11000,\"pid\":null,\"value\":null}"),
        ("event", b"{\"id\":\"p\\\"1\",\"event\":\"restoreProgress\",\"nowMs\":11000,\"value\":-5}"),
        ("pending", b"{\"id\":\"x\",\"label\":\"hi\",\"nowMs\":11000}"),
        ("pendingDone", b"{\"id\":\"x\"}"),
        ("unregister", b"{\"id\":\"p\\\"1\"}"),
    ];
    for &(op, bytes) in edge_cases {
        let b_res = before_ops::call_json(&mut b_bin_h, op, bytes);
        let a_res = ops::call_json(&mut a_bin_h, op, bytes);
        assert_eq!(
            b_res,
            a_res,
            "call_json edge mismatch op={op} bytes={}",
            String::from_utf8_lossy(bytes)
        );
        if let (Ok(bb), Ok(ab)) = (&b_res, &a_res) {
            before_hash = fnv1a_update(before_hash, bb);
            after_hash = fnv1a_update(after_hash, ab);
        }
        // Also compare `&Value` `ops::call` whenever `bytes` is a JSON object (or empty).
        if let Ok(val) = if bytes.is_empty() {
            Ok(Value::Object(Map::new()))
        } else {
            serde_json::from_slice::<Value>(bytes)
        } {
            let bv = before_ops::call(&mut b_val_h, op, &val);
            let av = ops::call(&mut a_val_h, op, &val);
            assert_eq!(bv, av, "ops::call Value mismatch op={op} val={val}");
        }
    }

    // 2. Deterministic 2,000-op trace across all 14 ops comparing BOTH `ops::call` and `ops::call_json`.
    let mut rng = Rng::new(0x1357_9bdf_2468_ace0);
    let mut now = 0u64;
    let kinds = ["page", "renderer", "sessionDaemon", "acpmux", "pageHost", "roster"];
    let events = [
        "crashed",
        "busy",
        "navigationStarted",
        "loaded",
        "unresponsive",
        "responsive",
        "connected",
        "disconnected",
        "loadFailed",
        "started",
        "ready",
        "restoreProgress",
        "restoreStarted",
        "restoreFinished",
    ];

    for step in 0..2_000 {
        now = now.saturating_add((rng.next_u64() % 3_000) + 1);
        let id = format!("page:{}", rng.range(24));
        let (op, req): (&str, Value) = match rng.range(14) {
            0 => (
                "register",
                json!({
                    "id": id,
                    "kind": kinds[rng.range(kinds.len())],
                    "label": format!("Tab \"{}\"", step),
                    "nowMs": if rng.range(4) == 0 { Value::Null } else { json!(now as f64) },
                    "visible": rng.range(5) != 0,
                }),
            ),
            1 => ("unregister", json!({"id": id})),
            2 | 3 => ("beat", json!({"id": id, "rest": rng.range(5) == 0, "nowMs": now})),
            4 => {
                let sent = (rng.next_u64() % 10) + 1;
                let handled = rng.next_u64() % (sent + 1);
                ("input", json!({"id": id, "sent": sent, "handled": handled, "nowMs": now}))
            }
            5 => ("visibility", json!({"id": id, "visible": rng.range(2) == 0, "nowMs": now})),
            6 => (
                "event",
                json!({
                    "id": id,
                    "event": events[rng.range(events.len())],
                    "nowMs": now,
                    "pid": 42,
                    "value": if rng.range(2) == 0 { Value::Null } else { json!(rng.next_u64() % 50_000) },
                }),
            ),
            7 => (
                "size",
                json!({"id": id, "bytes": (rng.next_u64() % 70) * 1_000_000_000, "nowMs": now}),
            ),
            8 => ("tick", json!({"nowMs": now})),
            9 => (
                "repairResult",
                json!({
                    "id": id,
                    "action": if rng.range(2) == 0 { "probePage" } else { "reloadPage" },
                    "token": if rng.range(2) == 0 { Value::Null } else { json!(rng.next_u64() % 4) },
                    "ok": rng.range(2) == 0,
                    "nowMs": now,
                }),
            ),
            10 => ("repairNow", json!({"id": id, "nowMs": now})),
            11 => ("snapshot", json!({})),
            12 => (
                "pending",
                json!({"id": format!("p:{}", rng.range(10)), "label": "Save", "nowMs": now}),
            ),
            _ => ("pendingDone", json!({"id": format!("p:{}", rng.range(10))})),
        };
        let bytes = serde_json::to_vec(&req).expect("encode");
        let b_val = before_ops::call(&mut b_val_h, op, &req);
        let a_val = ops::call(&mut a_val_h, op, &req);
        assert_eq!(b_val, a_val, "ops::call fuzz mismatch at step {step} op={op}");

        let b_json = before_ops::call_json(&mut b_bin_h, op, &bytes);
        let a_json = ops::call_json(&mut a_bin_h, op, &bytes);
        assert_eq!(b_json, a_json, "call_json fuzz mismatch at step {step} op={op}");
        if let (Ok(bb), Ok(ab)) = (&b_json, &a_json) {
            before_hash = fnv1a_update(before_hash, bb);
            after_hash = fnv1a_update(after_hash, ab);
        }
    }
    assert_eq!(before_hash, after_hash);
}

#[test]
#[ignore = "Paired BEFORE->AFTER release benchmark; run with --release -- --ignored --nocapture"]
fn perf_wave24b_bench() {
    use std::hint::black_box;
    use std::time::{Duration, Instant};

    const ROUNDS: usize = 7;

    fn median_ns(mut samples: Vec<Duration>) -> u128 {
        samples.sort();
        samples[samples.len() / 2].as_nanos()
    }

    fn bench_pair<Fb: FnMut() -> u64, Fa: FnMut() -> u64>(
        name: &str,
        mut before_fn: Fb,
        mut after_fn: Fa,
    ) {
        // Warmup both
        let b_warm = before_fn();
        let a_warm = after_fn();
        assert_eq!(b_warm, a_warm, "parity hash mismatch in warmup for {name}");

        let mut before_times = Vec::with_capacity(ROUNDS);
        let mut after_times = Vec::with_capacity(ROUNDS);
        for r in 0..ROUNDS {
            if r % 2 == 0 {
                let t0 = Instant::now();
                let bh = black_box(before_fn());
                before_times.push(t0.elapsed());
                let t1 = Instant::now();
                let ah = black_box(after_fn());
                after_times.push(t1.elapsed());
                assert_eq!(bh, ah, "parity mismatch in round {r} for {name}");
            } else {
                let t1 = Instant::now();
                let ah = black_box(after_fn());
                after_times.push(t1.elapsed());
                let t0 = Instant::now();
                let bh = black_box(before_fn());
                before_times.push(t0.elapsed());
                assert_eq!(bh, ah, "parity mismatch in round {r} for {name}");
            }
        }
        let b_ns = median_ns(before_times);
        let a_ns = median_ns(after_times);
        let speedup = (b_ns as f64) / (a_ns.max(1) as f64);
        println!(
            "{name:<48} | BEFORE: {:>8.2} us | AFTER: {:>8.2} us | {:>6.2}x",
            b_ns as f64 / 1_000.0,
            a_ns as f64 / 1_000.0,
            speedup
        );
    }

    println!(
        "\n=== Wave 24B cmux-health-core Paired Release Benchmarks (median of {ROUNDS} interleaved rounds) ==="
    );

    // Workload 1: FFI JSON `beat` hot loop (200 visible pages x 100 beats = 20,000 calls)
    {
        let n_pages = 200usize;
        let ids: Vec<String> = (0..n_pages).map(|i| format!("page:{i}")).collect();
        let payloads: Vec<Vec<u8>> = (0..20_000usize)
            .map(|k| {
                let id = &ids[k % n_pages];
                let now = ((k / n_pages) as u64 + 1) * 1_000 + (k % n_pages) as u64;
                format!("{{\"id\":\"{id}\",\"nowMs\":{now}}}").into_bytes()
            })
            .collect();
        bench_pair(
            "ffi_json_beat_20k (200 visible pages)",
            || {
                let mut h = before_model::Health::new();
                for (i, id) in ids.iter().enumerate() {
                    h.register(id, Kind::Page, "Agent chat", Some(i as u64), true);
                }
                let mut hash = FNV_OFFSET;
                for p in &payloads {
                    let out = before_ops::call_json(&mut h, "beat", p).expect("ok");
                    hash = fnv1a_update(hash, &out);
                }
                hash
            },
            || {
                let mut h = Health::new();
                for (i, id) in ids.iter().enumerate() {
                    h.register(id, Kind::Page, "Agent chat", Some(i as u64), true);
                }
                let mut hash = FNV_OFFSET;
                for p in &payloads {
                    let out = ops::call_json(&mut h, "beat", p).expect("ok");
                    hash = fnv1a_update(hash, &out);
                }
                hash
            },
        );
    }

    // Workload 2: FFI JSON `snapshot` (50 unhealthy pages + 64 receipts + 8 pending, 2,000 calls)
    {
        let mut bh = before_model::Health::new();
        let mut ah = Health::new();
        for i in 0..50usize {
            let id = format!("page:{i}");
            bh.register(&id, Kind::Page, "Workspace terminal", Some(0), true);
            ah.register(&id, Kind::Page, "Workspace terminal", Some(0), true);
        }
        bh.tick(10_000);
        ah.tick(10_000);
        for i in 0..8usize {
            let pid = format!("intent:{i}");
            bh.pending(&pid, "Close background tab", 10_000 + i as u64);
            ah.pending(&pid, "Close background tab", 10_000 + i as u64);
        }
        bench_pair(
            "ffi_json_snapshot_2k (50 unhealthy + pending)",
            || {
                let mut hash = FNV_OFFSET;
                for _ in 0..2_000 {
                    let out = before_ops::call_json(&mut bh, "snapshot", b"{}").expect("ok");
                    hash = fnv1a_update(hash, &out);
                }
                hash
            },
            || {
                let mut hash = FNV_OFFSET;
                for _ in 0..2_000 {
                    let out = ops::call_json(&mut ah, "snapshot", b"{}").expect("ok");
                    hash = fnv1a_update(hash, &out);
                }
                hash
            },
        );
    }

    // Workload 3: FFI JSON healthy `snapshot` (500 healthy pages, 20,000 calls)
    {
        let mut bh = before_model::Health::new();
        let mut ah = Health::new();
        for i in 0..500usize {
            let id = format!("page:{i}");
            bh.register(&id, Kind::Page, "Workspace page", Some(0), true);
            ah.register(&id, Kind::Page, "Workspace page", Some(0), true);
        }
        bench_pair(
            "ffi_json_snapshot_healthy_20k (500 pages)",
            || {
                let mut hash = FNV_OFFSET;
                for _ in 0..20_000 {
                    let out = before_ops::call_json(&mut bh, "snapshot", b"").expect("ok");
                    hash = fnv1a_update(hash, &out);
                }
                hash
            },
            || {
                let mut hash = FNV_OFFSET;
                for _ in 0..20_000 {
                    let out = ops::call_json(&mut ah, "snapshot", b"").expect("ok");
                    hash = fnv1a_update(hash, &out);
                }
                hash
            },
        );
    }

    // Workload 4: `ops::call(&Value)` steady-state beats (200 pages x 100 = 20,000 calls)
    {
        let n_pages = 200usize;
        let ids: Vec<String> = (0..n_pages).map(|i| format!("page:{i}")).collect();
        let reqs: Vec<Value> = (0..20_000usize)
            .map(|k| {
                let id = &ids[k % n_pages];
                let now = ((k / n_pages) as u64 + 1) * 1_000 + (k % n_pages) as u64;
                json!({"id": id, "nowMs": now})
            })
            .collect();
        bench_pair(
            "ops_call_value_beat_20k (200 visible pages)",
            || {
                let mut h = before_model::Health::new();
                for (i, id) in ids.iter().enumerate() {
                    h.register(id, Kind::Page, "Agent chat", Some(i as u64), true);
                }
                let mut acc = 0u64;
                for r in &reqs {
                    let out = before_ops::call(&mut h, "beat", r).expect("ok");
                    acc = acc.wrapping_add(out["nextTickMs"].as_u64().unwrap_or(0));
                }
                acc
            },
            || {
                let mut h = Health::new();
                for (i, id) in ids.iter().enumerate() {
                    h.register(id, Kind::Page, "Agent chat", Some(i as u64), true);
                }
                let mut acc = 0u64;
                for r in &reqs {
                    let out = ops::call(&mut h, "beat", r).expect("ok");
                    acc = acc.wrapping_add(out["nextTickMs"].as_u64().unwrap_or(0));
                }
                acc
            },
        );
    }

    // Workload 5: Pure `Health::beat` + `next_tick_ms` (1,000 visible pages x 50 rounds = 50,000 beats)
    {
        let n_pages = 1_000usize;
        let ids: Vec<String> = (0..n_pages).map(|i| format!("page:{i}")).collect();
        bench_pair(
            "model_beat_50k (1,000 visible pages)",
            || {
                let mut h = before_model::Health::new();
                for (i, id) in ids.iter().enumerate() {
                    h.register(id, Kind::Page, "Agent chat", Some(i as u64), true);
                }
                let mut acc = 0u64;
                for round in 1..=50u64 {
                    for (i, id) in ids.iter().enumerate() {
                        h.beat(id, round * 2_000 + i as u64);
                        acc = acc.wrapping_add(h.next_tick_ms().unwrap_or(0));
                    }
                }
                acc
            },
            || {
                let mut h = Health::new();
                for (i, id) in ids.iter().enumerate() {
                    h.register(id, Kind::Page, "Agent chat", Some(i as u64), true);
                }
                let mut acc = 0u64;
                for round in 1..=50u64 {
                    for (i, id) in ids.iter().enumerate() {
                        h.beat(id, round * 2_000 + i as u64);
                        acc = acc.wrapping_add(h.next_tick_ms().unwrap_or(0));
                    }
                }
                acc
            },
        );
    }

    // Workload 6: Mixed FFI lifecycle (beat + input + visibility + tick + event, 10,000 ops)
    {
        let n_pages = 100usize;
        let ids: Vec<String> = (0..n_pages).map(|i| format!("page:{i}")).collect();
        let mut ops_trace: Vec<(&'static str, Vec<u8>)> = Vec::with_capacity(10_000);
        for k in 0..10_000usize {
            let id = &ids[k % n_pages];
            let now = (k as u64 + 1) * 50;
            let item = match k % 10 {
                0..=5 => ("beat", format!("{{\"id\":\"{id}\",\"nowMs\":{now}}}").into_bytes()),
                6 => (
                    "input",
                    format!("{{\"id\":\"{id}\",\"sent\":{k},\"handled\":{k},\"nowMs\":{now}}}")
                        .into_bytes(),
                ),
                7 => ("tick", format!("{{\"nowMs\":{now}}}").into_bytes()),
                8 => (
                    "event",
                    format!("{{\"id\":\"{id}\",\"event\":\"busy\",\"nowMs\":{now}}}").into_bytes(),
                ),
                _ => (
                    "visibility",
                    format!("{{\"id\":\"{id}\",\"visible\":true,\"nowMs\":{now}}}").into_bytes(),
                ),
            };
            ops_trace.push(item);
        }
        bench_pair(
            "ffi_json_mixed_10k (beat/input/tick/event/vis)",
            || {
                let mut h = before_model::Health::new();
                for id in &ids {
                    h.register(id, Kind::Page, "Agent chat", Some(0), true);
                }
                let mut hash = FNV_OFFSET;
                for (op, body) in &ops_trace {
                    let out = before_ops::call_json(&mut h, op, body).expect("ok");
                    hash = fnv1a_update(hash, &out);
                }
                hash
            },
            || {
                let mut h = Health::new();
                for id in &ids {
                    h.register(id, Kind::Page, "Agent chat", Some(0), true);
                }
                let mut hash = FNV_OFFSET;
                for (op, body) in &ops_trace {
                    let out = ops::call_json(&mut h, op, body).expect("ok");
                    hash = fnv1a_update(hash, &out);
                }
                hash
            },
        );
    }

    // Workload 7: `detail::repairing` + `detail::failed` + `detail::cause` formatting (50,000 calls)
    {
        let causes = [
            Cause::PageSilent { ms: 12_500 },
            Cause::PageInput { ms: 185_000 },
            Cause::DaemonStalled { bytes: 59_000_000_000, ms: 240_000 },
            Cause::DaemonOversize { bytes: 59_400_000_000 },
        ];
        bench_pair(
            "detail_formatting_50k (repairing/failed/cause)",
            || {
                let mut hash = FNV_OFFSET;
                for i in 0..50_000usize {
                    let c = causes[i % causes.len()];
                    let s = match i % 3 {
                        0 => {
                            before_detail::repairing(Kind::Page, c, RepairAction::ReloadPage, 2, 3)
                        }
                        1 => before_detail::failed(Kind::Page, c, 3),
                        _ => before_detail::cause(c),
                    };
                    hash = fnv1a_str(hash, &s);
                }
                hash
            },
            || {
                let mut hash = FNV_OFFSET;
                for i in 0..50_000usize {
                    let c = causes[i % causes.len()];
                    let s = match i % 3 {
                        0 => detail::repairing(Kind::Page, c, RepairAction::ReloadPage, 2, 3),
                        1 => detail::failed(Kind::Page, c, 3),
                        _ => detail::cause(c),
                    };
                    hash = fnv1a_str(hash, &s);
                }
                hash
            },
        );
    }
}
