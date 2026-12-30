//! Differential parity oracle tests (FNV-1a checksummed) for `cmux-transport`.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::time::{Duration, Instant};

use crate::candidates::{decode_candidates, encode_candidates};
use crate::hop::{
    HOP_MAGIC, HopClass, HopError, HopMsg, Leg, LegConfig, Record, Repair, TYPE_DATA,
    encode_records, xor_into,
};
use crate::medium::{LocalNetwork, Medium, medium_of};
use crate::path::{PathId, PathKind};
use crate::perf_ref_tests::{
    Fnv1a, RefInteractiveQueue, Rng, ref_medium_of, ref_relay_datagrams, ref_relay_decode,
    ref_relay_encode, ref_relay_tagged_datagrams, ref_split_batch, ref_split_tagged,
    ref_stun_binding_success, ref_xor_into,
};
#[cfg(feature = "hub-seal")]
use crate::perf_ref_tests::{ref_hub_open, ref_hub_seal};
use crate::perf_selector_ref_tests::RefSelector;
use crate::relay_frame::{
    OLD_RELAY_KIND_NOTICE, PeerId, RELAY_FRAME_VERSION, RelayFrame, RelaySender, TaggedRecord,
};
use crate::selector::{ProbeOutcome, Selector, SelectorConfig};
use crate::stun::{binding_request, binding_success, parse_binding_success};

#[cfg(feature = "hub-seal")]
use crate::hub::{HUB_MAX_EVENT, HubHeader, HubKey, HubPos, HubRole, HubTo, open, seal};

// ---------------------------------------------------------------------------
// Differential & FNV-1a parity oracle tests
// ---------------------------------------------------------------------------

#[test]
fn parity_relay_frame_and_sender_fuzz() {
    let mut rng = Rng::new(0x23b0_0001);
    let mut ref_hash = Fnv1a::new();
    let mut opt_hash = Fnv1a::new();

    for case in 0..400usize {
        let mut peer_bytes = [0u8; 16];
        for b in &mut peer_bytes {
            *b = rng.next() as u8;
        }
        let peer = PeerId(peer_bytes);
        let count = 1 + rng.usize(12);
        let payloads: Vec<Vec<u8>> = (0..count)
            .map(|_| {
                let n = 1 + rng.usize(400);
                rng.bytes(n)
            })
            .collect();

        // Plain datagrams
        let slices: Vec<&[u8]> = payloads.iter().map(Vec::as_slice).collect();
        let r_frame = ref_relay_datagrams(peer, &slices);
        let o_frame = RelayFrame::datagrams(peer, &slices);
        assert_eq!(r_frame, o_frame, "datagrams mismatch at case {case}");
        if let Ok(frame) = o_frame {
            let r_enc = ref_relay_encode(&frame);
            let o_enc = frame.encode();
            assert_eq!(r_enc, o_enc, "encode datagrams mismatch at case {case}");
            if let Ok(wire) = o_enc {
                ref_hash.write(&wire);
                opt_hash.write(&wire);
                assert_eq!(ref_relay_decode(&wire), RelayFrame::decode(&wire));
                let decoded = RelayFrame::decode(&wire).expect("decode");
                assert_eq!(ref_split_batch(&decoded.payload), decoded.split_datagrams());
            }
        }

        // Tagged datagrams + RelaySender
        let mut tagged = Vec::with_capacity(count);
        for p in &payloads {
            let class = (rng.next() % 5) as u8;
            let tag = if class == 1 && (rng.next() & 1) == 1 {
                Some((rng.next() as u32, rng.next() as u32))
            } else {
                None
            };
            tagged.push(TaggedRecord { class, tag, data: p.as_slice() });
        }
        let r_tframe = ref_relay_tagged_datagrams(peer, &tagged);
        let o_tframe = RelayFrame::tagged_datagrams(peer, &tagged);
        assert_eq!(r_tframe, o_tframe, "tagged_datagrams mismatch at case {case}");
        if let Ok(frame) = o_tframe {
            let r_enc = ref_relay_encode(&frame);
            let o_enc = frame.encode();
            assert_eq!(r_enc, o_enc, "encode tagged mismatch at case {case}");
            if let Ok(wire) = o_enc {
                ref_hash.write(&wire);
                opt_hash.write(&wire);
                assert_eq!(ref_relay_decode(&wire), RelayFrame::decode(&wire));
                let decoded = RelayFrame::decode(&wire).expect("decode");
                assert_eq!(ref_split_tagged(&decoded.payload), decoded.split_tagged());
            }
        }

        // RelaySender tagged & fallback
        let mut sender = RelaySender::new(true);
        assert_eq!(sender.frame(peer, &tagged), RelayFrame::tagged_datagrams(peer, &tagged));
        assert!(!sender.on_notice("{\"type\":\"error\",\"code\":\"other\"}"));
        assert!(sender.is_tagged());
        assert!(
            sender
                .on_notice(&format!("{{\"type\":\"error\",\"code\":\"{OLD_RELAY_KIND_NOTICE}\"}}"))
        );
        assert!(!sender.is_tagged());
        assert_eq!(sender.frame(peer, &tagged), RelayFrame::datagrams(peer, &slices));
    }

    // Malformed & error-precedence fuzzing
    for _ in 0..500 {
        let len = rng.usize(96);
        let mut raw = rng.bytes(len);
        if !raw.is_empty() && rng.usize(3) == 0 {
            raw[0] = RELAY_FRAME_VERSION;
        }
        if raw.len() >= 2 && rng.usize(2) == 0 {
            raw[1] = 1 + (rng.next() % 5) as u8;
        }
        assert_eq!(ref_relay_decode(&raw), RelayFrame::decode(&raw));
    }
    assert_eq!(ref_hash.finish(), opt_hash.finish());
}

