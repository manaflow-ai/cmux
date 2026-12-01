//! A recovery keyframe on a held (ultra, strict) rate over a LAN with a burst of loss (a Wi-Fi fade): the
//! keyframe takes longer to leave than the viewer's NACK round trip, so the viewer asks
//! for a lost shard again while the first repair still waits in the pacer. Every second
//! copy of a shard is queued ahead of the keyframe's rest and of the P-frames behind it
//! (MoMQ R1: don't resend keyframe shards mid-burst). Prints one line per scenario:
//! repairs sent, when the keyframe and the first P-frame behind it were whole at the
//! viewer, and the P-frames' push-to-whole p95; run with `--nocapture` for the table.

use std::collections::{BTreeMap, BTreeSet};

use cmux_rd_core::pacer::{Pacer, StrictWireBudget};
use cmux_rd_core::packetize::Packetizer;
use cmux_rd_proto::{DatagramHeader, FrameBody, MAX_DATAGRAM_VPC, REF_NONE, flags};

const INTERVAL_US: u64 = 16_667;
const FEEDBACK_US: u64 = 5_000;
const END_US: u64 = 600_000;

fn body(frame: u32, len: usize) -> FrameBody {
    FrameBody {
        t_capture_us: u64::from(frame) * INTERVAL_US,
        ref_frame: REF_NONE,
        ltr_token: None,
        access_unit: (0..len).map(|i| (i as u32 ^ (i as u32 >> 8) ^ frame) as u8).collect(),
    }
}

struct Scenario {
    name: &'static str,
    rate_bps: u64,
    keyframe_bytes: usize,
    p_frame_bytes: usize,
    /// One-way delay, µs.
    owd_us: u64,
    /// The keyframe's first transmissions of these shards are lost (a fade).
    lose: std::ops::Range<u16>,
}

#[derive(Debug, Default)]
struct Outcome {
    repairs_sent: usize,
    duplicate_repairs: usize,
    keyframe_whole_us: u64,
    first_p_whole_us: u64,
    p_p95_us: u64,
}

fn run(s: &Scenario) -> Outcome {
    let mut pacer = Pacer::strict(StrictWireBudget::new(s.rate_bps));
    let mut pz = Packetizer::new(0, MAX_DATAGRAM_VPC);
    // Host history: frame -> datagrams, and push times.
    let mut history: BTreeMap<u32, Vec<Vec<u8>>> = BTreeMap::new();
    let mut pushed_at: BTreeMap<u32, u64> = BTreeMap::new();
    // Viewer: shards received per frame, shard counts, when each frame was whole.
    let mut got: BTreeMap<u32, BTreeSet<u16>> = BTreeMap::new();
    let mut count: BTreeMap<u32, u16> = BTreeMap::new();
    let mut whole_at: BTreeMap<u32, u64> = BTreeMap::new();
    // Datagrams in flight: (arrival time, frame, index).
    let mut in_flight: Vec<(u64, u32, u16)> = Vec::new();
    // Viewer: when each missing shard was last asked for.
    let mut asked: BTreeMap<(u32, u16), u64> = BTreeMap::new();
    let mut nacks: Vec<(u64, Vec<(u32, u16)>)> = Vec::new();
    let mut sent_once: BTreeSet<(u32, u16)> = BTreeSet::new();
    let mut out = Outcome::default();
    let nack_rtt = 2 * s.owd_us + 1_000;

    let mut frame = 1u32;
    let mut now = 0u64;
    let mut next_frame = 0u64;
    let mut next_feedback = FEEDBACK_US;
    while now <= END_US {
        if now >= next_frame {
            let (len, fl) =
                if frame == 1 { (s.keyframe_bytes, flags::KEYFRAME) } else { (s.p_frame_bytes, 0) };
            let p = pz.packetize(frame, fl, &body(frame, len), 0).expect("packetize");
            count.insert(frame, p.data_shards);
            history.insert(frame, p.datagrams.clone());
            pushed_at.insert(frame, now);
            pacer.push_frame(p.datagrams, s.rate_bps, INTERVAL_US, now);
            frame += 1;
            next_frame += INTERVAL_US;
        }
        // Host: NACKs that reached it are answered through the pacer (64 at most).
        let (due, later): (Vec<_>, Vec<_>) = nacks.drain(..).partition(|(at, _)| *at <= now);
        nacks = later;
        for (_, list) in due {
            let repairs: Vec<Vec<u8>> =
                list.iter().take(64).map(|(f, i)| history[f][usize::from(*i)].clone()).collect();
            pacer.push_repair(repairs, s.rate_bps, now);
        }
        for d in pacer.due(now) {
            let (h, _) = DatagramHeader::decode(&d).expect("header");
            let key = (h.frame, h.index);
            let first = sent_once.insert(key);
            if !first {
                out.repairs_sent += 1;
                if got.get(&h.frame).is_some_and(|g| g.contains(&h.index))
                    || in_flight.iter().any(|&(_, f, i)| (f, i) == key)
                {
                    out.duplicate_repairs += 1;
                }
            }
            let lost = first && h.frame == 1 && s.lose.contains(&h.index);
            if !lost {
                in_flight.push((now + s.owd_us, h.frame, h.index));
            }
        }
        // Viewer: arrivals.
        in_flight.retain(|&(at, f, i)| {
            if at > now {
                return true;
            }
            let g = got.entry(f).or_default();
            g.insert(i);
            if g.len() == usize::from(count[&f]) {
                whole_at.entry(f).or_insert(at);
            }
            false
        });
        // Viewer feedback: NACK each gap below the highest shard seen, again once a NACK
        // round trip has passed without it.
        if now >= next_feedback {
            next_feedback += FEEDBACK_US;
            let mut list = Vec::new();
            for (&f, g) in &got {
                let Some(&top) = g.iter().next_back() else { continue };
                for i in 0..top {
                    if g.contains(&i) {
                        continue;
                    }
                    let last = asked.get(&(f, i)).copied();
                    if last.is_none_or(|t| now >= t + nack_rtt) {
                        asked.insert((f, i), now);
                        list.push((f, i));
                    }
                }
            }
            if !list.is_empty() {
                nacks.push((now + s.owd_us, list));
            }
        }
        let wake = [pacer.next_deadline_us(), Some(next_frame), Some(next_feedback)]
            .into_iter()
            .flatten()
            .chain(in_flight.iter().map(|&(at, _, _)| at))
            .chain(nacks.iter().map(|&(at, _)| at))
            .min()
            .unwrap_or(END_US + 1);
        now = wake.max(now + 1);
    }
    out.keyframe_whole_us = whole_at.get(&1).copied().unwrap_or(u64::MAX);
    out.first_p_whole_us = whole_at.get(&2).copied().unwrap_or(u64::MAX);
    let mut lat: Vec<u64> =
        whole_at.iter().filter(|(f, _)| **f > 1).map(|(f, at)| at - pushed_at[f]).collect();
    lat.sort_unstable();
    out.p_p95_us = lat.get(lat.len() * 95 / 100).copied().unwrap_or(u64::MAX);
    out
}

