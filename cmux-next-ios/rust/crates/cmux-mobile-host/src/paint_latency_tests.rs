use super::*;

#[test]
fn redraw_lines_get_an_id_others_do_not() {
    assert!(is_redraw(br#"{"data":"aGk=","event":"output","surface":1}"#));
    assert!(is_redraw(br#"{"event":"agent-cli-lean","f":"AAA="}"#));
    assert!(!is_redraw(br#"{"event":"size-state","surface":1}"#));
    assert!(!is_redraw(br#"{"id":3,"ok":true,"result":{}}"#));
    assert!(!is_redraw(b"not json \"event\":\"output\""));
    let line = with_seq(br#"{"data":"aGk=","event":"output","surface":1}"#.to_vec(), 42);
    assert_eq!(line, br#"{"data":"aGk=","event":"output","surface":1,"pseq":42}"#);
    let line = with_seq(b"{\"event\":\"output\"}\n".to_vec(), 7);
    assert_eq!(line, b"{\"event\":\"output\",\"pseq\":7}\n");
    let parsed: serde_json::Value = serde_json::from_slice(&line).unwrap();
    assert_eq!(parsed["pseq"], 7);
    // Not an object's end: left as it is.
    assert_eq!(with_seq(b"{\"event\":\"output\"\n".to_vec(), 7), b"{\"event\":\"output\"\n");
}

#[test]
fn the_writer_finds_the_id_at_the_end() {
    assert_eq!(trailing_seq(b"{\"a\":1,\"pseq\":12}\n"), Some(12));
    assert_eq!(trailing_seq(b"{\"a\":1,\"pseq\":12}"), Some(12));
    assert_eq!(trailing_seq(b"{\"a\":1,\"xpseq\":12}"), None);
    assert_eq!(trailing_seq(b"{\"a\":12}"), None);
    assert_eq!(trailing_seq(b"{\"pseq\":}"), None);
    assert_eq!(trailing_seq(b"plain text\n"), None);
}

#[test]
fn the_ring_keeps_the_newest_stamps_in_order() {
    let mut ring = Stamps::default();
    let first = ring.push(1_000);
    assert_eq!(first.seq, 1);
    assert_eq!(ring.get(1), Some((1_000, None)));
    first.flushed.set(1_500);
    assert_eq!(ring.get(1), Some((1_000, Some(1_500))));
    for i in 0..RING as i64 {
        ring.push(2_000 + i);
    }
    assert_eq!(ring.get(1), None, "the oldest went");
    assert_eq!(ring.get(2), Some((2_000, None)));
    assert_eq!(ring.get(RING as u64 + 1), Some((2_000 + RING as i64 - 1, None)));
    assert_eq!(ring.get(RING as u64 + 2), None, "not stamped yet");
    assert_eq!(ring.get(0), None);
}

#[test]
fn the_offset_is_the_midpoint_of_the_shortest_round_trip() {
    // The Mac runs 500 ms ahead; one way 20 ms, 1 ms on the Mac.
    let clean = Clock { t0: 1000.0, t1: 1520.0, t2: 1521.0, t3: 1041.0 };
    assert_eq!(clean.offset_ms(), 500.0);
    assert_eq!(clean.rtt_ms(), 40.0);
    // Queued 100 ms on the way back: a worse estimate, and a longer trip.
    let queued = Clock { t0: 2000.0, t1: 2520.0, t2: 2521.0, t3: 2141.0 };
    assert_eq!(queued.offset_ms(), 450.0);
    assert_eq!(Clock::best(&[queued, clean]), Some(clean));
    // A sample whose phone times run backward is not one.
    let bad = Clock { t0: 10.0, t1: 0.0, t2: 0.0, t3: 5.0 };
    assert_eq!(Clock::best(&[bad]), None);
    assert_eq!(Clock::best(&[]), None);
}

#[test]
fn a_report_splits_into_mac_wire_and_phone() {
    // The Mac 500 ms ahead of the phone. Line 1: read at Mac 10 000, flushed 2 ms later,
    // received 30 ms later (phone 9 532), painted 9 ms after that.
    let lookup = |seq: u64| match seq {
        1 => Some((10_000_000, Some(10_002_000))),
        2 => Some((10_100_000, Some(10_104_000))),
        3 => Some((10_200_000, None)),
        _ => None,
    };
    let report = Report {
        program: Some("claude".into()),
        app: None,
        samples: vec![
            [1.0, 9_532.0, 9_541.0],
            [2.0, 9_640.0, 9_657.0],
            [3.0, 9_700.0, 9_708.0],
            [99.0, 9_800.0, 9_801.0],
        ],
        clock: vec![[1000.0, 1520.0, 1521.0, 1041.0], [2000.0, 2520.0, 2521.0, 2141.0]],
        rtt_ms: Some(40),
        load: Some("sim".into()),
        agent_cli_hybrid: Some(false),
        transports: vec!["stream".into(), "datagram".into(), "stream".into(), "datagram".into()],
    };
    let s = summarize(report, "phone-1", 5, lookup);
    assert_eq!((s.samples, s.joined), (4, 3), "seq 99 went out of the ring");
    assert_eq!(s.offset_ms, Some(500.0));
    assert_eq!(s.clock_rtt_ms, Some(40.0));
    let mac = s.mac.unwrap();
    assert_eq!((mac.n, mac.p50_ms, mac.max_ms), (2, 2.0, 4.0), "seq 3 never flushed");
    let wire = s.wire.unwrap();
    assert_eq!((wire.n, wire.p50_ms, wire.max_ms), (2, 30.0, 36.0));
    let paint = s.phone_paint.unwrap();
    assert_eq!((paint.n, paint.p50_ms, paint.max_ms), (4, 8.0, 17.0), "the phone's own part needs no stamp");
    let total = s.total.unwrap();
    assert_eq!((total.n, total.p50_ms, total.max_ms), (3, 41.0, 57.0), "41, 57 and 8 ms");
    assert_eq!(s.offset_error_ms, Some(20.0), "half the best probe's 40 ms round trip");
    assert_eq!(s.last_total_ms, Some(8.0), "the newest joined sample, seq 3");
    let answer: serde_json::Value = serde_json::from_slice(&s.answer()).unwrap();
    assert_eq!(answer["kind"], "paint-summary");
    assert!(answer.get("phone").is_none(), "the phone's own name does not go back to it");
    assert_eq!(answer["total"]["p95_ms"], 57.0);
    assert_eq!(answer["offset_error_ms"], 20.0);
    assert_eq!(answer["last_total_ms"], 8.0);
    let transports: Vec<(&str, usize)> = s.transports.iter().map(|(k, v)| (k.as_str(), *v)).collect();
    assert_eq!(transports, [("datagram", 2), ("stream", 2)], "which path painted each frame");
}

#[test]
fn without_a_clock_only_the_parts_on_one_clock_are_reported() {
    let report = Report {
        program: None,
        app: None,
        samples: vec![[1.0, 100.0, 108.0]],
        clock: vec![],
        rtt_ms: None,
        load: None,
        agent_cli_hybrid: None,
        transports: Vec::new(),
    };
    let s = summarize(report, "p", 0, |_| Some((0, Some(3_000))));
    assert_eq!(s.mac.map(|p| p.p50_ms), Some(3.0));
    assert_eq!(s.phone_paint.map(|p| p.p50_ms), Some(8.0));
    assert!(s.wire.is_none() && s.total.is_none() && s.offset_ms.is_none());
    let line = serde_json::to_value(&s).unwrap();
    assert_eq!(line["kind"], "paint");
    assert!(line.get("wire").is_none());
    assert!(line.get("transports").is_none(), "no path said, none written");
}

#[test]
fn stamp_line_marks_only_redraws() {
    let (line, mark) = stamp_line(br#"{"id":1,"ok":true}"#.to_vec());
    assert!(mark.is_none());
    assert_eq!(line, br#"{"id":1,"ok":true}"#);
    let (line, mark) = stamp_line(b"{\"data\":\"aGk=\",\"event\":\"output\",\"surface\":1}\n".to_vec());
    let parsed: serde_json::Value = serde_json::from_slice(&line).unwrap();
    let seq = parsed["pseq"].as_u64().unwrap();
    let (produced, flushed) = lookup(seq).unwrap();
    assert!(produced > 0 && flushed.is_none());
    assert_eq!(trailing_seq(&line), Some(seq));
    assert_eq!(flush_mark(&line), mark);
    mark.unwrap().set(produced + 250);
    assert_eq!(lookup(seq), Some((produced, Some(produced + 250))));
}
