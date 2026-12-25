//! Bit-exact oracle and edge-case tests for the optimized `cmux-rd-core` data plane:
//! packetizer, FEC direct encoding, reassembler in-order/sparse/single-shard paths,
//! pacer repair dedup/make_room/take_where, and congestion/loss sequence maps.

use cmux_rd_core::cc::{CcConfig, CongestionController, PathKind};
use cmux_rd_core::fec;
use cmux_rd_core::loss::LossMeter;
use cmux_rd_core::pacer::{DatagramClass, Pacer, StrictWireBudget};
use cmux_rd_core::packetize::Packetizer;
use cmux_rd_core::reassembly::{FrameLoss, Reassembler};
use cmux_rd_proto::{
    Arrival, DatagramHeader, DatagramKind, FrameBody, HEADER_LEN, MAX_DATAGRAM_DEFAULT, REF_NONE,
    fec_blocks, flags,
};

fn synth(len: usize, seed: u64) -> Vec<u8> {
    let mut x = seed ^ 0x517c_c1b7_2722_0a95;
    (0..len)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x as u8
        })
        .collect()
}

/// Reference packetizer using `FrameBody::encode` and `fec::encode_blocks` directly.
#[allow(clippy::too_many_arguments)]
fn reference_packetize(
    stream: u16,
    max_datagram: usize,
    upstream: bool,
    use_fec_blocks: bool,
    first_seq: u16,
    frame: u32,
    f_flags: u8,
    body: &FrameBody,
    parity: usize,
) -> Vec<Vec<u8>> {
    let max_datagram = max_datagram.max(64);
    let shard_len = max_datagram - HEADER_LEN;
    let bytes = body.encode();
    let data_shards = bytes.len().div_ceil(shard_len).max(1);
    let parity = if data_shards + parity <= fec::MAX_SHARDS || parity == 0 {
        parity
    } else if use_fec_blocks {
        let p = parity.min(data_shards).min(cmux_rd_proto::MAX_FRAME_SHARDS as usize);
        let b = fec_blocks(data_shards as u16, p as u16);
        p.max(b).min(data_shards)
    } else {
        fec::MAX_SHARDS.saturating_sub(data_shards)
    };
    let blocks = if parity == 0 { 1 } else { fec_blocks(data_shards as u16, parity as u16) };
    let mut shards: Vec<Vec<u8>> = bytes.chunks(shard_len).map(<[u8]>::to_vec).collect();
    if shards.is_empty() {
        shards.push(Vec::new());
    }
    if (shards.len() > 1 || parity > 0)
        && let Some(last) = shards.last_mut()
    {
        last.resize(shard_len, 0);
    }
    let parity_shards = if parity == 0 {
        Vec::new()
    } else {
        let refs: Vec<&[u8]> = shards.iter().map(Vec::as_slice).collect();
        fec::encode_blocks(&refs, parity, blocks).unwrap()
    };
    shards
        .iter()
        .chain(parity_shards.iter())
        .enumerate()
        .map(|(index, payload)| {
            let header = DatagramHeader {
                flags: f_flags,
                kind: if upstream {
                    DatagramKind::UpMedia
                } else if index < data_shards {
                    DatagramKind::Video
                } else {
                    DatagramKind::Fec
                },
                stream,
                frame,
                index: index as u16,
                count: data_shards as u16,
                fec_count: parity as u16,
                transport_seq: first_seq.wrapping_add(index as u16),
            };
            let mut out = Vec::with_capacity(HEADER_LEN + payload.len());
            header.encode_into(&mut out);
            out.extend_from_slice(payload);
            out
        })
        .collect()
}

