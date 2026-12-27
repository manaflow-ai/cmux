//! Paired interleaved BEFORE vs AFTER `--release` benchmarks for `cmux-transport`.

use std::hint::black_box;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::time::{Duration, Instant};

use crate::hop::{HopMsg, Leg, LegConfig, Record, xor_into};
use crate::medium::{LocalNetwork, Medium, medium_of};
use crate::path::{PathId, PathKind};
use crate::perf_ref_tests::{
    RefInteractiveQueue, RefRx, Rng, ref_medium_of, ref_relay_datagrams, ref_relay_decode,
    ref_relay_encode, ref_split_tagged, ref_stun_binding_success, ref_xor_into,
};
#[cfg(feature = "hub-seal")]
use crate::perf_ref_tests::{ref_hub_open, ref_hub_seal};
use crate::perf_selector_ref_tests::RefSelector;
use crate::relay_frame::{PeerId, RelayFrame, TaggedRecord};
use crate::selector::{ProbeOutcome, Selector, SelectorConfig};
use crate::stun::binding_success;

#[cfg(feature = "hub-seal")]
use crate::hub::{HubHeader, HubKey, HubPos, HubRole, HubTo, open, seal};

// ---------------------------------------------------------------------------
// Paired interleaved BEFORE -> AFTER release benchmarks
// Run on CI runner with:
//   cargo test --release -p cmux-transport --lib bench_before_vs_after -- --ignored --nocapture
// ---------------------------------------------------------------------------

fn median_ns(mut samples: Vec<u128>) -> f64 {
    samples.sort_unstable();
    let mid = samples.len() / 2;
    samples[mid] as f64
}

fn run_paired<FB, FA>(name: &str, rounds: usize, iters: usize, mut before: FB, mut after: FA)
where
    FB: FnMut() -> u64,
    FA: FnMut() -> u64,
{
    // Warmup both
    let mut sink = 0u64;
    for _ in 0..2 {
        sink ^= black_box(before());
        sink ^= black_box(after());
    }
    let mut b_times = Vec::with_capacity(rounds);
    let mut a_times = Vec::with_capacity(rounds);
    for round in 0..rounds {
        if round.is_multiple_of(2) {
            let t = Instant::now();
            for _ in 0..iters {
                sink ^= black_box(before());
            }
            b_times.push(t.elapsed().as_nanos());
            let t = Instant::now();
            for _ in 0..iters {
                sink ^= black_box(after());
            }
            a_times.push(t.elapsed().as_nanos());
        } else {
            let t = Instant::now();
            for _ in 0..iters {
                sink ^= black_box(after());
            }
            a_times.push(t.elapsed().as_nanos());
            let t = Instant::now();
            for _ in 0..iters {
                sink ^= black_box(before());
            }
            b_times.push(t.elapsed().as_nanos());
        }
    }
    black_box(sink);
    let b_med = median_ns(b_times) / (iters as f64);
    let a_med = median_ns(a_times) / (iters as f64);
    let ratio = b_med / a_med.max(0.01);
    println!("BENCH | {name:<44} | {b_med:>9.1} ns | {a_med:>9.1} ns | {ratio:>6.2}x");
}

