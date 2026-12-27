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
fn latest_map_preserves_delayed_keys_within_ttl_and_prunes_expired_keys() -> Result<(), String> {
    let t0 = Instant::now();
    let mut a = HopLeg::new(t0);
    // Push key 0 at key_seq 10, then 1..=9000 unrelated keys within TTL.
    a.push(1, Some((0, 10)), b"state", t0);
    for key in 1..=9_000_u32 {
        a.push(1, Some((key, 10)), b"state", t0);
    }
    // Within LATEST_TTL, delayed key 0 at key_seq 9 must still be rejected (R5 preserved).
    let before_sup = a.stats().superseded;
    a.push(1, Some((0, 9)), b"stale", t0 + Duration::from_secs(5));
    if a.stats().superseded != before_sup + 1 {
        return Err("delayed class-1 key within TTL was not superseded".to_owned());
    }
    // Drain queue so old keys are no longer live, then advance past LATEST_TTL + sent retention.
    while a.poll_transmit(t0).is_some() {}
    let t_later = t0 + crate::leg_ring::LATEST_TTL + Duration::from_secs(5);
    a.poll_transmit(t_later);
    a.push(1, Some((99_999, 1)), b"fresh", t_later);
    if a.latest_len() > crate::leg_ring::LATEST_SOFT_CAP {
        return Err(format!(
            "expired keys were not pruned: latest_len={} > {}",
            a.latest_len(),
            crate::leg_ring::LATEST_SOFT_CAP
        ));
    }
    Ok(())
}

#[test]
fn late_out_of_window_repair_does_not_alias_unseen_in_window_packet() -> Result<(), String> {
    let now = Instant::now();
    let mut rx = HopLeg::new(now);

    let make_data = |seq: u32, payload: &[u8]| -> Result<Vec<u8>, String> {
        let mut tx = HopLeg::resumed(now, LegResume { next_seq: seq, ..LegResume::default() });
        tx.push(2, None, payload, now);
        tx.poll_transmit(now).ok_or_else(|| format!("missing DATA for seq {seq}"))
    };

    // Receive seq 0, jump to 2050 (marking 1..=1024 as missing), then late repair seq 1.
    // 1 and 2049 share the same mod-2048 bit; seq 1 must not poison unseen in-window seq 2049.
    let d0 = make_data(0, b"pkt-0")?;
    let d2050 = make_data(2050, b"pkt-2050")?;
    let d1 = make_data(1, b"pkt-1")?;
    let d2049 = make_data(2049, b"pkt-2049")?;

    if rx.handle(&d0, now).len() != 1 {
        return Err("expected seq 0 delivery".to_owned());
    }
    if rx.handle(&d2050, now).len() != 1 {
        return Err("expected seq 2050 delivery".to_owned());
    }
    if rx.handle(&d1, now).len() != 1 {
        return Err("expected late repair seq 1 delivery".to_owned());
    }
    let got2049 = rx.handle(&d2049, now);
    if got2049.len() != 1
        || got2049.first().map(|r| r.bytes.as_slice()) != Some(b"pkt-2049".as_slice())
    {
        return Err(format!("seq 2049 was dropped or corrupted by seq 1 alias: {got2049:?}"));
    }
    // Duplicate of seq 1 after missing removal is still dropped by age window.
    if !rx.handle(&d1, now).is_empty() {
        return Err("duplicate of out-of-window seq 1 was not rejected".to_owned());
    }
    Ok(())
}

#[test]
fn reordered_older_arrival_does_not_overwrite_newer_recent_slot_for_fec() -> Result<(), String> {
    let t0 = Instant::now();
    let mut tx = HopLeg::resumed(t0, LegResume { next_seq: 356, ..LegResume::default() });
    let mut rx = HopLeg::new(t0);

    // Report >10% loss (150 permille -> parity_k == 2) to `tx` via PONG.
    let mut pong = vec![MAGIC, T_PONG];
    pong.extend_from_slice(&1_u32.to_be_bytes());
    pong.extend_from_slice(&0_u32.to_be_bytes());
    pong.extend_from_slice(&150_u16.to_be_bytes());
    tx.handle(&pong, t0);

    let mut wire = Vec::new();
    for payload in [b"pkt-356".as_slice(), b"pkt-357".as_slice()] {
        tx.push(2, None, payload, t0);
        while let Some(d) = tx.poll_transmit(t0) {
            wire.push(d);
        }
    }
    let mut old_tx = HopLeg::resumed(t0, LegResume { next_seq: 100, ..LegResume::default() });
    old_tx.push(2, None, b"pkt-100", t0);
    let d100 = old_tx.poll_transmit(t0).ok_or_else(|| "missing d100".to_owned())?;

    let d356 = wire.first().ok_or_else(|| "missing d356".to_owned())?;
    let parity = wire.get(2).ok_or_else(|| "missing parity".to_owned())?;
    if parity.get(1) != Some(&T_PARITY) {
        return Err("expected 3rd packet to be PARITY".to_owned());
    }

    // Deliver 356, then delayed 100 (same slot 100 == 356 & 255), while 357 is lost.
    if rx.handle(d356, t0).len() != 1 {
        return Err("expected d356 delivery".to_owned());
    }
    if rx.handle(&d100, t0).len() != 1 {
        return Err("expected delayed d100 delivery".to_owned());
    }
    let recovered = rx.handle(parity, t0);
    if recovered.len() != 1
        || recovered.first().map(|r| r.bytes.as_slice()) != Some(b"pkt-357".as_slice())
    {
        return Err(format!("PARITY failed to recover 357 after delayed 100: {recovered:?}"));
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

#[test]
fn hard_cap_batch_eviction_protects_current_key_with_equal_timestamps() -> Result<(), String> {
    let now = Instant::now();
    let mut a = HopLeg::new(now);
    let hard_cap = crate::leg_ring::LATEST_HARD_CAP as u32;
    let trigger_key = hard_cap;

    // Fill past LATEST_HARD_CAP with equal timestamps (single receive batch).
    for key in 0..=trigger_key {
        a.push(1, Some((key, 10)), b"s", now);
    }

    // Batch eviction must drop below LATEST_HARD_CAP (to LATEST_HARD_TARGET), avoiding per-insert scans.
    if a.latest_len() > crate::leg_ring::LATEST_HARD_TARGET {
        return Err(format!(
            "expected batch eviction to <= {}, got {}",
            crate::leg_ring::LATEST_HARD_TARGET,
            a.latest_len()
        ));
    }

    // The key inserted right at the hard cap must still be protected and reject an older key_seq.
    let before_sup = a.stats().superseded;
    a.push(1, Some((trigger_key, 9)), b"older", now);
    if a.stats().superseded != before_sup + 1 {
        return Err(
            "trigger key inserted at hard cap was evicted and admitted older key_seq".to_owned()
        );
    }
    Ok(())
}
