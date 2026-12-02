use super::*;

fn pan(intervals: Vec<f64>) -> Pan {
    Pan {
        kind: "tui".into(),
        program: Some("claude\n".into()),
        app: Some("1.0 (7)".into()),
        expected_ms: 8.33,
        intervals_ms: intervals,
        rows: None,
        bytes_in: None,
        rtt_ms: None,
        painted: None,
    }
}

#[test]
fn a_smooth_pan_has_no_hitches() {
    let s = summarize(pan(vec![8.33; 120]), "phone-1", 5).unwrap();
    assert_eq!((s.frames, s.hitches, s.dropped), (120, 0, 0));
    assert_eq!((s.p50_ms, s.p95_ms, s.max_ms), (8.33, 8.33, 8.33));
    assert_eq!(s.hitch_ms_per_s, 0.0);
    assert_eq!(s.program.as_deref(), Some("claude"), "control characters go");
    assert_eq!(s.duration_ms, 999.6);
    assert_eq!((s.rows, s.bytes_per_s, s.rtt_ms), (None, None, None), "an older phone says no load");
}

#[test]
fn late_frames_count_as_hitches_and_drops() {
    // 96 on time, then a 2-frame and a 4-frame interval, then two on time.
    let mut intervals = vec![8.33; 96];
    intervals.extend([16.67, 33.33, 8.33, 8.33]);
    let s = summarize(pan(intervals), "phone-1", 5).unwrap();
    assert_eq!(s.frames, 100);
    assert_eq!(s.hitches, 2);
    assert_eq!(s.dropped, 1 + 3);
    assert_eq!(s.max_ms, 33.33);
    assert_eq!(s.p50_ms, 8.33);
    assert_eq!(s.p95_ms, 8.33);
    assert!(s.hitch_ms_per_s > 30.0 && s.hitch_ms_per_s < 40.0, "{}", s.hitch_ms_per_s);
}

#[test]
fn percentiles_are_nearest_rank_like_the_phone() {
    assert_eq!(percentile(&[1.0, 2.0, 3.0, 4.0], 0.5), 2.0);
    assert_eq!(percentile(&[1.0, 2.0, 3.0, 4.0], 0.95), 4.0);
    assert_eq!(percentile(&[], 0.5), 0.0);
}

#[test]
fn out_of_range_pans_are_refused() {
    let mut bad = pan(vec![8.0]);
    bad.kind = "feed".into();
    assert_eq!(summarize(bad, "p", 0), Err(Invalid::Kind));
    let mut bad = pan(vec![8.0]);
    bad.expected_ms = 0.0;
    assert_eq!(summarize(bad, "p", 0), Err(Invalid::Expected));
    assert_eq!(summarize(pan(vec![]), "p", 0), Err(Invalid::Intervals));
    assert_eq!(summarize(pan(vec![8.0, -1.0]), "p", 0), Err(Invalid::Intervals));
    assert_eq!(summarize(pan(vec![8.0, f64::NAN]), "p", 0), Err(Invalid::Intervals));
    assert_eq!(summarize(pan(vec![8.0; MAX_INTERVALS + 1]), "p", 0), Err(Invalid::Intervals));
}

#[test]
fn a_pan_line_lands_as_one_json_line() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("phone-frames.jsonl");
    let line = br#"{"kind":"scrollback","program":"zsh","expected_ms":16.67,"intervals_ms":[16.6,16.7,50.1],"rows":12000,"bytes_in":8340,"rtt_ms":41}"#;
    record(line, "phone-1", &path).unwrap();
    assert_eq!(record(b"not json", "phone-1", &path), Err(Invalid::Json));
    let text = std::fs::read_to_string(&path).unwrap();
    let rows: Vec<serde_json::Value> = text.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["phone"], "phone-1");
    assert_eq!(rows[0]["kind"], "scrollback");
    assert_eq!(rows[0]["frames"], 3);
    assert_eq!(rows[0]["hitches"], 1);
    assert_eq!(rows[0]["dropped"], 2);
    assert_eq!(rows[0]["max_ms"], 50.1);
    assert!(rows[0].get("app").is_none());
    // The load it ran under: 8340 bytes over 83.4 ms is 100 000 bytes/s.
    assert_eq!(rows[0]["rows"], 12000);
    assert_eq!(rows[0]["bytes_in"], 8340);
    assert_eq!(rows[0]["bytes_per_s"], 100_000);
    assert_eq!(rows[0]["rtt_ms"], 41);
    assert!(rows[0].get("path").is_none(), "off a dialed link no route is claimed");
    assert!(rows[0].get("output_to_paint_ms").is_none(), "no painted frames, no column");
}

#[test]
fn a_record_carries_the_route_hostd_read_not_one_the_phone_sent() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("phone-frames.jsonl");
    let pan = br#"{"kind":"tui","expected_ms":16.67,"intervals_ms":[16.6],"rtt_ms":3,"path":"relay"}"#;
    record_on(pan, "phone-1", &path, Some("direct-lan")).unwrap();
    let paint = br#"{"kind":"paint","samples":[],"clock":[],"path":"relay"}"#;
    record_paint(paint, "phone-1", &path, Some("direct-wan")).unwrap();
    let text = std::fs::read_to_string(&path).unwrap();
    let rows: Vec<serde_json::Value> = text.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    assert_eq!(rows[0]["path"], "direct-lan");
    assert_eq!(rows[0]["rtt_ms"], 3);
    assert_eq!(rows[1]["path"], "direct-wan");
}

