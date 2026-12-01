//! "Keep Sends While Offline" (#71028) under duress: the real `ChatPromptOutbox` (FFI object, its
//! store on real disk) driven by a simulated clock and a fake Mac. Prints one `STRESS` line per
//! cell; asserts nothing is lost that the design keeps. Run:
//! `cargo test -p cmux-mobile-link-ffi --test outbox_offline_stress --release -- --nocapture --test-threads=1`
//!
//! Cells: offline an hour (flag on, off); 150 kbit/s with 300 ms RTT; the app killed at every step
//! of a queue (before and after its write, before its answer, mid photo upload); the main thread's
//! cost of a Send (push + payload kept) by queue depth.

use std::collections::{BTreeMap, HashSet};
use std::path::PathBuf;
use std::time::Instant;

use cmux_mobile_link_ffi::ChatPromptOutbox;

/// `chat_prompt_default_hold_ms()` (`cmux_composer_send::chat::DEFAULT_HOLD`, 30 s); not re-exported.
fn chat_prompt_default_hold_ms() -> u64 {
    30_000
}

const RATE_BPS: u64 = 150_000;
const RTT_MS: u64 = 300;
/// What a written prompt costs on the wire beyond its text: JSON-RPC framing, ids, blocks.
const FRAMING: u64 = 400;
const WALL0: u64 = 1_796_000_000_000;

