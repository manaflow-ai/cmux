//! A replay of one busy daemon's outbox over simulated hours (2026-12-02), through the real
//! `Book` change and sweep path: how many deliveries it holds and what the process's RSS is at
//! 0, 1, 3, 6, 12 hours and beyond. Run with `--ignored --nocapture`; it prints a table.
//!
//! The shape is measured from that daemon's `outbox.json` (sizes and timestamps only, no bodies):
//! about 3,300 plain deliveries a day (140 an hour), 25% of them ending open on their peer, 10%
//! failed, the rest delivered and closed, about 4 KB each as JSON; about 10 team receipts an hour
//! of 380 bytes; and at the start 4,875 open ones spread over 18 days.
//!
//! Time is the real clock's: simulated hour h is stamped `now - (H - h)` hours, so what a sweep
//! ages out by real time is only what is older than a day, which spares the open ones either way.

use super::*;
use crate::hub::outbox::tests::delivery;

/// Open deliveries at the start by days of age (0..=18), from the measured file.
const OPEN_BY_DAY: [usize; 19] =
    [288, 827, 1285, 352, 412, 226, 480, 185, 241, 231, 268, 3, 1, 14, 51, 6, 1, 3, 1];
const HOUR_MS: u64 = 3_600_000;

fn rss_mb() -> u64 {
    std::process::Command::new("ps")
        .args(["-o", "rss=", "-p", &std::process::id().to_string()])
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().parse::<u64>().unwrap_or(0))
        .unwrap_or(0)
        / 1024
}

fn env_hours() -> u64 {
    std::env::var("ACPMUX_REPLAY_HOURS").ok().and_then(|v| v.parse().ok()).unwrap_or(168)
}

fn put(book: &mut Book, n: &mut usize, body: &str, at: u64, kind: &str) {
    *n += 1;
    let mut d = delivery(*n);
    d.created_at = at;
    d.updated_at = at;
    match kind {
        "open" => {
            d.state = State::Delivered;
            d.open_on_peer = true;
        }
        "failed" => d.state = State::Failed,
        "mesh" => {
            d.id = format!("mesh:{n}");
            d.state = State::Delivered;
            d.request = json!({"teamOrigin": true, "text": "receipt ".repeat(8)});
        }
        _ => d.state = State::Delivered,
    }
    if kind != "mesh" {
        d.request = json!({"sessionId": "lane", "_meta": {"acpmux": {"promptId":
            format!("p-{n}")}}, "params": {"prompt": [{"type": "text", "text": body}]}});
        d.accepted = Some(json!({"ok": true, "note": "x".repeat(300)}));
    }
    let id = d.id.clone();
    book.deliveries.insert(id.clone(), d);
    book.dirty.insert(id.clone());
    book.changed_one(&id);
}

fn sample(book: &Book, h: u64) -> usize {
    let open = book.deliveries.values().filter(|d| d.open_on_peer).count();
    println!(
        "replay h={h:>4} open={open:>6} held={:>6} rss_mb={}",
        book.deliveries.len(),
        rss_mb()
    );
    open
}

#[test]
#[ignore = "a bench: prints a table"]
fn replay_a_busy_daemons_outbox_over_simulated_hours() {
    let total_hours = env_hours();
    let start = crate::store::now_ms() - total_hours * HOUR_MS;
    let body = "a retained message body ".repeat(140);
    let mut book = Book::default();
    let mut n = 0usize;
    for (day, count) in OPEN_BY_DAY.iter().enumerate() {
        for k in 0..*count {
            let at = start - day as u64 * 24 * HOUR_MS - (k as u64 * 24 * HOUR_MS / *count as u64);
            put(&mut book, &mut n, &body, at, "open");
        }
    }
    let mut open_at_end = sample(&book, 0);
    for h in 1..=total_hours {
        for k in 0..140u64 {
            let at = start + (h - 1) * HOUR_MS + k * HOUR_MS / 140;
            let kind = match k % 20 {
                0..=4 => "open",
                5 | 6 => "failed",
                _ => "plain",
            };
            put(&mut book, &mut n, &body, at, kind);
            if k % 14 == 0 {
                put(&mut book, &mut n, &body, at, "mesh");
            }
        }
        if [1, 3, 6, 12, 24, 72, 168].contains(&h) || h == total_hours {
            open_at_end = sample(&book, h);
        }
    }
    println!("replay done: open at end {open_at_end}");
    if std::env::var("ACPMUX_REPLAY_ASSERT_BOUND").is_ok() {
        assert!(open_at_end <= 5_500, "{open_at_end} open deliveries kept after {total_hours} h");
    }
}