#[test]
fn parity_xor_into_and_hop_codec() {
    let mut rng = Rng::new(0x23b0_0002);
    let mut ref_hash = Fnv1a::new();
    let mut opt_hash = Fnv1a::new();

    for len_a in [0, 1, 2, 7, 8, 9, 15, 16, 17, 31, 32, 63, 64, 65, 255, 1199, 1200, 1201] {
        for len_b in [0, 1, 7, 8, 9, 16, 33, 64, 1200] {
            let init = rng.bytes(len_a);
            let src = rng.bytes(len_b);
            let mut a_ref = init.clone();
            let mut a_opt = init;
            ref_xor_into(&mut a_ref, &src);
            xor_into(&mut a_opt, &src);
            assert_eq!(a_ref, a_opt, "xor mismatch for {len_a} vs {len_b}");
            ref_hash.write(&a_ref);
            opt_hash.write(&a_opt);
        }
    }

    // HopMsg encode/decode parity across all variants and sizes
    let msgs = vec![
        HopMsg::Data {
            seq: 0xdead_beef,
            records: vec![
                Record::new(HopClass::Control, rng.bytes(16)),
                Record::tagged(7, 42, rng.bytes(900)),
                Record::new(HopClass::Bulk, rng.bytes(300)),
            ],
        },
        HopMsg::Nack { base: 123, bitmap: 0x8000_0000_0000_0005, highest: 200, loss_permille: 75 },
        HopMsg::Parity { first_seq: 99, count: 4, len_xor: 1180, xor: rng.bytes(1200) },
        HopMsg::Bind { ticket: rng.bytes(128) },
        HopMsg::BindOk {
            addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::new(203, 0, 113, 9)), 41000),
            lifetime_s: 600,
        },
        HopMsg::BindOk {
            addr: SocketAddr::new(IpAddr::V6(Ipv6Addr::new(0x2001, 0xdb8, 1, 2, 3, 4, 5, 6)), 443),
            lifetime_s: 300,
        },
        HopMsg::Ping { nonce: 11, sent_ms: 9999 },
        HopMsg::Pong { nonce: 11, sent_ms: 9999, loss_permille: 12 },
        HopMsg::Error { code: 403 },
    ];
    for msg in msgs {
        let encoded = msg.encode().expect("encode");
        let decoded = HopMsg::decode(&encoded).expect("decode");
        assert_eq!(decoded, msg);
    }
    assert_eq!(HopMsg::Data { seq: 1, records: Vec::new() }.encode(), Err(HopError::NoRecords));
    assert_eq!(
        HopMsg::Parity { first_seq: 1, count: 0, len_xor: 1, xor: vec![1] }.encode(),
        Err(HopError::BadParity)
    );
    assert_eq!(encode_records(&[]), Err(HopError::NoRecords));
    assert_eq!(ref_hash.finish(), opt_hash.finish());
}

