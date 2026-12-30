//! Deterministic microbenchmark for `cmux-rd-core` hot data-plane paths:
//! packetization, frame reassembly, pacer queueing/repairs, congestion control, and loss tracking.

use std::hint::black_box;
use std::time::Instant;

use cmux_rd_core::cc::{CcConfig, CongestionController, PathKind};
use cmux_rd_core::loss::LossMeter;
use cmux_rd_core::pacer::{Pacer, StrictWireBudget};
use cmux_rd_core::packetize::Packetizer;
use cmux_rd_core::reassembly::Reassembler;
use cmux_rd_proto::{Arrival, DatagramHeader, FrameBody, MAX_DATAGRAM_DEFAULT, REF_NONE, flags};

const RUNS: usize = 7;

fn fnv1a_bytes(mut h: u64, bytes: &[u8]) -> u64 {
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

fn fnv1a_u64(h: u64, v: u64) -> u64 {
    fnv1a_bytes(h, &v.to_le_bytes())
}

fn synth_payload(len: usize, seed: u64) -> Vec<u8> {
    let mut x = seed ^ 0x9e37_79b9_7f4a_7c15;
    let mut out = vec![0u8; len];
    for chunk in out.chunks_mut(8) {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        let bytes = x.to_le_bytes();
        for (dst, &src) in chunk.iter_mut().zip(bytes.iter()) {
            *dst = src;
        }
    }
    out
}

fn run_bench(name: &str, mut f: impl FnMut() -> u64) {
    let expected = f();
    let mut times_us = Vec::with_capacity(RUNS);
    for _ in 0..RUNS {
        let t0 = Instant::now();
        let h = black_box(f());
        let dt = t0.elapsed().as_secs_f64() * 1e6;
        assert_eq!(h, expected, "checksum mismatch in {name}");
        times_us.push(dt);
    }
    times_us.sort_by(f64::total_cmp);
    let min = times_us.first().copied().unwrap_or(0.0);
    let median = times_us.get(RUNS / 2).copied().unwrap_or(0.0);
    let mean = times_us.iter().sum::<f64>() / RUNS as f64;
    let max = times_us.last().copied().unwrap_or(0.0);
    println!(
        "{name:<32} median={median:10.1} us  min={min:10.1} us  mean={mean:10.1} us  max={max:10.1} us  checksum={expected:016x}"
    );
}

fn main() {
    // 1. Packetize keyframes (no FEC, pure sharding/framing + with FEC)
    let kf_body = FrameBody {
        t_capture_us: 1_000_000,
        ref_frame: REF_NONE,
        ltr_token: Some(42),
        access_unit: synth_payload(220 * 1024, 1),
    };
    run_bench("packetize_keyframe_nofec", || {
        let mut pkt = Packetizer::new(0, MAX_DATAGRAM_DEFAULT);
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for frame in 1..=120u32 {
            let pf = pkt.packetize(frame, flags::KEYFRAME, black_box(&kf_body), 0).unwrap();
            h = fnv1a_u64(h, pf.datagrams.len() as u64);
            h = fnv1a_u64(h, u64::from(pf.first_transport_seq));
            if let Some(first) = pf.datagrams.first() {
                h = fnv1a_bytes(h, first);
            }
            if let Some(last) = pf.datagrams.last() {
                h = fnv1a_bytes(h, last);
            }
        }
        h
    });

    run_bench("packetize_keyframe_fec", || {
        let mut pkt = Packetizer::new(0, MAX_DATAGRAM_DEFAULT);
        pkt.set_fec_blocks(true);
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for frame in 1..=60u32 {
            let pf = pkt.packetize(frame, flags::KEYFRAME, black_box(&kf_body), 24).unwrap();
            h = fnv1a_u64(h, pf.datagrams.len() as u64);
            h = fnv1a_u64(h, u64::from(pf.first_transport_seq));
            if let Some(first) = pf.datagrams.first() {
                h = fnv1a_bytes(h, first);
            }
            if let Some(last) = pf.datagrams.last() {
                h = fnv1a_bytes(h, last);
            }
        }
        h
    });

    // 2. Packetize P-frames (small 1-shard & medium 11-shard)
    let small_body = FrameBody {
        t_capture_us: 2_000_000,
        ref_frame: 10,
        ltr_token: None,
        access_unit: synth_payload(700, 2),
    };
    let med_body = FrameBody {
        t_capture_us: 2_016_667,
        ref_frame: 11,
        ltr_token: None,
        access_unit: synth_payload(14_000, 3),
    };
    run_bench("packetize_pframe_mixed", || {
        let mut pkt = Packetizer::new(0, MAX_DATAGRAM_DEFAULT);
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for frame in 1..=3000u32 {
            let (body, parity) = if frame % 2 == 0 { (&small_body, 0) } else { (&med_body, 2) };
            let pf = pkt.packetize(frame, 0, black_box(body), parity).unwrap();
            h = fnv1a_u64(h, pf.datagrams.len() as u64);
            if let Some(first) = pf.datagrams.first() {
                h = fnv1a_bytes(h, first.get(..32).unwrap_or(first));
            }
            if let Some(last) = pf.datagrams.last() {
                h = fnv1a_bytes(h, last.get(..32).unwrap_or(last));
            }
        }
        h
    });

    // 3. Reassemble 240 KiB keyframes (pre-packetized)
    let encoded_keyframes: Vec<Vec<(DatagramHeader, Vec<u8>)>> = {
        let mut pkt = Packetizer::new(0, MAX_DATAGRAM_DEFAULT);
        pkt.set_fec_blocks(true);
        (1..=40u32)
            .map(|frame| {
                let body = FrameBody {
                    t_capture_us: u64::from(frame) * 16_667,
                    ref_frame: REF_NONE,
                    ltr_token: None,
                    access_unit: synth_payload(240 * 1024, u64::from(frame)),
                };
                let pf = pkt.packetize(frame, flags::KEYFRAME, &body, 20).unwrap();
                pf.datagrams
                    .iter()
                    .map(|d| {
                        let (hdr, pay) = DatagramHeader::decode(d).unwrap();
                        (hdr, pay.to_vec())
                    })
                    .collect()
            })
            .collect()
    };
    run_bench("reassemble_keyframes_clean", || {
        let mut r = Reassembler::new(200_000);
        r.set_path_rtt_us(Some(8_000));
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        let mut now = 10_000u64;
        for frame_dgs in &encoded_keyframes {
            for (hdr, pay) in frame_dgs {
                let ready = r.push(black_box(hdr), black_box(pay), now);
                now += 15;
                for cf in ready {
                    h = fnv1a_u64(h, u64::from(cf.frame));
                    h = fnv1a_u64(h, cf.body.t_capture_us);
                    h = fnv1a_u64(h, cf.body.access_unit.len() as u64);
                    h = fnv1a_bytes(h, cf.body.access_unit.get(..64).unwrap_or(&[]));
                    let tail_start = cf.body.access_unit.len().saturating_sub(64);
                    h = fnv1a_bytes(h, cf.body.access_unit.get(tail_start..).unwrap_or(&[]));
                }
            }
            now += 14_000;
        }
        h
    });

    // 4. Reassemble mixed stream (1-shard P-frames, 11-shard P-frames, 90-shard KFs, 20% FEC repair)
    let encoded_stream: Vec<Vec<(DatagramHeader, Vec<u8>)>> = {
        let mut pkt = Packetizer::new(0, MAX_DATAGRAM_DEFAULT);
        (1..=1500u32)
            .map(|frame| {
                let is_kf = frame == 1 || frame % 120 == 0;
                let len = if is_kf {
                    120 * 1024
                } else if frame % 2 == 0 {
                    700
                } else {
                    14_000
                };
                let parity = if is_kf {
                    12
                } else if len > 1000 {
                    2
                } else {
                    0
                };
                let body = FrameBody {
                    t_capture_us: u64::from(frame) * 16_667,
                    ref_frame: if is_kf { REF_NONE } else { frame - 1 },
                    ltr_token: None,
                    access_unit: synth_payload(len, u64::from(frame) * 7),
                };
                let f_flags = if is_kf { flags::KEYFRAME } else { 0 };
                let pf = pkt.packetize(frame, f_flags, &body, parity).unwrap();
                pf.datagrams
                    .iter()
                    .map(|d| {
                        let (hdr, pay) = DatagramHeader::decode(d).unwrap();
                        (hdr, pay.to_vec())
                    })
                    .collect()
            })
            .collect()
    };
    run_bench("reassemble_stream_mixed", || {
        let mut r = Reassembler::new(200_000);
        r.set_path_rtt_us(Some(12_000));
        r.set_gap_grace(true);
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        let mut now = 10_000u64;
        for (idx, frame_dgs) in encoded_stream.iter().enumerate() {
            let drop_idx = if idx % 5 == 2 && frame_dgs.len() > 4 { Some(1usize) } else { None };
            for (i, (hdr, pay)) in frame_dgs.iter().enumerate() {
                if drop_idx == Some(i) {
                    continue;
                }
                let ready = r.push(black_box(hdr), black_box(pay), now);
                now += 20;
                for cf in ready {
                    h = fnv1a_u64(h, u64::from(cf.frame));
                    h = fnv1a_u64(h, cf.body.access_unit.len() as u64);
                    h = fnv1a_bytes(
                        h,
                        cf.body.access_unit.get(..32.min(cf.body.access_unit.len())).unwrap_or(&[]),
                    );
                }
            }
            now += 16_000;
        }
        h
    });

    // 5. Pacer strict + repairs + make_room
    let pacer_template: Vec<Vec<u8>> = {
        let mut pkt = Packetizer::new(0, MAX_DATAGRAM_DEFAULT);
        let body = FrameBody {
            t_capture_us: 1_000_000,
            ref_frame: REF_NONE,
            ltr_token: None,
            access_unit: synth_payload(240 * 1024, 99),
        };
        pkt.packetize(1, flags::KEYFRAME, &body, 16).unwrap().datagrams
    };
    let repair_batches: Vec<Vec<Vec<u8>>> = (0..120u32)
        .flat_map(|round| {
            let tmpl = &pacer_template;
            (0..8usize).map(move |r_i| {
                (0..4usize)
                    .map(|k| {
                        let mut dg = tmpl[(r_i * 4 + k) % tmpl.len()].clone();
                        if k % 2 == 1 {
                            let fake_frame = round * 100 + (r_i as u32) * 10 + k as u32 + 5000;
                            if let Some(slot) = dg.get_mut(4..8) {
                                slot.copy_from_slice(&fake_frame.to_le_bytes());
                            }
                        }
                        dg
                    })
                    .collect()
            })
        })
        .collect();
    run_bench("pacer_repairs_and_strict", || {
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        let mut pacer = Pacer::strict(StrictWireBudget::with_limits(
            40_000_000,
            32 * 1024,
            350 * 1024,
            64 * 1024,
        ));
        let mut now = 1_000u64;
        for round in 0..120usize {
            pacer.push_frame(pacer_template.clone(), 40_000_000, 16_667, now);
            for r_i in 0..8usize {
                pacer.push_repair(repair_batches[round * 8 + r_i].clone(), 40_000_000, now);
            }
            now += 2_000;
            let sent = pacer.due(now);
            h = fnv1a_u64(h, sent.len() as u64);
            h = fnv1a_u64(h, pacer.repairs_already_queued());
            h = fnv1a_u64(h, pacer.frames_dropped());
            let dropped = pacer.take_dropped();
            h = fnv1a_u64(h, dropped.len() as u64);
            now += 15_000;
        }
        h
    });

    // 6. CongestionController + LossMeter pipeline (72,000 datagrams / 1,500 feedback cycles)
    run_bench("cc_and_loss_pipeline", || {
        let mut cc = CongestionController::new(CcConfig::default(), PathKind::DirectLan);
        let mut loss = LossMeter::default();
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        let mut seq = 0u16;
        let mut now = 10_000u64;
        let mut arrivals = Vec::with_capacity(48);

        for cycle in 0..1500u64 {
            arrivals.clear();
            for i in 0..48u64 {
                let send_t = now + i * 180;
                cc.on_sent_bytes(seq, send_t, 1280);
                cc.on_departed(seq, send_t + 30);
                loss.on_sent(seq);
                if (cycle * 48 + i) % 50 != 49 {
                    let arr_t = (send_t + 4_500 + (i % 5) * 40) as u32;
                    arrivals.push(Arrival { transport_seq: seq, arrival_us: arr_t });
                }
                seq = seq.wrapping_add(1);
            }
            now += 16_000;
            let path_loss = loss.on_arrivals(arrivals.iter().map(|a| a.transport_seq), now);
            let cong_loss = loss.take_congestion_loss(now).unwrap_or(0.0);
            cc.on_feedback(black_box(&arrivals), cong_loss, now);
            h = fnv1a_u64(h, cc.target_bps());
            h = fnv1a_u64(h, path_loss.map_or(0, f64::to_bits));
        }
        h
    });
}
