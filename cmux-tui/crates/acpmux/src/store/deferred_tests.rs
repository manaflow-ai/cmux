#![cfg(acpmux_tests_rest)]

use super::*;
use crate::store::EventRecord;
use serde_json::Value;
use std::collections::BTreeSet;
use std::fs::File;
use std::io::{BufRead, BufReader};
use std::path::Path;

/// The PR's Performance table: each chat log under `ACPMUX_DEFERRAL_LOGS` (session folders,
/// `:`-separated) as this module would have stored it, and whether its transcript replays the same
/// at every record that is not the agent's stream and at the end. Run with
/// `ACPMUX_DEFERRAL_LOGS=... cargo test -p acpmux --release --lib -- --ignored --nocapture deferral_perf`.
#[test]
#[ignore = "a measurement, not a check"]
fn deferral_perf() {
    use crate::transcript::Transcript;
    let Ok(dirs) = std::env::var("ACPMUX_DEFERRAL_LOGS") else { return };
    let size = |r: &EventRecord| serde_json::to_string(r).unwrap().len() + 1;
    let apply =
        |t: &mut Transcript, r: &EventRecord| t.apply_event(&serde_json::to_value(r).unwrap());
    for dir in dirs.split(':') {
        let mut files: Vec<_> = std::fs::read_dir(Path::new(dir).join("events"))
            .unwrap()
            .filter_map(|e| e.ok().map(|e| e.path()))
            .filter(|p| p.extension().is_some_and(|x| x == "ndjson"))
            .collect();
        files.sort();
        let mut deferral = Deferral::default();
        let (mut sent, mut kept) = (Transcript::default(), Transcript::default());
        // Bytes in and out, all and `tool_call_update` alone.
        let (mut bytes, mut tcu) = ([0usize; 2], [0usize; 2]);
        let (mut seq, mut calls, mut prompts, mut checks, mut differ) =
            (0u64, BTreeSet::new(), 0, 0, 0);
        let store = |r: EventRecord, side: usize, bytes: &mut [usize; 2], tcu: &mut [usize; 2]| {
            bytes[side] += size(&r);
            if r.kind == "tool_call_update" {
                tcu[side] += size(&r);
            }
            r
        };
        for file in files {
            for line in BufReader::new(File::open(file).unwrap()).lines() {
                let Ok(rec) = serde_json::from_str::<EventRecord>(&line.unwrap()) else { continue };
                if let Some(id) =
                    rec.msg.pointer("/params/update/toolCallId").and_then(Value::as_str)
                {
                    calls.insert(id.to_owned());
                }
                prompts += usize::from(rec.kind == "user_message" && rec.dir == "mux");
                let keep = deferral.keep(&rec.dir, &rec.kind, &rec.msg, rec.at, true);
                let mut out: Vec<EventRecord> = keep
                    .before
                    .into_iter()
                    .map(|(kind, msg)| EventRecord {
                        seq: 0,
                        at: rec.at,
                        dir: "in".into(),
                        kind: kind.into(),
                        msg,
                        host_seq: None,
                    })
                    .collect();
                let late = out.len();
                out.push(EventRecord {
                    msg: keep.stored.unwrap_or_else(|| rec.msg.clone()),
                    ..rec.clone()
                });
                for (i, mut r) in out.into_iter().enumerate() {
                    seq += 1;
                    r.seq = seq;
                    if i == late {
                        if !streams(&rec.dir, &rec.kind, &rec.msg) {
                            checks += 1;
                            differ += usize::from(sent.items != kept.items);
                        }
                        apply(
                            &mut sent,
                            &store(EventRecord { seq, ..rec.clone() }, 0, &mut bytes, &mut tcu),
                        );
                    }
                    apply(&mut kept, &store(r, 1, &mut bytes, &mut tcu));
                }
            }
        }
        for (kind, msg) in deferral.take_all() {
            seq += 1;
            let r = EventRecord {
                seq,
                at: 0,
                dir: "in".into(),
                kind: kind.into(),
                msg,
                host_seq: None,
            };
            apply(&mut kept, &store(r, 1, &mut bytes, &mut tcu));
        }
        let same_end = sent.items == kept.items;
        let mb = |b: usize| b as f64 / 1e6;
        let (n, p) = (calls.len().max(1) as f64, prompts.max(1) as f64);
        println!(
            "{dir}: log {:.1} -> {:.1} MB ({:+.0}%), tool_call_update {:.1} -> {:.1} MB, per call {:.1} -> {:.1} KB, per prompt {:.2} -> {:.2} MB; transcript differs at {differ} of {checks} checkpoints, same at end: {same_end}",
            mb(bytes[0]),
            mb(bytes[1]),
            100.0 * (mb(bytes[1]) - mb(bytes[0])) / mb(bytes[0]),
            mb(tcu[0]),
            mb(tcu[1]),
            tcu[0] as f64 / n / 1e3,
            tcu[1] as f64 / n / 1e3,
            mb(bytes[0]) / p,
            mb(bytes[1]) / p,
        );
    }
}
