//! The Mac's bandwidth windows of each phone link, on the session timeline
//! (cmux-next-ios/docs/OBSERVABILITY.md "Bandwidth"): what this Mac could
//! send the phone, what waited behind what, and one verdict per window.
//!
//! The numbers and the verdict are `cmux_mobile_link::bandwidth`'s, the same
//! code the phone runs for its own sending direction. This file only reads
//! the link once a second while the timeline is granted, and writes each
//! closed window as `bandwidth` events: one `link_window`, and one
//! `lane_window` per lane that moved or queued something. Nothing is read
//! while the timeline is off.

use std::time::Duration;

use cmux_mobile_link::bandwidth::{Window, Windows};
use cmux_mobile_link::dial::{LinkPath, PeerAddr};
use cmux_mobile_link::link_report::path_label;
use tokio::sync::watch;

use crate::timeline::{Event, TIMELINE, path_word};

/// The link's transport as the catalog names it.
#[must_use]
pub fn transport_word(kind: cmux_mobile_link::TransportKind) -> &'static str {
    match kind {
        cmux_mobile_link::TransportKind::WebRtc => "webrtc",
        cmux_mobile_link::TransportKind::WireGuard => "wireguard",
        cmux_mobile_link::TransportKind::Tailnet => "tailscale",
    }
}

/// What every event of one link carries.
#[derive(Debug, Clone)]
pub struct Tags {
    pub phone: String,
    pub session: String,
    pub transport: &'static str,
}

/// The events of one closed window, in the order they are recorded.
#[must_use]
pub fn events(window: &Window, tags: &Tags, route: &str) -> Vec<Event> {
    let base = |name: &'static str| {
        Event::new("bandwidth", name)
            .phone(&tags.phone)
            .hashed("link_id", &tags.session)
            .code("path", path_word(route))
            .code("transport", tags.transport)
            .id("route", route)
            .num("ms", window.ms)
    };
    let mut link = base("link_window")
        .code("verdict", window.verdict.name())
        .num("bytes_out", window.bytes_out)
        .num("bytes_in", window.bytes_in)
        .num("tx_samples", u64::from(window.tx_samples))
        .num("tx_busy_ms", window.tx_busy_ms)
        .num("tx_kbps_seen", window.tx_kbps_seen)
        .num("rx_kbps_peak", window.rx_kbps_peak)
        .num("pings", window.pings)
        .num("lost", window.lost);
    for (key, value) in [("waited", window.waited), ("behind", window.behind)] {
        if let Some(value) = value {
            link = link.code(key, value);
        }
    }
    let numbers = [
        ("tx_kbps", window.tx_kbps),
        ("tx_kbps_p50", window.tx_kbps_p50),
        ("tx_kbps_peak", window.tx_kbps_peak),
        ("rx_kbps_p50", window.rx_kbps_p50),
        ("rtt_ms", window.rtt_ms.map(u64::from)),
        ("rtt_var_ms", window.rtt_var_ms.map(u64::from)),
        ("rtt_min_ms", window.rtt_min_ms.map(u64::from)),
        ("rtt_max_ms", window.rtt_max_ms.map(u64::from)),
        ("peer_wait_ms", window.peer_wait_ms.map(u64::from)),
        ("gaps", (window.gaps > 0).then_some(u64::from(window.gaps))),
    ];
    for (key, value) in numbers {
        if let Some(value) = value {
            link = link.num(key, value);
        }
    }
    let mut all = vec![link];
    for lane in window.told_lanes() {
        all.push(
            base("lane_window")
                .code("lane", lane.lane)
                .flag("own_stream", lane.own_stream)
                .num("bytes_out", lane.bytes_out)
                .num("bytes_in", lane.bytes_in)
                .num("queued_bytes", lane.queued_bytes_max)
                .num("queue_age_ms", lane.queue_age_max_ms)
                .num("blocked_ms", lane.blocked_ms),
        );
    }
    all
}

