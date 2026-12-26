use super::*;

fn pump(
    from: &mut HopLeg,
    to: &mut HopLeg,
    now: Instant,
    drop: &mut dyn FnMut(usize) -> bool,
) -> Vec<Record> {
    let mut out = Vec::new();
    let mut i = 0;
    while let Some(d) = from.poll_transmit(now) {
        if !drop(i) {
            out.extend(to.handle(&d, now));
        }
        i += 1;
    }
    out
}

#[test]
fn records_round_trip_and_coalesce() {
    let now = Instant::now();
    let (mut a, mut b) = (HopLeg::new(now), HopLeg::new(now));
    a.push(3, None, &[1; 100], now);
    a.push(1, Some((9, 1)), &[2; 50], now);
    a.push(2, None, &[3; 10], now);
    let got = pump(&mut a, &mut b, now, &mut |_| false);
    // Input first, then state, then bulk; one DATA (plus the first PING? none yet: no timeout ran).
    assert_eq!(got.iter().map(|r| r.class).collect::<Vec<_>>(), vec![2, 1, 3]);
    assert_eq!(a.stats().sent, 1);
    assert_eq!(a.stats().coalesced, 2);
}

#[test]
fn latest_wins_replaces_queued_state() {
    let now = Instant::now();
    let (mut a, mut b) = (HopLeg::new(now), HopLeg::new(now));
    for seq in 1..=5 {
        a.push(1, Some((7, seq)), &[seq as u8; 600], now);
    }
    a.push(1, Some((7, 2)), &[0; 600], now); // older than the newest: dropped
    let got = pump(&mut a, &mut b, now, &mut |_| false);
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].tag, Some((7, 5)));
    assert_eq!(a.stats().superseded, 5);
}

#[test]
fn a_lost_datagram_is_nacked_and_repaired() {
    let t0 = Instant::now();
    let (mut a, mut b) = (HopLeg::new(t0), HopLeg::new(t0));
    for i in 0..3_u8 {
        a.push(2, None, &[i; 10], t0);
        let d = a.poll_transmit(t0).unwrap();
        if i != 1 {
            b.handle(&d, t0);
        }
    }
    let t1 = t0 + Duration::from_millis(50);
    b.on_timeout(t1);
    // b's PING, then its NACK.
    let mut got = Vec::new();
    while let Some(d) = b.poll_transmit(t1) {
        a.handle(&d, t1);
    }
    while let Some(d) = a.poll_transmit(t1) {
        got.extend(b.handle(&d, t1));
    }
    assert!(got.iter().any(|r| r.bytes == vec![1; 10]), "{got:?}");
    assert_eq!(b.stats().repaired, 1);
    assert_eq!(a.stats().resent, 1);
    assert_eq!(b.stats().nacks_sent, 1);
}

#[test]
fn duplicates_are_dropped() {
    let now = Instant::now();
    let (mut a, mut b) = (HopLeg::new(now), HopLeg::new(now));
    a.push(2, None, &[1; 10], now);
    let d = a.poll_transmit(now).unwrap();
    assert_eq!(b.handle(&d, now).len(), 1);
    assert_eq!(b.handle(&d, now).len(), 0);
}

#[test]
fn bulk_is_bounded_by_bytes() {
    let now = Instant::now();
    let mut a = HopLeg::new(now);
    for _ in 0..400 {
        a.push(3, None, &[0; 1200], now);
    }
    assert!(a.stats().queued_bytes <= 256 * 1024);
    assert!(a.stats().dropped > 0);
}