#[test]
fn painted_frames_add_output_to_paint_and_its_link_free_column() {
    use base64::Engine as _;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("phone-frames.jsonl");
    let phone = "phone-frames-output-paint";
    let stamps = crate::output_paint::Tracker::start(phone);
    // Two output events of 100 bytes each, sent now.
    let data = base64::engine::general_purpose::STANDARD.encode([b'x'; 100]);
    let line = format!(r#"{{"event":"output","surface":1,"data":"{data}"}}"#);
    stamps.line(line.as_bytes());
    stamps.line(line.as_bytes());
    // Painted through 0, then 100, then 200 bytes, the last frame 0 ms before the report.
    let pan = br#"{"kind":"scrollback","expected_ms":16.67,"intervals_ms":[16.6,16.7,16.7,16.6],"rtt_ms":40,"painted":[[0,0],[100,0],[200,0]]}"#;
    let summary = record(pan, phone, &path).unwrap();
    let raw = summary.output_to_paint_ms.expect("timed");
    assert_eq!(raw.events, 2);
    assert!(raw.max_ms >= 0.0 && raw.max_ms < 5_000.0, "{raw:?}");
    let less = summary.output_to_paint_less_half_rtt_ms.expect("rtt known");
    assert!(less.max_ms <= raw.max_ms);
    let text = std::fs::read_to_string(&path).unwrap();
    let row: serde_json::Value = serde_json::from_str(text.lines().next().unwrap()).unwrap();
    assert_eq!(row["output_to_paint_ms"]["events"], 2);
    assert!(row["output_to_paint_less_half_rtt_ms"]["p95_ms"].is_number());
    let bad = br#"{"kind":"tui","expected_ms":8.33,"intervals_ms":[8.3],"painted":[[1,-1]]}"#;
    assert_eq!(record(bad, phone, &path), Err(Invalid::Intervals));
}

/// A `phone-frames` channel whose phone never reads: the Mac's sends fill the phone's event
/// queue, the carrier and the channel's own queue, then wait (a stalled link). Returns both
/// links (they stop when dropped), the phone's end and the Mac's halves.
async fn stalled_phone() -> (
    (cmux_mobile_link::Link, cmux_mobile_link::Link),
    cmux_mobile_link::Channel,
    ChannelSender,
    ChannelReceiver,
) {
    use cmux_mobile_link::{Link, LinkConfig, Role};
    let (a, b) = tokio::io::duplex(64 * 1024);
    let phone = Link::new(a, Role::Phone, LinkConfig::default(), None);
    let mac = Link::new(b, Role::Mac, LinkConfig::default(), None);
    let (opened, incoming) = tokio::join!(phone.open("phone-frames", serde_json::json!({})), mac.accept());
    let phone_end = opened.expect("opened");
    let (sender, receiver) = incoming.expect("incoming").channel.split();
    let chunk = bytes::Bytes::from(vec![b'x'; 16 * 1024]);
    let mut full = false;
    for _ in 0..8_192 {
        let wait = std::time::Duration::from_millis(50);
        if tokio::time::timeout(wait, sender.send(chunk.clone())).await.is_err() {
            full = true;
            break;
        }
    }
    assert!(full, "the phone's queue never filled");
    ((phone, mac), phone_end, sender, receiver)
}

#[tokio::test(start_paused = true)]
async fn an_answer_to_a_stalled_phone_is_dropped_after_its_wait() {
    let (_links, _phone, sender, _receiver) = stalled_phone().await;
    let started = tokio::time::Instant::now();
    let answered = answer_bounded(&sender, b"{\"kind\":\"clock\"}\n".to_vec()).await;
    assert_eq!(answered, Answered::Dropped);
    assert_eq!(started.elapsed(), PAINT_ANSWER_WAIT);
}

#[tokio::test(start_paused = true)]
async fn a_stalled_phone_does_not_stop_the_loop_reading_its_next_line() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("phone-frames.jsonl");
    let (_links, phone, sender, receiver) = stalled_phone().await;
    let served = {
        let path = path.clone();
        tokio::spawn(async move { serve("phone-frames-stalled", &path, &sender, receiver).await })
    };
    // A clock probe (its answer cannot go out), then a pan line. The phone stays open: a
    // close would end the blocked answer as `Closed`, not show the loop moving past it.
    let started = tokio::time::Instant::now();
    phone.send(br#"{"kind":"clock","t0":1000.0}"#.to_vec()).await.unwrap();
    let pan = br#"{"kind":"scrollback","expected_ms":16.67,"intervals_ms":[16.6,16.7,16.7,16.6]}"#;
    phone.send(pan.to_vec()).await.unwrap();
    while !path.exists() {
        assert!(started.elapsed() <= PAINT_ANSWER_WAIT * 2, "the pan after the probe was not recorded");
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
    // One dropped answer's wait, not a wait on the phone.
    assert!(started.elapsed() >= PAINT_ANSWER_WAIT, "{:?}", started.elapsed());
    let text = std::fs::read_to_string(&path).unwrap();
    assert_eq!(text.lines().count(), 1, "{text}");
    phone.close("done", "test").await;
    let served = tokio::time::timeout(PAINT_ANSWER_WAIT, served).await.expect("serve ends on close");
    assert!(served.unwrap().is_ok());
}