/// Reads `link` once a second while the timeline is on and records each
/// window it closes; a path change and the link's end close the window in
/// progress. Runs until the link closes.
pub fn watch(
    link: cmux_mobile_link::Link,
    tags: Tags,
    mut path: watch::Receiver<LinkPath>,
    peer: PeerAddr,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_secs(1));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut meter: Option<Windows> = None;
        let mut closed = link.closed_state();
        let route = |path: &watch::Receiver<LinkPath>| path_label(*path.borrow(), *peer.borrow()).as_str();
        let mut on_route = route(&path);
        loop {
            let (window, ended) = tokio::select! {
                _ = tick.tick() => {
                    if !TIMELINE.is_on() {
                        meter = None;
                        continue;
                    }
                    (meter.get_or_insert_with(Windows::new).tick(link.bandwidth_reading()), false)
                }
                // The window so far belongs to the path it travelled. A path that will not
                // change again (its sender is gone) waits for the link's close instead.
                () = async {
                    if path.changed().await.is_err() {
                        std::future::pending::<()>().await;
                    }
                } => {
                    (meter.as_mut().and_then(|meter| meter.flush(tokio::time::Instant::now())), false)
                }
                () = async { let _ = closed.wait_for(Option::is_some).await; } => {
                    (meter.as_mut().and_then(|meter| meter.flush(tokio::time::Instant::now())), true)
                }
            };
            if let Some(window) = window {
                for event in events(&window, &tags, on_route) {
                    event.emit();
                }
            }
            on_route = route(&path);
            if ended {
                return;
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use cmux_mobile_link::bandwidth::{LaneWindow, Verdict};
    use serde_json::Value;

    fn window() -> Window {
        Window {
            ms: 10_000,
            bytes_out: 600_000,
            bytes_in: 40_000,
            tx_kbps: Some(410),
            tx_kbps_p50: Some(430),
            tx_kbps_peak: Some(520),
            tx_samples: 8,
            tx_busy_ms: 9_700,
            tx_kbps_seen: 900,
            rx_kbps_peak: 60,
            rx_kbps_p50: None,
            rtt_ms: Some(140),
            rtt_var_ms: Some(30),
            rtt_min_ms: Some(120),
            rtt_max_ms: Some(180),
            rtt_samples: 2,
            pings: 2,
            lost: 0,
            peer_wait_ms: None,
            gaps: 0,
            verdict: Verdict::QueueLimited,
            waited: Some("input"),
            behind: Some("bulk"),
            lanes: vec![
                LaneWindow {
                    lane: "bulk",
                    own_stream: true,
                    bytes_out: 590_000,
                    bytes_in: 30_000,
                    queued_bytes_max: 262_144,
                    queue_age_max_ms: 4_800,
                    blocked_ms: 9_300,
                },
                LaneWindow {
                    lane: "input",
                    own_stream: true,
                    bytes_out: 400,
                    bytes_in: 900,
                    queued_bytes_max: 120,
                    queue_age_max_ms: 700,
                    blocked_ms: 0,
                },
            ],
        }
    }

    /// Every word, number and flag of every event is one the catalog lists, with a listed value
    /// where the catalog closes the list: the service refuses the whole record otherwise.
    #[test]
    fn every_field_of_a_window_is_in_the_catalog() {
        let catalog: Value =
            serde_json::from_str(include_str!("../../../../contract/telemetry/timeline_event.json")).unwrap();
        let fields = catalog["fields"].as_object().unwrap();
        let timeline = crate::timeline::Timeline::new("abcd1234");
        timeline.set_mac("mac-1");
        timeline.set_granted(true);
        let tags = Tags {
            phone: "phone-1".into(),
            session: "session-1".into(),
            transport: transport_word(cmux_mobile_link::TransportKind::Tailnet),
        };
        for route in ["direct-lan", "turn", "turn-tls", "https-relay", "none"] {
            for event in events(&window(), &tags, route) {
                timeline.record_for_test(event);
            }
        }
        let ring = timeline.snapshot();
        assert_eq!(ring.len(), 15, "a link window and two lane windows per route");
        for record in &ring {
            for (key, value) in record["fields"].as_object().unwrap() {
                let spec = fields.get(key).unwrap_or_else(|| panic!("{key} is not in the catalog"));
                match spec["type"].as_str().unwrap() {
                    "code" => {
                        let word = value["code"].as_str().unwrap_or_else(|| panic!("{key} is not a word"));
                        assert!(
                            word.len() <= 40
                                && word.bytes().all(|b| b.is_ascii_lowercase()
                                    || b.is_ascii_digit()
                                    || b == b'_'
                                    || b == b'-'),
                            "{key}={word}"
                        );
                        if let Some(values) = spec["values"].as_array() {
                            assert!(
                                values.iter().any(|listed| listed == word),
                                "{key}={word} is not a listed value"
                            );
                        }
                    }
                    "number" => assert!(value.as_f64().is_some_and(|n| n >= 0.0), "{key}"),
                    "flag" => assert!(value.is_boolean(), "{key}"),
                    other => panic!("{key}: {other}"),
                }
            }
        }
        let text = ring.iter().map(ToString::to_string).collect::<String>();
        assert!(!text.contains("phone-1") && !text.contains("session-1"), "ids are hashed");
        // What a window costs to send, per end: the bytes the day's 4 MB budget is charged.
        let sizes: Vec<usize> = ring.iter().take(3).map(|record| record.to_string().len() + 2).collect();
        println!("BANDWIDTH_BYTES link_window={} lane_window={} {}", sizes[0], sizes[1], sizes[2]);
        assert!(sizes[0] < 1_200 && sizes[1] < 700, "{sizes:?}");
        let link = &ring[0]["fields"];
        assert_eq!(link.pointer("/verdict/code").and_then(Value::as_str), Some("queue_limited"));
        assert_eq!(link.pointer("/waited/code").and_then(Value::as_str), Some("input"));
        assert_eq!(link.pointer("/behind/code").and_then(Value::as_str), Some("bulk"));
        assert_eq!(link.pointer("/transport/code").and_then(Value::as_str), Some("tailscale"));
        assert_eq!(link.pointer("/tx_kbps_p50").and_then(Value::as_f64), Some(430.0));
        assert_eq!(ring[2]["fields"].pointer("/queue_age_ms").and_then(Value::as_f64), Some(700.0));
    }
}