#[test]
fn packetizer_matches_reference_byte_for_byte() {
    let mtus = [64usize, 128, 1152, MAX_DATAGRAM_DEFAULT];
    let lengths = [0usize, 1, 23, 24, 25, 32, 48, 49, 100, 1300, 1316, 1317, 15_000, 340_000];
    let parities = [0usize, 1, 4, 20, 40];
    for &mtu in &mtus {
        for &len in &lengths {
            if len > 20_000 && mtu < 1152 {
                continue;
            }
            for &ltr in &[None, Some(0xdead_beef_cafe_1234)] {
                for &parity in &parities {
                    for &upstream in &[false, true] {
                        let body = FrameBody {
                            t_capture_us: 987_654_321,
                            ref_frame: REF_NONE,
                            ltr_token: ltr,
                            access_unit: synth(len, (mtu as u64) ^ (len as u64) ^ (parity as u64)),
                        };
                        let mut pkt = Packetizer::new(3, mtu);
                        pkt.set_upstream(upstream);
                        pkt.set_fec_blocks(true);
                        let got = pkt.packetize(7, flags::KEYFRAME, &body, parity).unwrap();
                        let want = reference_packetize(
                            3,
                            mtu,
                            upstream,
                            true,
                            got.first_transport_seq,
                            7,
                            flags::KEYFRAME,
                            &body,
                            parity,
                        );
                        assert_eq!(
                            got.datagrams, want,
                            "mismatch for mtu={mtu} len={len} ltr={ltr:?} parity={parity} upstream={upstream}"
                        );
                    }
                }
            }
        }
    }
}

#[test]
fn reassembler_in_order_sparse_promotion_and_single_shard_edges() {
    let mut pkt = Packetizer::new(0, MAX_DATAGRAM_DEFAULT);
    pkt.set_fec_blocks(true);
    let mut r = Reassembler::new(200_000);
    r.set_gap_grace(true);
    r.set_path_rtt_us(Some(10_000));

    // 1. Single-shard keyframe (fast path)
    let f1 = FrameBody {
        t_capture_us: 1000,
        ref_frame: REF_NONE,
        ltr_token: Some(11),
        access_unit: synth(300, 1),
    };
    let pf1 = pkt.packetize(1, flags::KEYFRAME, &f1, 0).unwrap();
    let (h1, p1) = DatagramHeader::decode(&pf1.datagrams[0]).unwrap();
    let out1 = r.push(&h1, p1, 10_000);
    assert_eq!(out1.len(), 1);
    assert_eq!(out1[0].body, f1);

    // 2. Single-shard P-frame referencing frame 1 (fast path)
    let f2 =
        FrameBody { t_capture_us: 2000, ref_frame: 1, ltr_token: None, access_unit: synth(400, 2) };
    let pf2 = pkt.packetize(2, 0, &f2, 0).unwrap();
    let (h2, p2) = DatagramHeader::decode(&pf2.datagrams[0]).unwrap();
    let out2 = r.push(&h2, p2, 26_667);
    assert_eq!(out2.len(), 1);
    assert_eq!(out2[0].body, f2);

    // 3. Single-shard corrupt body (fast path error handling)
    let bad_hdr = DatagramHeader {
        flags: flags::KEYFRAME,
        kind: DatagramKind::Video,
        stream: 0,
        frame: 3,
        index: 0,
        count: 1,
        fec_count: 0,
        transport_seq: 99,
    };
    assert!(r.push(&bad_hdr, &[1, 2, 3], 40_000).is_empty());
    assert_eq!(r.take_losses(), vec![FrameLoss::Incomplete { frame: 3 }]);

    // 4. Multi-shard in-order keyframe (ShardStore::InOrder zero-copy path)
    let f4 = FrameBody {
        t_capture_us: 4000,
        ref_frame: REF_NONE,
        ltr_token: Some(44),
        access_unit: synth(50_000, 4),
    };
    let pf4 = pkt.packetize(4, flags::KEYFRAME, &f4, 6).unwrap();
    let mut got4 = Vec::new();
    for (i, d) in pf4.datagrams.iter().enumerate() {
        let (h, p) = DatagramHeader::decode(d).unwrap();
        got4.extend(r.push(&h, p, 56_000 + i as u64 * 10));
    }
    assert_eq!(got4.len(), 1);
    assert_eq!(got4[0].body, f4);

    // 5. Multi-block keyframe (>255 shards) starting in-order then promoting to Sparse on loss
    let f5 = FrameBody {
        t_capture_us: 5000,
        ref_frame: REF_NONE,
        ltr_token: None,
        access_unit: synth(360_000, 5),
    };
    let pf5 = pkt.packetize(5, flags::KEYFRAME, &f5, 24).unwrap();
    assert!(pf5.data_shards > 255);
    let mut got5 = Vec::new();
    for (i, d) in pf5.datagrams.iter().enumerate() {
        // Drop two data shards in different interleaved blocks after an initial in-order prefix.
        if i == 10 || i == 11 {
            continue;
        }
        let (h, p) = DatagramHeader::decode(d).unwrap();
        got5.extend(r.push(&h, p, 72_000 + i as u64 * 10));
    }
    assert_eq!(got5.len(), 1);
    assert_eq!(got5[0].body, f5);
}

