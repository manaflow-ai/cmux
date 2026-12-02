use super::*;

fn pings(sent: u64, answered: u64, waiting: u64, samples: &[u32]) -> PingStats {
    PingStats { sent, answered, waiting, samples: samples.to_vec() }
}

#[test]
fn keys_ride_the_stat_with_their_spikes_and_stay_under_the_frame_cap() {
    let up = Instant::now();
    let mut reporter = Reporter::new(TransportKind::WireGuard, LinkPath::Turn, up);
    let stat =
        reporter.build(Reason::Periodic, up + PERIOD, &pings(6, 6, 0, &[40; 6]), None, None, true).unwrap();
    let none = stat.clone().with_keys(&key_echo::Window::default(), up);
    let json: serde_json::Value = serde_json::from_str(&none.to_text()).unwrap();
    assert!(json.get("echo").is_none() && json.get("spikes").is_none() && json.get("spikeCount").is_none());
    let mut keys = key_echo::Window::default();
    for i in 0..2000u32 {
        keys.ack(30 + i % 50);
        keys.echo(
            if i % 97 == 0 { 590_000 + i } else { 45 },
            (i % 2 == 0).then_some(599_999),
            up + Duration::from_secs(u64::from(i)),
        );
    }
    let text = stat.with_keys(&keys, up).to_text();
    assert!(text.len() <= MAX_FRAME_BYTES, "{} bytes: {text}", text.len());
    let json: serde_json::Value = serde_json::from_str(&text).unwrap();
    assert_eq!(json["echo"]["p50"], 45);
    assert_eq!(json["spikeCount"], 21);
    assert_eq!(json["spikes"].as_array().unwrap().len(), key_echo::MAX_SPIKES);
    assert_eq!(json["spikes"][0][0], 1940, "seconds since up of the slowest");
}

#[test]
fn rtt_summary_is_nearest_rank_and_clamped() {
    assert_eq!(RttSummary::of(&[]), None);
    assert_eq!(RttSummary::of(&[40]), Some(RttSummary { n: 1, p50: 40, p95: 40, max: 40 }));
    let samples: Vec<u32> = (1..=100).collect();
    assert_eq!(RttSummary::of(&samples), Some(RttSummary { n: 100, p50: 50, p95: 95, max: 100 }));
    assert_eq!(RttSummary::of(&[30, 10, 20]).unwrap().p50, 20);
    assert_eq!(RttSummary::of(&[u32::MAX]).unwrap().max, MAX_MS);
}

#[test]
fn the_first_stat_carries_setup_and_marks_and_the_shape_matches_the_contract() {
    let up = Instant::now();
    let timeline = Timeline::starting_at(up - Duration::from_millis(500));
    timeline.mark("signaling_open");
    timeline.mark("not_a_listed_mark");
    timeline.mark("first_pong");
    let mut reporter = Reporter::new(TransportKind::WireGuard, LinkPath::Direct, up);
    let stat = reporter
        .build(
            Reason::First,
            up + Duration::from_secs(1),
            &pings(1, 1, 0, &[42]),
            Some(&timeline),
            None,
            true,
        )
        .unwrap();
    let json: serde_json::Value = serde_json::from_str(&stat.to_text()).unwrap();
    assert_eq!(json["type"], "link_stat");
    assert_eq!(json["v"], 1);
    assert_eq!(json["transport"], "wireguard");
    assert_eq!(json["path"], "direct");
    assert_eq!(json["reason"], "first");
    assert_eq!(json["rtt"], serde_json::json!({"n":1,"p50":42,"p95":42,"max":42}));
    assert_eq!(json["pings"], 1);
    assert_eq!(json["lost"], 0);
    assert_eq!(json["net"], "cellular");
    assert_eq!(json["upS"], 1);
    assert!(json["setupMs"].as_u64().unwrap() >= 500);
    let marks = json["marks"].as_object().unwrap();
    assert!(marks.contains_key("signaling_open") && marks.contains_key("first_pong"));
    assert!(!marks.contains_key("not_a_listed_mark"));
    assert!(json.get("end").is_none());
    // Later stats carry neither setup nor marks.
    let next = reporter
        .build(Reason::Periodic, up + PERIOD, &pings(5, 4, 1, &[]), Some(&timeline), None, false)
        .unwrap();
    assert_eq!((next.setup_ms, next.marks.len(), next.rtt), (None, 0, None));
    assert_eq!((next.pings, next.lost), (4, 0));
}