#[test]
fn a_shard_asked_for_again_mid_keyframe_is_not_queued_twice() {
    let scenarios = [
        Scenario {
            name: "lan-20mbps-fade100",
            rate_bps: 20_000_000,
            keyframe_bytes: 300_000,
            p_frame_bytes: 12_000,
            owd_us: 1_000,
            lose: 40..140,
        },
        Scenario {
            name: "lan-10mbps-fade150",
            rate_bps: 10_000_000,
            keyframe_bytes: 200_000,
            p_frame_bytes: 8_000,
            owd_us: 1_000,
            lose: 20..170,
        },
        Scenario {
            name: "near-20mbps-fade100",
            rate_bps: 20_000_000,
            keyframe_bytes: 300_000,
            p_frame_bytes: 12_000,
            owd_us: 5_000,
            lose: 40..140,
        },
    ];
    for s in &scenarios {
        let o = run(s);
        println!(
            "{{\"scenario\":\"{}\",\"repairs_sent\":{},\"duplicate_repairs\":{},\"keyframe_whole_ms\":{:.1},\"first_p_whole_ms\":{:.1},\"p_frame_p95_ms\":{:.1}}}",
            s.name,
            o.repairs_sent,
            o.duplicate_repairs,
            o.keyframe_whole_us as f64 / 1e3,
            o.first_p_whole_us as f64 / 1e3,
            o.p_p95_us as f64 / 1e3,
        );
        assert!(o.keyframe_whole_us < END_US, "{}: the keyframe never completed", s.name);
        // A repair that already left can still be asked for again before it lands (the
        // pacer cannot know); one still queued is never sent twice. Before, each faded
        // shard went out several times over (833 copies for 100 faded shards), and the
        // keyframe took 553 ms instead of 186 on the first row.
        let faded = usize::from(s.lose.end - s.lose.start);
        assert!(
            o.duplicate_repairs < faded,
            "{}: shards went out again while queued: {o:?}",
            s.name
        );
        let ideal_us =
            (s.keyframe_bytes + faded * MAX_DATAGRAM_VPC) as u64 * 8_000_000 / s.rate_bps;
        assert!(
            o.keyframe_whole_us < ideal_us * 3 / 2 + s.owd_us,
            "{}: the keyframe took {} us, its bytes and repairs take {ideal_us} us: {o:?}",
            s.name,
            o.keyframe_whole_us
        );
    }
}