#[test]
fn pacer_repair_dedup_large_and_multi_frame_make_room() {
    let mut pkt = Packetizer::new(0, 200);
    let make_frame = |pkt: &mut Packetizer, frame: u32| {
        let body = FrameBody {
            t_capture_us: u64::from(frame) * 1000,
            ref_frame: REF_NONE,
            ltr_token: None,
            access_unit: synth(1000, u64::from(frame)),
        };
        pkt.packetize(frame, flags::KEYFRAME, &body, 0).unwrap().datagrams
    };
    let d1 = make_frame(&mut pkt, 1);
    let d2 = make_frame(&mut pkt, 2);
    let d3 = make_frame(&mut pkt, 3);
    let d4 = make_frame(&mut pkt, 4);

    let frame_bytes: usize = d1.iter().map(Vec::len).sum();
    let mut pacer =
        Pacer::strict(StrictWireBudget::with_limits(10_000_000, 200, frame_bytes * 2 + 200, 4096));

    pacer.push_frame(d1.clone(), 10_000_000, 16_667, 1_000);
    // Start frame 1 (1 datagram leaves)
    let first = pacer.due(2_000);
    assert!(!first.is_empty());
    // Queue unstarted frame 2, then a probe, then unstarted frame 3 (pushes frame 2 out),
    // then frame 4 (pushes frame 3 out).
    pacer.push_frame(d2, 10_000_000, 16_667, 2_000);
    assert!(pacer.enqueue_datagram(vec![0u8; 64], 500, DatagramClass::Probe, 2_000));
    pacer.push_frame(d3, 10_000_000, 16_667, 2_000);
    pacer.push_frame(d4.clone(), 10_000_000, 16_667, 2_000);
    assert!(pacer.frames_dropped() >= 2);

    // Repair dedup: mix intra-batch duplicates, already-queued shards from d4, and >16 batch
    let mut big_batch = Vec::new();
    for _ in 0..3 {
        big_batch.extend(d4.iter().cloned());
    }
    big_batch.extend(d1.iter().cloned());
    pacer.push_repair(big_batch, 10_000_000, 2_000);
    assert!(pacer.repairs_already_queued() >= d4.len() as u64 * 3);

    // take_where must leave repairs untouched while removing matching frame datagrams
    let taken = pacer.take_where(|dg| DatagramHeader::decode(dg).is_ok_and(|(h, _)| h.frame == 4));
    assert_eq!(taken.len(), d4.len());
}

#[test]
fn cc_and_loss_seq_wrap_and_duplicate_arrivals() {
    let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectWan);
    let mut loss = LossMeter::default();
    let mut now = 1_000u64;
    // Drive through full u16 wraparound (0..70_000) with colliding seq spacing & duplicate receipts.
    for step in 0..70_000u32 {
        let seq = (step & 0xffff) as u16;
        cc.on_sent_bytes(seq, now, 1200);
        cc.on_departed(seq, now + 10);
        loss.on_sent(seq);
        if step % 64 == 63 {
            let mut arr = Vec::with_capacity(65);
            for back in (0..64u32).rev() {
                let s = ((step - back) & 0xffff) as u16;
                arr.push(Arrival {
                    transport_seq: s,
                    arrival_us: (now + 5_000 - u64::from(back as u16)) as u32,
                });
            }
            // Add an intentional duplicate receipt of the first element.
            if let Some(&first) = arr.first() {
                arr.push(first);
            }
            let _ = loss.on_arrivals(arr.iter().map(|a| a.transport_seq), now + 6_000);
            cc.on_feedback(&arr, 0.0, now + 6_000);
        }
        now += 100;
    }
    assert!(cc.target_bps() >= CcConfig::default().min_bps);
}