#[test]
fn loss_counts_pings_neither_answered_nor_waiting_once() {
    let up = Instant::now();
    let mut reporter = Reporter::new(TransportKind::WebRtc, LinkPath::Turn, up);
    let a = reporter.build(Reason::First, up, &pings(4, 2, 1, &[]), None, None, false).unwrap();
    assert_eq!((a.pings, a.lost), (4, 1));
    // The waiting one was lost too; nothing counted twice.
    let b = reporter.build(Reason::Periodic, up + PERIOD, &pings(6, 4, 0, &[]), None, None, false).unwrap();
    assert_eq!((b.pings, b.lost), (2, 1));
    // A late pong (answered grows past what was counted) never takes loss below zero.
    let c =
        reporter.build(Reason::Periodic, up + PERIOD * 2, &pings(6, 6, 0, &[]), None, None, false).unwrap();
    assert_eq!((c.pings, c.lost), (0, 0));
}

#[test]
fn every_stat_is_bounded_whatever_its_numbers() {
    let up = Instant::now();
    let timeline = Timeline::starting_at(up);
    for name in MARKS {
        timeline.mark(name);
    }
    let mut reporter = Reporter::new(TransportKind::WireGuard, LinkPath::TurnTls, up);
    for _ in 0..50 {
        reporter.path_changed(LinkPath::Direct, up);
        reporter.path_changed(LinkPath::TurnTls, up);
    }
    let huge = pings(u64::MAX, 0, 0, &vec![u32::MAX; PingStats::MAX_SAMPLES]);
    reporter.path_changed(LinkPath::Hop, up);
    let mut stat = reporter
        .build(
            Reason::End,
            up + Duration::from_secs(10 * 365 * 86_400),
            &huge,
            Some(&timeline),
            Some("keepalive timed out"),
            true,
        )
        .unwrap();
    stat.hop = Some(
        HopStats { srtt_ms: u64::MAX, loss_permille: u16::MAX, resent: u64::MAX, repaired: u64::MAX }
            .bounded(),
    );
    stat.portmap = Some(PortmapStat { by: "nat-pmp", used: false });
    let mut wait = OutboxWait::default();
    wait.record(u64::MAX);
    stat = stat.with_outbox(&wait);
    assert_eq!(stat.outbox_us.unwrap().max, crate::outbox_wait::MAX_US);
    let m = crate::outbox_wait::MAX_US;
    stat.outbox_us = Some(OutboxWaitSummary { n: 100_000_000, p50: m, p95: m, p99: m, max: m });
    let text = stat.to_text();
    assert!(text.len() <= MAX_FRAME_BYTES, "{} bytes: {text}", text.len());
    assert!(text.contains(r#""portmap":{"by":"nat-pmp","used":false}"#), "{text}");
    assert_eq!(stat.marks.len(), MARKS.len());
    assert_eq!(stat.end, Some("keepalive"));
    assert!(stat.lost <= stat.pings);
    // Nothing after the end stat.
    assert!(reporter.build(Reason::Periodic, up, &huge, None, None, false).is_none());
}

#[test]
fn cadence_one_per_period_and_path_changes_at_most_one_per_gap() {
    let up = Instant::now();
    let mut reporter = Reporter::new(TransportKind::WireGuard, LinkPath::Direct, up);
    assert_eq!(reporter.next_periodic(), up + PERIOD);
    // Before the first stat a change is only counted.
    assert!(!reporter.path_changed(LinkPath::Turn, up + Duration::from_secs(1)));
    let first = up + Duration::from_secs(2);
    reporter.build(Reason::First, first, &PingStats::default(), None, None, false).unwrap();
    assert_eq!(reporter.next_periodic(), first + PERIOD);
    // The same path is no change; a change inside the gap is counted, not sent.
    assert!(!reporter.path_changed(LinkPath::Turn, first + Duration::from_secs(20)));
    assert!(!reporter.path_changed(LinkPath::Direct, first + PATH_GAP - Duration::from_millis(1)));
    assert!(reporter.path_changed(LinkPath::Turn, first + PATH_GAP));
    let stat =
        reporter.build(Reason::Path, first + PATH_GAP, &PingStats::default(), None, None, false).unwrap();
    assert_eq!((stat.path, stat.switches), ("turn", 3));
    assert_eq!(reporter.next_periodic(), first + PATH_GAP + PERIOD);
}

#[test]
fn end_reasons_are_fixed_words() {
    assert_eq!(end_kind("closed by the app"), "app");
    assert_eq!(end_kind("keepalive timed out"), "keepalive");
    assert_eq!(end_kind("transport closed"), "transport");
    assert_eq!(end_kind("something 10.0.0.1 said"), "other");
}
