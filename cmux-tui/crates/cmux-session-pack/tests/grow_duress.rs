//! Duress: what one more sealed segment costs a long log packed as it grows (acpmux's
//! pack-as-it-grows seals a chat each time its log passes another 4 MiB). Leo, 2026-12-06: "i
//! have too much cpu too many threads right now we're starved again let's downsize".
//!
//! `cargo test -p cmux-session-pack --release --test grow_duress -- --ignored --nocapture`
//! (`GROW_DURESS_SEGMENTS`, default 2,000: a 2,230-segment chat was the longest one measured).
//! Prints the median and the slowest of 20 extends; with the blob index kept between packs the
//! extend's cost is its segment, whatever the log's length.

use cmux_session_pack::{Params, Store, pack, pack_after};
use std::fmt::Write as _;
use std::time::Instant;

fn lines(from: usize, count: usize, rnd: &mut impl FnMut() -> u64) -> String {
    let mut out = String::new();
    for i in from..from + count {
        let text: String =
            (0..400 + rnd() % 200).map(|_| char::from(b'a' + (rnd() % 26) as u8)).collect();
        writeln!(
            out,
            "{{\"seq\":{},\"at\":{},\"dir\":\"in\",\"kind\":\"tool_call_update\",\"msg\":{{\"out\":\"{text}\"}}}}",
            i + 1,
            1_795_000_000_000 + i as u64 * 37
        )
        .unwrap();
    }
    out
}

#[test]
#[ignore = "duress: run by hand with --release"]
fn one_more_segment_of_a_long_log() {
    let segments: usize =
        std::env::var("GROW_DURESS_SEGMENTS").ok().and_then(|v| v.parse().ok()).unwrap_or(2000);
    let params = Params { segment_bytes: 64 << 10, level: 3, ..Params::default() };
    let mut x = 0x9e37_79b9_7f4a_7c15u64;
    let mut rnd = move || {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        x
    };
    let per_segment = 120; // about 64 KiB of ~540-byte lines, each holding one blob
    let dir = tempfile::tempdir().unwrap();
    let store = Store::new(dir.path().join("store"));
    let head = dir.path().join("head.ndjson");
    let mut at = segments * per_segment;
    std::fs::write(&head, lines(0, at, &mut rnd)).unwrap();
    let started = Instant::now();
    let (mut m, _) = pack(&store, "s", &[head], &params, false).unwrap();
    let blobs: u64 = m.segments.iter().map(|s| s.blobs).sum();
    println!(
        "whole pack: {} segments, {blobs} blobs, {:.1} s",
        m.segments.len(),
        started.elapsed().as_secs_f64()
    );
    let mut took = Vec::new();
    for step in 0..20 {
        let sealed: Vec<_> = m.segments.iter().filter(|s| s.sealed).collect();
        let after = sealed.last().map(|s| s.line + s.lines).unwrap();
        // The open tail again, and one more segment's lines.
        let tail = dir.path().join(format!("tail-{step}.ndjson"));
        let open: u64 = m.segments.iter().filter(|s| !s.sealed).map(|s| s.lines).sum();
        let mut text = lines(at - open as usize, open as usize, &mut rnd);
        text.push_str(&lines(at, per_segment, &mut rnd));
        at += per_segment;
        std::fs::write(&tail, text).unwrap();
        let started = Instant::now();
        let (next, _) = pack_after(&store, "s", after, &[tail], &params).unwrap().unwrap();
        took.push(started.elapsed().as_secs_f64() * 1000.0);
        m = next;
    }
    took.sort_by(f64::total_cmp);
    println!(
        "extend by one segment: median {:.1} ms, slowest {:.1} ms (20 extends, {} segments)",
        took[took.len() / 2],
        took[took.len() - 1],
        m.segments.len()
    );
}