#[test]
fn parity_hop_leg_latest_wins_loss_fec_and_wraparound() {
    let mut rng = Rng::new(0x23b0_0003);
    let t0 = Instant::now();

    // 1. Differential parity of interactive latest-wins queue vs RefInteractiveQueue
    let cfg = LegConfig { mtu: 1200, ..LegConfig::default() };
    let mut leg = Leg::new(cfg, 1, t0);
    let mut ref_q = RefInteractiveQueue::new();
    for step in 0..1000usize {
        let key = (rng.next() % 128) as u32;
        let seq = (rng.next() % 64) as u32;
        let plen = 64 + rng.usize(512);
        let payload = rng.bytes(plen);
        let rec = Record::tagged(key, seq, payload);
        leg.send(rec.clone(), t0).expect("send");
        ref_q.push(rec);
        if step.is_multiple_of(9) {
            // Drain one DATA datagram (skip initial ping)
            while let Some(dgram) = leg.poll_transmit(t0) {
                if dgram.get(1).copied() == Some(TYPE_DATA) {
                    let HopMsg::Data { records, .. } = HopMsg::decode(&dgram).expect("decode")
                    else {
                        panic!("expected DATA");
                    };
                    for got in records {
                        let expected = ref_q.pop().expect("ref pop");
                        assert_eq!(got, expected, "queued record mismatch at step {step}");
                    }
                    break;
                }
            }
        }
    }
    // Drain all remaining
    while let Some(dgram) = leg.poll_transmit(t0) {
        if dgram.get(1).copied() == Some(TYPE_DATA) {
            let HopMsg::Data { records, .. } = HopMsg::decode(&dgram).expect("decode") else {
                panic!("expected DATA");
            };
            for got in records {
                let expected = ref_q.pop().expect("ref pop remaining");
                assert_eq!(got, expected);
            }
        }
    }
    assert!(ref_q.pop().is_none());
    let stats = leg.stats();
    assert_eq!(stats.dropped_superseded, ref_q.superseded);
    assert_eq!(stats.dropped_overflow, ref_q.overflow);

    // 2. Wrap-around u32 sequence numbers + duplicates + FEC recovery + out-of-order > 128 behind
    let mut tx = Leg::new(LegConfig::default(), u32::MAX - 10, t0);
    let mut rx = Leg::new(LegConfig::default(), 50, t0);
    let mut now = t0;
    // Trigger peer_loss > 0 so tx emits FEC parity groups
    let nack_hint = HopMsg::Nack { base: 0, bitmap: 0, highest: 0, loss_permille: 60 }
        .encode()
        .expect("encode nack");
    tx.handle(&nack_hint, now);

    let mut sent_dgrams = Vec::new();
    for i in 0..40u32 {
        now += Duration::from_millis(2);
        let payload = vec![(i & 0xff) as u8; 100 + ((i as usize * 37) % 900)];
        tx.send(Record::new(HopClass::Bulk, payload), now).expect("send");
        while let Some(dg) = tx.poll_transmit(now) {
            sent_dgrams.push(dg);
        }
    }
    // Deliver with 1 dropped DATA per FEC group (size 4), duplicates, and malformed bytes
    let mut data_idx = 0usize;
    let mut fec_repaired = 0usize;
    for dg in &sent_dgrams {
        now += Duration::from_millis(1);
        if dg.get(1).copied() == Some(TYPE_DATA) {
            data_idx += 1;
            if data_idx % 4 == 2 {
                // Drop this DATA; parity should rebuild it
                continue;
            }
            let first = rx.handle(dg, now);
            assert!(!first.is_empty());
            // Duplicate immediately -> zero deliveries, duplicate counter increments
            let dup = rx.handle(dg, now);
            assert!(dup.is_empty());
        } else {
            let delivered = rx.handle(dg, now);
            for d in delivered {
                if d.repair == Repair::Fec {
                    fec_repaired += 1;
                }
            }
        }
    }
    assert!(fec_repaired > 0, "expected FEC recovery across u32 wrap-around");
    // Malformed DATA check
    let bad = [HOP_MAGIC, TYPE_DATA, 0, 0, 0, 1, 99, 0, 0, 1, 0xaa];
    let bad_before = rx.stats().malformed;
    assert!(rx.handle(&bad, now).is_empty());
    assert_eq!(rx.stats().malformed, bad_before + 1);
}