#[test]
fn seen_window_handles_u32_wraparound_and_exact_dedup_boundary() -> Result<(), String> {
    let now = Instant::now();
    let start_seq = u32::MAX.wrapping_sub(3);
    let mut a = HopLeg::resumed(now, LegResume { next_seq: start_seq, ..LegResume::default() });
    let mut b = HopLeg::new(now);

    let mut sent = Vec::new();
    for i in 0..8_u8 {
        a.push(2, None, &[i; 12], now);
        let d = a.poll_transmit(now).ok_or_else(|| "expected DATA datagram".to_owned())?;
        sent.push(d);
    }

    // Deliver across u32::MAX -> 0 wraparound, verifying every packet once and rejecting dupes.
    for (idx, d) in sent.iter().enumerate() {
        let got = b.handle(d, now);
        if got.len() != 1 {
            return Err(format!("expected 1 record at idx {idx}, got {}", got.len()));
        }
        let dup = b.handle(d, now);
        if !dup.is_empty() {
            return Err(format!("expected duplicate drop at idx {idx}"));
        }
    }

    // Advance highest by exactly DEDUP_WINDOW + 1 past seq 0: seq 0 must now be outside window,
    // while seq 1 (at distance == DEDUP_WINDOW) is still inside window (and already seen).
    let mut probe_a = HopLeg::resumed(now, LegResume { next_seq: 100, ..LegResume::default() });
    let mut probe_b = HopLeg::new(now);
    probe_a.push(2, None, b"first", now);
    let d100 = probe_a.poll_transmit(now).ok_or_else(|| "missing d100".to_owned())?;
    let mut jump_a =
        HopLeg::resumed(now, LegResume { next_seq: 100 + DEDUP_WINDOW, ..LegResume::default() });
    jump_a.push(2, None, b"edge", now);
    let d_edge = jump_a.poll_transmit(now).ok_or_else(|| "missing d_edge".to_owned())?;
    // Deliver d_edge first, then d100 (exact distance DEDUP_WINDOW, never seen -> must deliver).
    if probe_b.handle(&d_edge, now).len() != 1 {
        return Err("expected d_edge to deliver".to_owned());
    }
    if probe_b.handle(&d100, now).len() != 1 {
        return Err("expected d100 at exact DEDUP_WINDOW boundary to deliver".to_owned());
    }
    if !probe_b.handle(&d100, now).is_empty() {
        return Err("expected second d100 at boundary to be rejected as duplicate".to_owned());
    }

    // One step further: distance == DEDUP_WINDOW + 1 must be rejected even if unseen.
    let mut far_a = HopLeg::resumed(
        now,
        LegResume { next_seq: 100 + DEDUP_WINDOW + 1, ..LegResume::default() },
    );
    far_a.push(2, None, b"far", now);
    let d_far = far_a.poll_transmit(now).ok_or_else(|| "missing d_far".to_owned())?;
    if probe_b.handle(&d_far, now).len() != 1 {
        return Err("expected d_far to deliver".to_owned());
    }
    let mut stale_a = HopLeg::resumed(now, LegResume { next_seq: 100, ..LegResume::default() });
    stale_a.push(2, None, b"stale", now);
    let d_stale = stale_a.poll_transmit(now).ok_or_else(|| "missing d_stale".to_owned())?;
    if !probe_b.handle(&d_stale, now).is_empty() {
        return Err("expected stale packet beyond DEDUP_WINDOW to be dropped".to_owned());
    }
    Ok(())
}

#[test]
fn sent_ring_repairs_nack_across_u32_wraparound() -> Result<(), String> {
    let t0 = Instant::now();
    let start_seq = u32::MAX.wrapping_sub(1);
    let mut a = HopLeg::resumed(t0, LegResume { next_seq: start_seq, ..LegResume::default() });
    let mut b = HopLeg::new(t0);

    for i in 0..4_u8 {
        a.push(2, None, &[i; 16], t0);
        let d = a.poll_transmit(t0).ok_or_else(|| "expected DATA".to_owned())?;
        // Drop seq u32::MAX (i=1) and seq 0 (i=2).
        if i != 1 && i != 2 {
            b.handle(&d, t0);
        }
    }

    let t1 = t0 + Duration::from_millis(50);
    b.on_timeout(t1);
    while let Some(d) = b.poll_transmit(t1) {
        a.handle(&d, t1);
    }
    let mut recovered = Vec::new();
    while let Some(d) = a.poll_transmit(t1) {
        recovered.extend(b.handle(&d, t1));
    }
    if recovered.len() != 2 {
        return Err(format!(
            "expected 2 repaired records across wraparound, got {}",
            recovered.len()
        ));
    }
    if a.stats().resent != 2 || b.stats().repaired != 2 {
        return Err(format!("unexpected stats: a={:?} b={:?}", a.stats(), b.stats()));
    }
    Ok(())
}

