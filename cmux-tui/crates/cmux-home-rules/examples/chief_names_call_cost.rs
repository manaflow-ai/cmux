//! RFD 0226 (cmuxterm-hq docs/rfd/0226-chrome-threading-model.md), open question 1: what one
//! `cmux_home_call` costs with its JSON. Times `call_json` (all `cmux_home_call` wraps besides a
//! `catch_unwind` and a boxed reply) for the two ops one uncached Chief-names read made before
//! cmux#62105 (`chief_settings.localRecords` over every inbox row, then `chief_settings.namesAll`),
//! plus `chief_settings.namesOf` as a fixed-size (`constant`) op. The request encode and reply
//! decode are serde_json here; the app's are Swift `JSONEncoder`/`JSONDecoder`, not timed.
//!
//! `CARGO_PROFILE_RELEASE_OPT_LEVEL=z cargo run --release -p cmux-home-rules --example chief_names_call_cost`

use std::collections::BTreeMap;
use std::hint::black_box;
use std::time::Instant;

use serde_json::{Value, json};

fn rows(n: usize) -> Value {
    let rows: Vec<Value> = (0..n)
        .map(|i| {
            let kind = if i % 2 == 0 { "chief" } else { "conversation" };
            json!({ "id": format!("conv-{i:06}-a1b2c3d4"), "kind": kind, "name": format!("Chief number {i}") })
        })
        .collect();
    json!({ "rows": rows })
}

/// Median and p99 in µs of `iters` runs of `f`.
fn time(iters: usize, mut f: impl FnMut()) -> (f64, f64) {
    for _ in 0..iters / 10 + 1 {
        f();
    }
    let mut samples: Vec<f64> = (0..iters)
        .map(|_| {
            let start = Instant::now();
            f();
            start.elapsed().as_secs_f64() * 1e6
        })
        .collect();
    samples.sort_by(f64::total_cmp);
    (samples[iters / 2], samples[iters * 99 / 100])
}

fn main() {
    let of = serde_json::to_vec(&json!({ "state": {}, "conversation": "conv-000001-a1b2c3d4", "record": "Chief one" }))
        .unwrap();
    let (med, p99) = time(20_000, || {
        black_box(cmux_home_rules::call_json("chief_settings.namesOf", black_box(&of)).unwrap());
    });
    println!("BRIDGE-COST op=namesOf(constant) n=1 median_us={med:.2} p99_us={p99:.2}");

    for n in [50usize, 200, 1_000, 5_000] {
        let request = rows(n);
        let iters = if n >= 1_000 { 500 } else { 2_000 };
        let (med, p99) = time(iters, || {
            // One uncached chiefNames read: encode rows, localRecords, decode, encode records, namesAll, decode.
            let bytes = serde_json::to_vec(black_box(&request)).unwrap();
            let reply = cmux_home_rules::call_json("chief_settings.localRecords", &bytes).unwrap();
            let records: BTreeMap<String, String> = serde_json::from_slice(&reply).unwrap();
            let all = serde_json::to_vec(&json!({ "state": {}, "records": records })).unwrap();
            let names = cmux_home_rules::call_json("chief_settings.namesAll", &all).unwrap();
            black_box(serde_json::from_slice::<BTreeMap<String, String>>(&names).unwrap());
        });
        println!("BRIDGE-COST op=chiefNames(localRecords+namesAll, 2 calls) n={n} median_us={med:.1} p99_us={p99:.1}");
    }
}