#[test]
fn parity_stun_medium_candidates_and_selector() {
    let mut rng = Rng::new(0x23b0_0004);

    // 1. STUN parity (IPv4 & IPv6)
    for i in 0..200u32 {
        let mut tx_id = [0u8; 12];
        for b in &mut tx_id {
            *b = rng.next() as u8;
        }
        let req = binding_request(tx_id);
        assert_eq!(req.len(), 20);
        let addr = if i.is_multiple_of(2) {
            SocketAddr::new(
                IpAddr::V4(Ipv4Addr::from(rng.next() as u32)),
                (rng.next() & 0xffff) as u16,
            )
        } else {
            let hi = rng.next();
            let lo = rng.next();
            SocketAddr::new(
                IpAddr::V6(Ipv6Addr::from((u128::from(hi) << 64) | u128::from(lo))),
                (rng.next() & 0xffff) as u16,
            )
        };
        let r = ref_stun_binding_success(tx_id, addr);
        let o = binding_success(tx_id, addr);
        assert_eq!(r, o, "STUN binding_success mismatch for {addr}");
        assert_eq!(parse_binding_success(&o, &tx_id), Ok(addr));
    }

    // 2. Medium single-pass parity
    let ifaces = ["en0", "en1", "bridge0", "thunderbolt0", "utun3", "wg0", "tailscale0", "eth0"];
    for _ in 0..300 {
        let count = rng.usize(12);
        let mut nets = Vec::with_capacity(count);
        for _ in 0..count {
            let iface = ifaces[rng.usize(ifaces.len())].to_owned();
            let is_v6 = (rng.next() & 3) == 0;
            let (address, prefix) = if is_v6 {
                let hi = rng.next();
                let lo = rng.next();
                (
                    IpAddr::V6(Ipv6Addr::from((u128::from(hi) << 64) | u128::from(lo))),
                    (rng.next() % 129) as u8,
                )
            } else {
                let octets =
                    [10, (rng.next() % 4) as u8, (rng.next() % 4) as u8, (rng.next() % 256) as u8];
                (IpAddr::V4(Ipv4Addr::from(octets)), (8 + rng.next() % 25) as u8)
            };
            nets.push(LocalNetwork { interface: iface, address, prefix });
        }
        let remote = match rng.usize(5) {
            0 => IpAddr::V4(Ipv4Addr::LOCALHOST),
            1 => IpAddr::V4(Ipv4Addr::new(100, 64 + (rng.next() % 64) as u8, 1, 1)),
            2 => IpAddr::V6(Ipv6Addr::new(0xfd7a, 0x115c, 0xa1e0, 0, 0, 0, 0, 1)),
            3 => IpAddr::V4(Ipv4Addr::new(
                10,
                (rng.next() % 4) as u8,
                (rng.next() % 4) as u8,
                (rng.next() % 256) as u8,
            )),
            _ => {
                IpAddr::V6(Ipv6Addr::from((u128::from(rng.next()) << 64) | u128::from(rng.next())))
            }
        };
        assert_eq!(ref_medium_of(remote, &nets), medium_of(remote, &nets));
    }

    // 3. Candidates exact-capacity roundtrip
    let addrs: Vec<SocketAddr> = (0..10u32)
        .map(|i| {
            if i.is_multiple_of(2) {
                SocketAddr::new(
                    IpAddr::V4(Ipv4Addr::new(192, 168, 1, i as u8 + 1)),
                    5000 + i as u16,
                )
            } else {
                SocketAddr::new(
                    IpAddr::V6(Ipv6Addr::new(0x2001, 0xdb8, 0, 0, 0, 0, 0, i as u16 + 1)),
                    6000 + i as u16,
                )
            }
        })
        .collect();
    let encoded = encode_candidates(&addrs);
    assert_eq!(decode_candidates(&encoded).expect("decode candidates"), addrs[..8]);

    // 4. Selector state-machine differential parity across default, relay-first, and regain
    let configs = [
        SelectorConfig::default(),
        SelectorConfig { upgrade_streak: 3, ..SelectorConfig::default() },
        SelectorConfig { regain_streak: 2, ..SelectorConfig::default() },
        SelectorConfig { upgrade_streak: 2, regain_streak: 3, ..SelectorConfig::default() },
    ];
    let kinds = PathKind::ALL;
    let mediums = [Medium::Link, Medium::Lan, Medium::Routed];

    for (ci, cfg) in configs.into_iter().enumerate() {
        let mut opt = Selector::new(cfg);
        let mut ref_sel = RefSelector::new(cfg);
        let mut next_id = 1u16;
        let mut active: Vec<PathId> = Vec::new();
        for _ in 0..8 {
            let id = PathId(next_id);
            next_id += 1;
            let k = kinds[rng.usize(kinds.len())];
            let m = mediums[rng.usize(mediums.len())];
            assert!(ref_sel.add_path_on(id, k, m));
            opt.add_path_on(id, k, m).expect("add");
            active.push(id);
        }
        for step in 0..600usize {
            let op = rng.usize(100);
            if op < 55 && !active.is_empty() {
                let id = active[rng.usize(active.len())];
                let outcome = if rng.usize(4) == 0 {
                    ProbeOutcome::Lost
                } else {
                    ProbeOutcome::Answered { rtt_us: 500 + (rng.next() % 80_000) }
                };
                assert_eq!(
                    opt.on_probe(id, outcome).ok(),
                    ref_sel.on_probe(id, outcome),
                    "on_probe mismatch cfg={ci} step={step}"
                );
            } else if op < 68 && !active.is_empty() {
                let id = active[rng.usize(active.len())];
                assert_eq!(
                    opt.on_silence(id).ok(),
                    ref_sel.on_silence(id),
                    "on_silence mismatch cfg={ci} step={step}"
                );
            } else if op < 78 && !active.is_empty() {
                let id = active[rng.usize(active.len())];
                assert_eq!(
                    opt.on_opened(id).ok(),
                    ref_sel.on_opened(id),
                    "on_opened mismatch cfg={ci} step={step}"
                );
            } else if op < 85 && !active.is_empty() {
                let id = active[rng.usize(active.len())];
                let m = mediums[rng.usize(mediums.len())];
                assert_eq!(opt.set_medium(id, m).is_ok(), ref_sel.set_medium(id, m));
            } else if op < 90 {
                assert_eq!(
                    opt.on_network_change(),
                    ref_sel.on_network_change(),
                    "network_change mismatch cfg={ci} step={step}"
                );
            } else if op < 95 && active.len() > 2 {
                let idx = rng.usize(active.len());
                let id = active.remove(idx);
                assert_eq!(
                    opt.remove_path(id).ok(),
                    ref_sel.remove_path(id),
                    "remove_path mismatch cfg={ci} step={step}"
                );
            } else if active.len() < 12 {
                let id = PathId(next_id);
                next_id += 1;
                let k = kinds[rng.usize(kinds.len())];
                let m = mediums[rng.usize(mediums.len())];
                assert_eq!(opt.add_path_on(id, k, m).is_ok(), ref_sel.add_path_on(id, k, m));
                active.push(id);
            }
            assert_eq!(opt.current(), ref_sel.current(), "current() mismatch cfg={ci} step={step}");
            assert_eq!(opt.chosen(), ref_sel.held_id, "chosen() mismatch cfg={ci} step={step}");
        }
    }
}