#[test]
fn parity_incremental_recovers_single_loss_with_varying_lengths() -> Result<(), String> {
    let t0 = Instant::now();
    let mut a = HopLeg::new(t0);
    let mut b = HopLeg::new(t0);

    // Report 5% loss (50 permille -> parity_k == 4) to `a` via PONG.
    let mut pong = vec![MAGIC, T_PONG];
    pong.extend_from_slice(&1_u32.to_be_bytes());
    pong.extend_from_slice(&0_u32.to_be_bytes());
    pong.extend_from_slice(&50_u16.to_be_bytes());
    a.handle(&pong, t0);

    let lengths = [17_usize, 133, 519, 1101];
    let mut wire = Vec::new();
    for (idx, &len) in lengths.iter().enumerate() {
        let payload = vec![(idx as u8).wrapping_mul(37).wrapping_add(11); len];
        a.push(2, None, &payload, t0);
        while let Some(d) = a.poll_transmit(t0) {
            wire.push(d);
        }
    }
    if a.stats().parity_sent != 1 {
        return Err(format!("expected 1 PARITY datagram, got {}", a.stats().parity_sent));
    }

    // Drop the 3rd DATA packet (len=519), feed the other 3 DATA packets + PARITY.
    let mut got = Vec::new();
    let mut data_seen = 0_usize;
    for d in &wire {
        if d.get(1) == Some(&T_DATA) {
            let cur = data_seen;
            data_seen += 1;
            if cur == 2 {
                continue;
            }
        }
        got.extend(b.handle(d, t0));
    }
    if b.stats().fec_recovered != 1 {
        return Err(format!("expected 1 FEC recovery, got {:?}", b.stats()));
    }
    let expected = vec![2_u8.wrapping_mul(37).wrapping_add(11); 519];
    if !got.iter().any(|r| r.bytes == expected) {
        return Err("FEC recovery did not reconstruct dropped 519-byte payload".to_owned());
    }
    Ok(())
}

#[test]
fn latest_map_stays_bounded_under_ephemeral_class1_keys() -> Result<(), String> {
    let now = Instant::now();
    let mut a = HopLeg::new(now);
    for key in 0..25_000_u32 {
        a.push(1, Some((key, 10)), b"state", now);
    }
    let max_entries = crate::leg_ring::LATEST_GEN_CAP * 2;
    if a.latest_len() > max_entries {
        return Err(format!("latest_len {} exceeded cap {max_entries}", a.latest_len()));
    }
    // Recent key must still enforce R5 superseding.
    let before_sup = a.stats().superseded;
    a.push(1, Some((24_999, 5)), b"older", now);
    if a.stats().superseded != before_sup + 1 {
        return Err("recent class-1 key failed to supersede older key_seq".to_owned());
    }
    Ok(())
}

#[test]
fn poll_transmit_into_reuses_buffer_and_delivers_identically() -> Result<(), String> {
    let now = Instant::now();
    let mut a = HopLeg::new(now);
    let mut b = HopLeg::new(now);
    let mut tx_buf = Vec::with_capacity(MTU + 16);
    let initial_cap = tx_buf.capacity();

    for i in 0..20_u8 {
        a.push_record(Record { class: 2, tag: None, bytes: vec![i; 64] }, now);
        while a.poll_transmit_into(now, &mut tx_buf) {
            let got = b.handle(&tx_buf, now);
            if got.len() != 1 {
                return Err(format!("expected 1 delivered record at {i}, got {}", got.len()));
            }
        }
    }
    if tx_buf.capacity() != initial_cap {
        return Err(format!("tx_buf grew from {initial_cap} to {}", tx_buf.capacity()));
    }
    if b.stats().received != 20 {
        return Err(format!("expected 20 received, got {}", b.stats().received));
    }
    Ok(())
}