#[test]
#[ignore]
fn bench_before_vs_after() {
    let mut rng = Rng::new(0x23b0_cafe);
    let rounds = 7;

    println!(
        "\n=== cmux-transport paired interleaved BEFORE vs AFTER (--release, median of {rounds} rounds) ==="
    );
    println!("BENCH | {:<44} | {:>12} | {:>12} | {:>7}", "Workload", "BEFORE", "AFTER", "Speedup");

    // 1-3. RelayFrame TaggedDatagrams encode / decode / split_tagged (12 records, ~12 KiB)
    let peer = PeerId([0x42; 16]);
    let payloads: Vec<Vec<u8>> = (0..12).map(|_| rng.bytes(980)).collect();
    let records: Vec<TaggedRecord<'_>> = payloads
        .iter()
        .enumerate()
        .map(|(i, p)| TaggedRecord {
            class: if i.is_multiple_of(2) { 1 } else { 3 },
            tag: if i.is_multiple_of(2) { Some((i as u32, 100 + i as u32)) } else { None },
            data: p.as_slice(),
        })
        .collect();
    let frame = RelayFrame::tagged_datagrams(peer, &records).expect("frame");
    let wire = frame.encode().expect("encode");

    run_paired(
        "RelayFrame::encode (TaggedDatagrams 12x980B)",
        rounds,
        4_000,
        || ref_relay_encode(black_box(&frame)).map_or(0, |b| b.len() as u64),
        || black_box(&frame).encode().map_or(0, |b| b.len() as u64),
    );
    run_paired(
        "RelayFrame::decode (TaggedDatagrams 12x980B)",
        rounds,
        4_000,
        || ref_relay_decode(black_box(&wire)).map_or(0, |f| f.payload.len() as u64),
        || RelayFrame::decode(black_box(&wire)).map_or(0, |f| f.payload.len() as u64),
    );
    run_paired(
        "RelayFrame::split_tagged (12x980B)",
        rounds,
        6_000,
        || ref_split_tagged(black_box(&frame.payload)).map_or(0, |v| v.len() as u64),
        || black_box(&frame).split_tagged().map_or(0, |v| v.len() as u64),
    );
    let slices: Vec<&[u8]> = payloads.iter().map(Vec::as_slice).collect();
    run_paired(
        "RelayFrame::datagrams pack (12x980B)",
        rounds,
        6_000,
        || ref_relay_datagrams(peer, black_box(&slices)).map_or(0, |f| f.payload.len() as u64),
        || RelayFrame::datagrams(peer, black_box(&slices)).map_or(0, |f| f.payload.len() as u64),
    );

    // 5. EgressQueue interactive R5 latest-wins replacement (256 active streams)
    let streams: Vec<(u32, Vec<u8>)> = (0..256u32).map(|k| (k, rng.bytes(160))).collect();
    let t0 = Instant::now();
    run_paired(
        "hop::Leg interactive R5 push (256 streams)",
        rounds,
        200,
        || {
            let mut q = RefInteractiveQueue::new();
            for (k, bytes) in &streams {
                q.push(Record::tagged(*k, 1, bytes.clone()));
            }
            for round in 2..6u32 {
                for (k, bytes) in &streams {
                    q.push(Record::tagged(*k, round, bytes.clone()));
                }
            }
            q.superseded
        },
        || {
            let mut leg = Leg::new(LegConfig::default(), 1, t0);
            for (k, bytes) in &streams {
                let _ = leg.send(Record::tagged(*k, 1, bytes.clone()), t0);
            }
            for round in 2..6u32 {
                for (k, bytes) in &streams {
                    let _ = leg.send(Record::tagged(*k, round, bytes.clone()), t0);
                }
            }
            leg.stats().dropped_superseded
        },
    );

    // 6. hop::Leg duplicate DATA rejection (zero-alloc vs full decode)
    let dup_dgram = HopMsg::Data {
        seq: 1,
        records: (0..4).map(|i| Record::tagged(i, 1, rng.bytes(260))).collect(),
    }
    .encode()
    .expect("encode dup");
    let mut leg_dup = Leg::new(LegConfig::default(), 1, t0);
    let _ = leg_dup.handle(&dup_dgram, t0);
    let mut ref_dup_rx = RefRx::new();
    let _ = ref_dup_rx.arrive(1, &dup_dgram);
    run_paired(
        "hop::Leg::handle duplicate DATA (4x260B)",
        rounds,
        20_000,
        || {
            let ok = HopMsg::decode(black_box(&dup_dgram)).is_ok();
            let fresh = ref_dup_rx.arrive(1, &dup_dgram);
            u64::from(ok && !fresh)
        },
        || u64::from(leg_dup.handle(black_box(&dup_dgram), t0).is_empty()),
    );

    // 7. Word-wide XOR FEC (1200B MTU x 16 packets)
    let fec_pkts: Vec<Vec<u8>> = (0..16).map(|_| rng.bytes(1200)).collect();
    run_paired(
        "hop FEC XOR 16x1200B group",
        rounds,
        8_000,
        || {
            let mut acc = vec![0u8; 1200];
            for p in &fec_pkts {
                ref_xor_into(&mut acc, black_box(p));
            }
            u64::from(acc[0])
        },
        || {
            let mut acc = vec![0u8; 1200];
            for p in &fec_pkts {
                xor_into(&mut acc, black_box(p));
            }
            u64::from(acc[0])
        },
    );

    // 8. Rx sliding window arrive + keep_raw (512 x 1100B packets in-order, exact apples-to-apples)
    let raw_pkt = rng.bytes(1100);
    let guard = Duration::from_millis(3);
    run_paired(
        "hop Rx::arrive+keep_raw (2048x1100B)",
        rounds,
        80,
        || {
            let mut rx = RefRx::new();
            let mut ok = 0u64;
            for seq in 1000..3048u64 {
                if rx.arrive(seq, black_box(&raw_pkt)) {
                    ok += 1;
                }
            }
            ok
        },
        || {
            let mut rx = crate::hop::TestRx::new();
            let mut ok = 0u64;
            for seq in 1000..3048u64 {
                if rx.arrive_and_keep(seq, black_box(&raw_pkt), t0, guard) {
                    ok += 1;
                }
            }
            ok
        },
    );

    // 9. hub::seal + hub::open (1200B & 8 KiB)
    #[cfg(feature = "hub-seal")]
    {
        let raw_key = [0x33u8; 32];
        let key = HubKey::from_bytes(raw_key);
        let header = HubHeader {
            session: [0x11; 16],
            pos: HubPos::new(1, 42),
            source: HubRole::Mac,
            to: HubTo::Viewers,
        };
        let ev_small = rng.bytes(256);
        let sealed_small = seal(&key, &header, &ev_small).expect("seal");
        run_paired(
            "hub::seal + open (256B event)",
            rounds,
            10_000,
            || {
                let s = ref_hub_seal(&raw_key, &header, black_box(&ev_small)).expect("s");
                let o = ref_hub_open(&raw_key, &s).expect("o");
                o.event.len() as u64
            },
            || {
                let s = seal(&key, &header, black_box(&ev_small)).expect("s");
                let o = open(&key, &s).expect("o");
                o.event.len() as u64
            },
        );
        let ev_big = rng.bytes(8192);
        let _ = black_box(&sealed_small);
        run_paired(
            "hub::seal + open (8 KiB event)",
            rounds,
            3_000,
            || {
                let s = ref_hub_seal(&raw_key, &header, black_box(&ev_big)).expect("s");
                let o = ref_hub_open(&raw_key, &s).expect("o");
                o.event.len() as u64
            },
            || {
                let s = seal(&key, &header, black_box(&ev_big)).expect("s");
                let o = open(&key, &s).expect("o");
                o.event.len() as u64
            },
        );
    }

    // 10. STUN binding_success (IPv6)
    let tx_id = [0x5au8; 12];
    let v6_addr = SocketAddr::new(
        IpAddr::V6(Ipv6Addr::new(0x2001, 0xdb8, 0x1234, 0x5678, 1, 2, 3, 4)),
        51820,
    );
    run_paired(
        "stun::binding_success (IPv6)",
        rounds,
        40_000,
        || ref_stun_binding_success(black_box(tx_id), black_box(v6_addr)).len() as u64,
        || binding_success(black_box(tx_id), black_box(v6_addr)).len() as u64,
    );

    // 11. Selector::current() + on_probe() (8 paths, relay-first + regain)
    let cfg = SelectorConfig { upgrade_streak: 3, regain_streak: 2, ..SelectorConfig::default() };
    let mut ref_sel = RefSelector::new(cfg);
    let mut opt_sel = Selector::new(cfg);
    for i in 1..=8u16 {
        let kind = if i <= 6 { PathKind::DirectLan } else { PathKind::DoRelay };
        let med = if i <= 2 {
            Medium::Link
        } else if i <= 6 {
            Medium::Lan
        } else {
            Medium::Routed
        };
        ref_sel.add_path_on(PathId(i), kind, med);
        let _ = opt_sel.add_path_on(PathId(i), kind, med);
    }
    let _ = ref_sel.on_probe(PathId(7), ProbeOutcome::Answered { rtt_us: 25_000 });
    let _ = opt_sel.on_probe(PathId(7), ProbeOutcome::Answered { rtt_us: 25_000 });
    let _ = ref_sel.on_probe(PathId(8), ProbeOutcome::Answered { rtt_us: 30_000 });
    let _ = opt_sel.on_probe(PathId(8), ProbeOutcome::Answered { rtt_us: 30_000 });

    run_paired(
        "Selector::current() (8 paths, held at #7)",
        rounds,
        200_000,
        || black_box(&ref_sel).current().map_or(0, |p| u64::from(p.0)),
        || black_box(&opt_sel).current().map_or(0, |p| u64::from(p.0)),
    );
    run_paired(
        "Selector::on_probe() (8 paths, relay-first)",
        rounds,
        40_000,
        || {
            ref_sel
                .on_probe(PathId(7), ProbeOutcome::Answered { rtt_us: 24_000 })
                .map_or(0, |s| u64::from(s.is_some()))
        },
        || {
            opt_sel
                .on_probe(PathId(7), ProbeOutcome::Answered { rtt_us: 24_000 })
                .map_or(0, |s| u64::from(s.is_some()))
        },
    );

    // 12. medium::medium_of (16 local interfaces)
    let nets: Vec<LocalNetwork> = (0..16u8)
        .map(|i| LocalNetwork {
            interface: if i.is_multiple_of(4) {
                format!("bridge{i}")
            } else if i % 4 == 1 {
                format!("utun{i}")
            } else {
                format!("en{i}")
            },
            address: IpAddr::V4(Ipv4Addr::new(10, i / 4, 0, 1)),
            prefix: if i.is_multiple_of(2) { 16 } else { 24 },
        })
        .collect();
    let target = IpAddr::V4(Ipv4Addr::new(10, 2, 0, 42));
    run_paired(
        "medium::medium_of (16 local interfaces)",
        rounds,
        40_000,
        || ref_medium_of(black_box(target), black_box(&nets)) as u64,
        || medium_of(black_box(target), black_box(&nets)) as u64,
    );
}