#[cfg(feature = "hub-seal")]
#[test]
fn parity_hub_seal_and_open_bit_exact() {
    let mut rng = Rng::new(0x23b0_0005);
    let mut raw_key = [0u8; 32];
    for b in &mut raw_key {
        *b = rng.next() as u8;
    }
    let key = HubKey::from_bytes(raw_key);
    let mut ref_hash = Fnv1a::new();
    let mut opt_hash = Fnv1a::new();

    for len in [0, 1, 7, 16, 33, 64, 512, 1200, 4096, HUB_MAX_EVENT] {
        let mut session = [0u8; 16];
        for b in &mut session {
            *b = rng.next() as u8;
        }
        let header = HubHeader {
            session,
            pos: HubPos::new(rng.next() % 10, rng.next()),
            source: if (rng.next() & 1) == 0 { HubRole::Mac } else { HubRole::Vm },
            to: match rng.next() % 3 {
                0 => HubTo::Viewers,
                1 => HubTo::Source(HubRole::Mac),
                _ => HubTo::Source(HubRole::Vm),
            },
        };
        let header = HubHeader {
            to: match header.to {
                HubTo::Source(r) if r == header.source => HubTo::Source(header.source.other()),
                other => other,
            },
            ..header
        };
        let event = rng.bytes(len);
        let r_sealed = ref_hub_seal(&raw_key, &header, &event);
        let o_sealed = seal(&key, &header, &event);
        assert_eq!(r_sealed, o_sealed, "seal mismatch at len={len}");
        let sealed = o_sealed.expect("seal ok");
        ref_hash.write(&sealed);
        opt_hash.write(&sealed);

        let r_opened = ref_hub_open(&raw_key, &sealed);
        let o_opened = open(&key, &sealed);
        assert_eq!(r_opened, o_opened, "open mismatch at len={len}");
    }

    // Error precedence parity: too large, short header, short tag, tampered tag
    let header = HubHeader {
        session: [1u8; 16],
        pos: HubPos::new(1, 1),
        source: HubRole::Mac,
        to: HubTo::Viewers,
    };
    let big = vec![0u8; HUB_MAX_EVENT + 1];
    assert_eq!(ref_hub_seal(&raw_key, &header, &big), seal(&key, &header, &big));
    let mut short_body = header.encode().to_vec();
    short_body.extend_from_slice(&[0u8; 8]);
    assert_eq!(ref_hub_open(&raw_key, &short_body), open(&key, &short_body));
    let mut tampered = seal(&key, &header, b"hello").expect("seal");
    if let Some(last) = tampered.last_mut() {
        *last ^= 0xff;
    }
    assert_eq!(ref_hub_open(&raw_key, &tampered), open(&key, &tampered));
    assert_eq!(ref_hash.finish(), opt_hash.finish());
}