fn tmp_store(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("outbox-stress-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir.join("held.json")
}

fn text(i: usize) -> String {
    // 20 B .. ~4 KB, a mix of short replies and pasted logs.
    let n = [20, 80, 300, 1200, 4000][i % 5];
    format!("{i:04} ") + &"x".repeat(n)
}

/// The fake Mac at the other end of one serial pipe of `RATE_BPS`, answering each prompt half an
/// RTT after its last byte arrives. Returns per-prompt tap-to-answer ms, and the delivery order.
struct Mac {
    pipe_free_at: u64,
    writing: BTreeMap<u64, Vec<String>>, // write done at -> ids
    answering: BTreeMap<u64, Vec<String>>,
    delivered: Vec<String>,
    seen: HashSet<String>,
    duplicates: usize,
}

impl Mac {
    fn new() -> Self {
        Self {
            pipe_free_at: 0,
            writing: BTreeMap::new(),
            answering: BTreeMap::new(),
            delivered: Vec::new(),
            seen: HashSet::new(),
            duplicates: 0,
        }
    }

    /// Pumps the outbox at `now`; returns false when nothing is in flight or due.
    fn step(&mut self, o: &ChatPromptOutbox, texts: &BTreeMap<String, String>, now: u64, link_up: bool) {
        if !link_up {
            return;
        }
        while let Some(req) = o.next_request(now) {
            let bytes = texts.get(&req.prompt_id).map_or(0, |t| t.len() as u64) + FRAMING;
            let start = self.pipe_free_at.max(now);
            let done = start + bytes * 8 * 1000 / RATE_BPS + RTT_MS / 2;
            self.pipe_free_at = done - RTT_MS / 2;
            self.writing.entry(done).or_default().push(req.prompt_id);
        }
        let due: Vec<u64> = self.writing.range(..=now).map(|(k, _)| *k).collect();
        for k in due {
            for id in self.writing.remove(&k).unwrap() {
                o.wrote(id.clone());
                o.progressed(now);
                if !self.seen.insert(id.clone()) {
                    self.duplicates += 1; // acpmux runs a promptId once; counted, not run twice
                } else {
                    self.delivered.push(id.clone());
                }
                self.answering.entry(now + RTT_MS / 2).or_default().push(id);
            }
        }
        let due: Vec<u64> = self.answering.range(..=now).map(|(k, _)| *k).collect();
        for k in due {
            for id in self.answering.remove(&k).unwrap() {
                o.progressed(now);
                o.answered(id);
            }
        }
    }

    fn idle(&self) -> bool {
        self.writing.is_empty() && self.answering.is_empty()
    }
}

fn in_order(delivered: &[String], ids: &[String]) -> bool {
    let want: Vec<&String> = ids.iter().filter(|i| delivered.contains(i)).collect();
    delivered.iter().collect::<Vec<_>>() == want
}

/// As the source does: the payload first, so the push writes the held file once with it.
fn push(o: &ChatPromptOutbox, id: &str, t: &str, at: u64, store: bool) {
    if store {
        o.set_payload(id.to_string(), format!("{{\"steer\":false,\"blocks\":[{:?}]}}", t));
    }
    assert!(o.push(id.to_string(), t.to_string(), vec![], false, at, at));
}

/// N sends tapped while offline for `offline_ms`, then the link comes back on a 150 kbit/s pipe.
fn offline_then_drain(n: usize, offline_ms: u64, wait_offline: bool) {
    let o = ChatPromptOutbox::new(chat_prompt_default_hold_ms(), 7);
    o.set_wait_offline(wait_offline);
    o.set_link(false, 0);
    let mut texts = BTreeMap::new();
    let mut ids = Vec::new();
    let mut tapped = BTreeMap::new();
    for i in 0..n {
        let id = format!("p{i}");
        let at = (i as u64) * 1000;
        push(&o, &id, &text(i), at, false);
        texts.insert(id.clone(), text(i));
        tapped.insert(id.clone(), at);
        ids.push(id);
    }
    let mut given_back = 0;
    let mut t = 0;
    while t < offline_ms {
        t += 1000;
        given_back += o.expire(t).len();
    }
    o.set_link(true, t);
    let up_at = t;
    let mut mac = Mac::new();
    let mut last = up_at;
    for _ in 0..600_000 {
        mac.step(&o, &texts, t, true);
        given_back += o.expire(t).len();
        if mac.idle() && o.next_request(t).is_none() && mac.delivered.len() + given_back >= n {
            break;
        }
        t += 10;
        last = t;
    }
    let lost = n - mac.delivered.len();
    println!(
        "STRESS offline n={n} offline_s={} wait_offline={wait_offline} delivered={} given_back={given_back} lost_silently={} duplicates={} in_order={} drain_after_link_up_ms={}",
        offline_ms / 1000,
        mac.delivered.len(),
        lost - given_back.min(lost),
        mac.duplicates,
        in_order(&mac.delivered, &ids),
        last - up_at,
    );
    if wait_offline {
        assert_eq!(mac.delivered.len(), n, "flag on: every send reaches the Mac");
        assert!(in_order(&mac.delivered, &ids));
    }
}

#[test]
fn offline_an_hour() {
    for &on in &[true, false] {
        offline_then_drain(50, 3_600_000, on);
    }
    offline_then_drain(50, 60_000, true);
}

/// A live but slow link: sends tapped every 500 ms on 150 kbit/s, 300 ms RTT. Tap to answered.
#[test]
fn slow_link_150kbit() {
    for &(n, gap) in &[(50usize, 500u64), (200, 100)] {
        let o = ChatPromptOutbox::new(chat_prompt_default_hold_ms(), 7);
        o.set_wait_offline(true);
        o.set_link(true, 0);
        let mut texts = BTreeMap::new();
        let mut tapped = BTreeMap::new();
        let mut ids = Vec::new();
        let mut mac = Mac::new();
        let mut given_back = 0;
        let mut answered_at: BTreeMap<String, u64> = BTreeMap::new();
        let mut t = 0u64;
        let mut next = 0usize;
        while t < 3_600_000 {
            if next < n && t >= next as u64 * gap {
                let id = format!("p{next}");
                push(&o, &id, &text(next), t, false);
                texts.insert(id.clone(), text(next));
                tapped.insert(id.clone(), t);
                ids.push(id);
                next += 1;
            }
            let before = mac.delivered.len();
            mac.step(&o, &texts, t, true);
            for id in &mac.delivered[before..] {
                answered_at.insert(id.clone(), t);
            }
            given_back += o.expire(t).len();
            if next == n && mac.idle() && o.next_request(t).is_none() {
                break;
            }
            t += 10;
        }
        let mut lat: Vec<u64> = answered_at.iter().map(|(id, a)| a - tapped[id]).collect();
        lat.sort_unstable();
        let p = |q: f64| lat.get(((lat.len() as f64 - 1.0) * q) as usize).copied().unwrap_or(0);
        let bytes: u64 = texts.values().map(|t| t.len() as u64 + FRAMING).sum();
        println!(
            "STRESS slow150k n={n} tap_gap_ms={gap} offered_kbit_s={} delivered={} given_back={given_back} in_order={} tap_to_on_mac_ms p50={} p95={} max={}",
            bytes * 8 / (n as u64 * gap).max(1),
            mac.delivered.len(),
            in_order(&mac.delivered, &ids),
            p(0.5),
            p(0.95),
            p(1.0),
        );
        assert_eq!(given_back, 0, "a live link making progress gives nothing back");
        assert_eq!(mac.delivered.len(), n);
    }
}

/// The app killed at step `kill_after` of: 0..n pushes offline, then the drain's events. A fresh
/// outbox opens the same store; everything not answered before the kill must reach the Mac once.
fn kill_once(n: usize, kill_at_ms: u64, label: &str) -> (usize, usize, usize, usize) {
    let path = tmp_store(label);
    let p = path.to_string_lossy().to_string();
    let mut texts = BTreeMap::new();
    let mut ids = Vec::new();
    let mut mac = Mac::new();
    {
        let o = ChatPromptOutbox::new(chat_prompt_default_hold_ms(), 7);
        assert!(o.open_store(p.clone(), 0, WALL0).is_empty());
        o.set_link(false, 0);
        for i in 0..n {
            let id = format!("p{i}");
            push(&o, &id, &text(i), i as u64 * 100, true);
            texts.insert(id.clone(), text(i));
            ids.push(id);
        }
        o.set_link(true, 10_000);
        let mut t = 10_000;
        while t < kill_at_ms {
            mac.step(&o, &texts, t, true);
            t += 10;
        }
        // killed: no drop-time flush counts, the file is what it is now
        std::mem::forget(o);
    }
    let answered_before: HashSet<String> = mac.delivered.iter().cloned().collect();
    let in_flight: Vec<String> = mac.writing.values().flatten().cloned().collect();
    // a write on the wire at the kill reaches the Mac anyway (the worst case for duplicates)
    for id in &in_flight {
        if mac.seen.insert(id.clone()) {
            mac.delivered.push(id.clone());
        }
    }
    let mut mac2 = Mac { seen: mac.seen.clone(), ..Mac::new() };
    let o = ChatPromptOutbox::new(chat_prompt_default_hold_ms(), 8);
    let restored = o.open_store(p, 0, WALL0 + kill_at_ms + 5_000);
    o.set_link(true, 0);
    let mut t = 0;
    while t < 600_000 {
        mac2.step(&o, &texts, t, true);
        if mac2.idle() && o.next_request(t).is_none() {
            break;
        }
        t += 10;
    }
    let on_mac: HashSet<String> = mac.seen.iter().chain(mac2.delivered.iter()).cloned().collect();
    let lost = ids.iter().filter(|i| !on_mac.contains(*i)).count();
    let _ = answered_before;
    let order = {
        let all: Vec<String> = mac.delivered.iter().chain(mac2.delivered.iter()).cloned().collect();
        in_order(&all, &ids)
    };
    assert!(order, "{label}: delivery out of tap order");
    (restored.len(), lost, mac2.duplicates, in_flight.len())
}

#[test]
fn killed_mid_queue() {
    let n = 30;
    let mut worst_lost = 0;
    let mut dups = 0;
    let mut cells = 0;
    // every 10 ms of the drain: before the link, mid write, between write and answer, after all
    for kill in (10_000..14_000).step_by(10) {
        let (_restored, lost, d, _inflight) = kill_once(n, kill, &format!("k{kill}"));
        worst_lost = worst_lost.max(lost);
        dups += d;
        cells += 1;
    }
    let (restored_offline, lost_offline, _, _) = kill_once(n, 10_000, "offline");
    println!(
        "STRESS kill n={n} kill_points={cells} worst_lost={worst_lost} duplicate_writes_total={dups} killed_offline_restored={restored_offline} killed_offline_lost={lost_offline}"
    );
    assert_eq!(worst_lost, 0);
}

/// A photo send killed while its upload runs: the photo's bytes are gone, so the store keeps it
/// as `photos_lost` and the relaunch gives its text back to the composer, not sent.
#[test]
fn killed_mid_photo_upload() {
    let path = tmp_store("photo");
    let p = path.to_string_lossy().to_string();
    {
        let o = ChatPromptOutbox::new(chat_prompt_default_hold_ms(), 7);
        o.open_store(p.clone(), 0, WALL0);
        o.set_link(false, 0);
        push(&o, "t0", "before the photo", 0, true);
        assert!(o.push("ph".into(), "look at this".into(), vec!["u1".into()], false, 100, 100));
        push(&o, "t1", "after the photo", 200, true);
        o.upload_progressed("u1".into(), 5_000);
        std::mem::forget(o);
    }
    let o = ChatPromptOutbox::new(chat_prompt_default_hold_ms(), 8);
    let back = o.open_store(p, 0, WALL0 + 60_000);
    let restored: Vec<String> = back.iter().map(|r| r.prompt_id.clone()).collect();
    let photo = back.iter().find(|r| r.prompt_id == "ph");
    println!(
        "STRESS kill_mid_photo_upload sent=[t0,ph,t1] restored={restored:?} photo_send_given_back={}",
        photo.is_some_and(|r| r.photos_lost)
    );
    assert_eq!(restored, ["t0", "ph", "t1"], "nothing tapped is lost");
    let photo = photo.expect("the photo send comes back");
    assert!(photo.photos_lost && photo.text == "look at this", "its text goes back to the composer");
}

/// Main-thread cost of one Send with the store on: set_payload, then push, which rewrites the
/// whole held file once. Wall clock, real disk, by how many sends are already held.
#[test]
fn send_cost_by_queue_depth() {
    for &depth in &[0usize, 10, 100, 500] {
        let path = tmp_store(&format!("cost{depth}"));
        let o = ChatPromptOutbox::new(chat_prompt_default_hold_ms(), 7);
        o.open_store(path.to_string_lossy().to_string(), 0, WALL0);
        o.set_link(false, 0);
        for i in 0..depth {
            push(&o, &format!("h{i}"), &text(i), i as u64, true);
        }
        let mut us = Vec::new();
        for k in 0..20 {
            let id = format!("m{k}");
            let s = Instant::now();
            push(&o, &id, &text(k), 1_000_000 + k as u64, true);
            us.push(s.elapsed().as_micros() as u64);
        }
        us.sort_unstable();
        let size = std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
        println!(
            "STRESS send_cost held={depth} file_kb={} push_plus_keep_us p50={} max={}",
            size / 1024,
            us[us.len() / 2],
            us[us.len() - 1]
        );
    }
}
