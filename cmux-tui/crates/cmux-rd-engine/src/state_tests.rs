use super::*;

#[test]
fn stream_map_preserves_sorted_order_and_updates_in_place() -> Result<(), String> {
    let mut map = StreamMap::default();
    map.insert(5, "five");
    map.insert(0, "zero");
    map.insert(3, "three");
    map.insert(3, "THREE");

    let keys: Vec<u16> = map.iter_mut().map(|(&k, _)| k).collect();
    if keys != vec![0, 3, 5] {
        return Err(format!("expected sorted keys [0, 3, 5], got {keys:?}"));
    }
    if map.get(&3) != Some(&"THREE") {
        return Err(format!("expected updated value at key 3, got {:?}", map.get(&3)));
    }
    if map.remove(&3) != Some("THREE") || map.contains_key(&3) {
        return Err("remove(&3) failed".to_owned());
    }
    Ok(())
}

#[test]
fn frame_history_recycles_buffers_and_bounds_oversized_keyframes() -> Result<(), String> {
    let mut hist = FrameHistory::default();
    let p_frame = vec![vec![0xaa_u8; 600], vec![0xbb_u8; 600]];

    // Fill to HISTORY_FRAMES with a huge keyframe at frame 1, then normal P-frames.
    let keyframe: Vec<Vec<u8>> = (0..100_u8).map(|i| vec![i; 1200]).collect();
    hist.push_frame(1, 10, &keyframe, 1_000);
    for f in 2..=(HISTORY_FRAMES as u32) {
        hist.push_frame(f, (f * 10) as u16, &p_frame, u64::from(f) * 1_000);
    }
    if hist.len() != HISTORY_FRAMES {
        return Err(format!("expected len {HISTORY_FRAMES}, got {}", hist.len()));
    }

    // Pushing frame HISTORY_FRAMES + 1 evicts frame 1 (the 100-shard keyframe), recycling &
    // shrinking the outer Vec capacity so keyframe slots are not retained forever.
    let next_f = HISTORY_FRAMES as u32 + 1;
    hist.push_frame(next_f, 900, &p_frame, 99_000);
    if hist.get(1).is_some() {
        return Err("frame 1 was not evicted".to_owned());
    }
    let rec = hist.get(next_f).ok_or_else(|| "missing newest frame".to_owned())?;
    if rec.datagrams != p_frame {
        return Err("recycled datagrams content mismatch".to_owned());
    }
    if rec.datagrams.capacity() > MAX_RECYCLED_FRAME_SLOTS {
        return Err(format!(
            "outer datagrams capacity {} exceeded shrink cap {MAX_RECYCLED_FRAME_SLOTS}",
            rec.datagrams.capacity()
        ));
    }
    Ok(())
}

#[test]
fn frame_history_cumulative_ack_consumes_once_and_keeps_datagrams() -> Result<(), String> {
    let mut hist = FrameHistory::default();
    let d = vec![vec![1_u8; 32]];
    for f in 1..=4_u32 {
        hist.push_frame(f, f as u16, &d, u64::from(f) * 1_000);
        hist.record_departed(f, u64::from(f) * 1_000 + 250);
    }
    // Probed frame clears departed_at_us while keeping sent_at_us.
    hist.clear_departed(3);
    if hist.take_ack_timing(3) != Some((3_000, None)) {
        return Err("expected (3000, None) on first cumulative ack of frame 3".to_owned());
    }
    // Duplicate ack of frame 3 or older frame 2 must not re-sample RTT.
    if hist.take_ack_timing(3).is_some() || hist.take_ack_timing(2).is_some() {
        return Err("duplicate or older cumulative ack returned a timing sample".to_owned());
    }
    // Datagrams for frames 1..=3 remain available for lagging NACKs until evicted.
    if hist.get(2).is_none() || hist.get(3).is_none() {
        return Err("cumulative ack unexpectedly removed NACK datagrams".to_owned());
    }
    // Frame 4 timing is still intact.
    if hist.take_ack_timing(4) != Some((4_000, Some(4_250))) {
        return Err("frame 4 timing corrupted by ack of frame 3".to_owned());
    }
    Ok(())
}

#[test]
fn ack_rtt_high_us_quickselect_matches_sorted_p90_without_indexing() -> Result<(), String> {
    let cfg = crate::EngineConfig { frames_in_flight: 8, ..crate::EngineConfig::default() };
    let mut engine = crate::MediaEngine::new(cfg, 0);
    // Feed 10 frames with varying RTTs and verify ack_rtt_high_us matches exact p90 nearest-rank.
    let mut rtts = Vec::new();
    for i in 1..=10_u64 {
        let t_send = i * 50_000;
        let req = engine
            .damage(0, Rect { x: 0, y: 0, width: 100, height: 100 }, t_send)
            .ok_or_else(|| format!("missing encode request at {i}"))?;
        let enc = crate::Encoded {
            access_unit: vec![0x11; 200],
            idr: i == 1,
            t_capture_us: t_send,
            ltr_token: None,
        };
        let _ = engine.encoded(&req, Some(enc), t_send).map_err(|e| format!("{e:?}"))?;
        let rtt = ((11 - i) * 3_000) + 1_000;
        rtts.push(rtt);
        let fb = Feedback {
            acked_frame: req.frame,
            decode_us: 0,
            need_recovery: false,
            acked_ltr_tokens: Vec::new(),
            arrivals: Vec::new(),
            nacks: Vec::new(),
        };
        let mut pkt = Vec::new();
        DatagramHeader {
            flags: 0,
            kind: DatagramKind::Feedback,
            stream: 0,
            frame: 0,
            index: 0,
            count: 0,
            fec_count: 0,
            transport_seq: 0,
        }
        .encode_into(&mut pkt);
        pkt.extend_from_slice(&fb.encode());
        let _ = engine.on_datagram(&pkt, false, t_send + rtt);
    }
    rtts.sort_unstable();
    let expected = rtts.get(8).copied(); // 90% of 10 = rank 9 -> index 8
    let got = engine.ack_rtt_high_us();
    if got != expected {
        return Err(format!("expected p90 {expected:?}, got {got:?}"));
    }
    Ok(())
}