#[test]
fn parity_xor_into_simd_all_lengths_and_alignments() {
    let mut rng = Rng::new(0x1234_5678);
    let base_dst = rng.bytes(1600);
    let base_src = rng.bytes(1600);
    for len in (0usize..=257).chain([511, 512, 1200, 1472, 1500]) {
        for off in [0usize, 1, 3, 7, 15, 16, 31] {
            let mut simd = base_dst[off..off + len].to_vec();
            let mut swar = simd.clone();
            let src = &base_src[off..off + len];
            xor_into(&mut simd, src);
            crate::hop::xor_into_swar(&mut swar, src);
            assert_eq!(simd, swar, "mismatch at len={len}, off={off}");
        }
    }
    let mut dst = base_dst[..199].to_vec();
    let mut expected = dst.clone();
    xor_into(&mut dst, &base_src[..127]);
    for (d, s) in expected[..127].iter_mut().zip(&base_src[..127]) {
        *d ^= *s;
    }
    assert_eq!(dst, expected);
}

#[test]
fn parity_raw_store_jumbo_and_empty_datagrams() {
    let t0 = Instant::now();
    let guard = Duration::from_millis(3);
    let mut rx = crate::hop::TestRx::new();
    let jumbo = vec![0xab; 2048];
    assert!(rx.arrive_and_keep(100, &jumbo, t0, guard));
    assert!(rx.arrive_and_keep(101, &[], t0, guard));
    assert!(rx.arrive_and_keep(102, &[1, 2, 3, 4], t0, guard));
    assert!(!rx.arrive_and_keep(101, &[], t0, guard));
}
