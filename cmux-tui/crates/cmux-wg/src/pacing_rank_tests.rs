//! Ranks between bulk connections ([`Pacer::set_port_rank`]).

use std::time::Duration;

use tokio::time::Instant;

use super::{Pacer, STARVE_AFTER, segment};

const SEGMENT: u32 = 1200;
/// The ports of a better and a worse stream, and one no rank names.
const CHAT: u16 = 7430;
const BODY: u16 = 7431;
const PLAIN: u16 = 7420;

fn tcp(from: u16, to: u16, seq: u32, ack: Option<u32>, payload: usize) -> Vec<u8> {
    let total = u16::try_from(40 + payload).unwrap();
    let mut packet = vec![0x45, 0, 0, 0, 0, 0, 0, 0, 64, 6, 0, 0, 10, 0, 0, 1, 10, 0, 0, 2];
    packet[2..4].copy_from_slice(&total.to_be_bytes());
    packet.extend(from.to_be_bytes());
    packet.extend(to.to_be_bytes());
    packet.extend(seq.to_be_bytes());
    packet.extend(ack.unwrap_or(0).to_be_bytes());
    packet.extend([0x50, if ack.is_some() { 0x10 } else { 0 }, 0xFF, 0xFF, 0, 0, 0, 0]);
    packet.resize(40 + payload, 0);
    packet
}

fn ranked() -> Pacer {
    let mut pacer = Pacer::default();
    pacer.set_port_rank(CHAT, 50);
    pacer.set_port_rank(BODY, 200);
    pacer
}

/// A backlog of `count` data segments from local port 40000 + `port` to `port`.
fn backlog(pacer: &mut Pacer, port: u16, count: u32, now: Instant) {
    for index in 0..count {
        pacer.push(
            tcp(40_000 + port % 100, port, 1 + index * SEGMENT, Some(1), SEGMENT as usize),
            now,
        );
    }
}

/// Everything that leaves until `until`, as (when, the remote port, payload bytes). Every
/// segment is acknowledged 20 ms after it left, so no window holds a connection for long.
fn run(pacer: &mut Pacer, start: Instant, until: Duration) -> Vec<(Duration, u16, u32)> {
    let mut left = Vec::new();
    let mut acks: Vec<(Instant, Vec<u8>)> = Vec::new();
    let mut now = start;
    let end = start + until;
    while now < end {
        acks.retain(|(at, ack)| {
            let due = *at <= now;
            if due {
                pacer.received(ack, now);
            }
            !due
        });
        match pacer.pop(now) {
            Ok(Some(packet)) => {
                let sent = segment(&packet).unwrap();
                left.push((now - start, sent.destination.1, sent.len));
                if sent.len > 0 {
                    let ack = tcp(
                        sent.destination.1,
                        sent.source.1,
                        1,
                        Some(sent.seq.wrapping_add(sent.len)),
                        0,
                    );
                    acks.push((now + Duration::from_millis(20), ack));
                }
            }
            Ok(None) | Err(_) => now += Duration::from_millis(1),
        }
    }
    left
}

fn bytes(left: &[(Duration, u16, u32)], port: u16) -> u32 {
    left.iter().filter(|(_, to, _)| *to == port).map(|(_, _, len)| len).sum()
}

/// Strict between ranks: while the better stream has a backlog, the worse one sends only
/// its one packet each [`STARVE_AFTER`], and all of its backlog once the better one is done.
#[test]
fn a_worse_rank_waits_for_a_better_ranks_backlog_and_is_not_starved() {
    let start = Instant::now();
    let mut pacer = ranked();
    backlog(&mut pacer, BODY, 400, start);
    backlog(&mut pacer, CHAT, 400, start);
    let left = run(&mut pacer, start, Duration::from_secs(30));
    assert_eq!(bytes(&left, CHAT), 400 * SEGMENT, "the better rank's backlog left");
    assert_eq!(bytes(&left, BODY), 400 * SEGMENT, "and then the worse rank's");
    let chat_done = left
        .iter()
        .filter(|(_, to, len)| *to == CHAT && *len > 0)
        .map(|(at, _, _)| *at)
        .max()
        .unwrap();
    let during: Vec<_> = left
        .iter()
        .filter(|(at, to, len)| *to == BODY && *len > 0 && *at < chat_done)
        .map(|(at, _, _)| *at)
        .collect();
    // The floor: about one packet each STARVE_AFTER, never more.
    let most = chat_done.as_millis() / STARVE_AFTER.as_millis() + 6;
    assert!(
        during.len() as u128 <= most,
        "{} packets of the worse rank in {chat_done:?}",
        during.len()
    );
    if chat_done > 3 * STARVE_AFTER {
        assert!(during.len() >= 2, "the worse rank was starved for {chat_done:?}: {during:?}");
        for pair in during.windows(2).skip(5) {
            assert!(pair[1] - pair[0] >= STARVE_AFTER - Duration::from_millis(2), "{pair:?}");
        }
    }
}

/// The same backlogs without ranks share the path: the control for the test above.
#[test]
fn without_ranks_two_backlogs_leave_side_by_side() {
    let start = Instant::now();
    let mut pacer = Pacer::default();
    backlog(&mut pacer, BODY, 400, start);
    backlog(&mut pacer, CHAT, 400, start);
    let left = run(&mut pacer, start, Duration::from_secs(30));
    let chat_done = left
        .iter()
        .filter(|(_, to, len)| *to == CHAT && *len > 0)
        .map(|(at, _, _)| *at)
        .max()
        .unwrap();
    let body_before: u32 = left
        .iter()
        .filter(|(at, to, _)| *to == BODY && *at < chat_done)
        .map(|(_, _, len)| len)
        .sum();
    assert!(
        body_before > 100 * SEGMENT,
        "only {body_before} bytes of the other backlog left beside it"
    );
}

/// A port no rank names sits between the two: it holds the worse one and waits for the better.
#[test]
fn an_unranked_port_ranks_between() {
    let start = Instant::now();
    let mut pacer = ranked();
    backlog(&mut pacer, BODY, 200, start);
    backlog(&mut pacer, PLAIN, 200, start);
    backlog(&mut pacer, CHAT, 200, start);
    let left = run(&mut pacer, start, Duration::from_secs(40));
    let done = |port: u16| {
        left.iter()
            .filter(|(_, to, len)| *to == port && *len > 0)
            .map(|(at, _, _)| *at)
            .max()
            .unwrap()
    };
    assert!(
        done(CHAT) < done(PLAIN) && done(PLAIN) < done(BODY),
        "{:?} {:?} {:?}",
        done(CHAT),
        done(PLAIN),
        done(BODY)
    );
    for port in [CHAT, PLAIN, BODY] {
        assert_eq!(bytes(&left, port), 200 * SEGMENT);
    }
}

/// What a held connection owes the peer still leaves: the ACK of the peer's data does not
/// wait for the better rank's backlog.
#[test]
fn a_held_connections_ack_still_leaves() {
    let start = Instant::now();
    let mut pacer = ranked();
    backlog(&mut pacer, BODY, 100, start);
    backlog(&mut pacer, CHAT, 400, start);
    let _ = run(&mut pacer, start, Duration::from_millis(40));
    let now = start + Duration::from_millis(40);
    // The peer's data on the held connection arrives; the stack acknowledges it.
    pacer.push(tcp(40_000 + BODY % 100, BODY, 1 + 100 * SEGMENT, Some(7001), 0), now);
    let mut found = false;
    for step in 0..20 {
        let at = now + Duration::from_millis(step);
        while let Ok(Some(packet)) = pacer.pop(at) {
            let sent = segment(&packet).unwrap();
            found |= sent.destination.1 == BODY && sent.ack == Some(7001);
        }
    }
    assert!(found, "the ACK waited behind the better rank's backlog");
}

/// A short queue is interactive whatever its rank: a few packets on the worse stream do not
/// wait for the better one's backlog.
#[test]
fn a_few_packets_on_a_worse_rank_do_not_wait() {
    let start = Instant::now();
    let mut pacer = ranked();
    backlog(&mut pacer, CHAT, 400, start);
    backlog(&mut pacer, BODY, 2, start);
    let left = run(&mut pacer, start, Duration::from_millis(30));
    assert_eq!(bytes(&left, BODY), 2 * SEGMENT);
}

/// The chunk bound: a better rank's data never waits behind a worse rank's. When it arrives
/// while the worse rank pours it is the next data to leave, and from then until it is all
/// gone no packet of the worse rank leaves at a moment one of the better rank could.
#[test]
fn a_better_ranks_data_never_waits_behind_a_worse_ranks() {
    let start = Instant::now();
    let mut pacer = ranked();
    backlog(&mut pacer, BODY, 4000, start);
    // The worse rank alone for a while: it pours.
    let alone = run(&mut pacer, start, Duration::from_secs(2));
    assert!(bytes(&alone, BODY) > 50 * SEGMENT, "alone, the worse rank has the path");
    let mut acks: Vec<(Instant, Vec<u8>)> = Vec::new();
    for round in 0..20u32 {
        let begun = start + Duration::from_secs(2) + Duration::from_millis(u64::from(round) * 400);
        // Six packets: more than a short queue, so only its rank puts it first.
        for index in 0..6 {
            let seq = 1 + (round * 6 + index) * SEGMENT;
            pacer.push(tcp(40_000 + CHAT % 100, CHAT, seq, Some(1), SEGMENT as usize), begun);
        }
        let (mut chat_left, mut body_left, mut first) = (0, 0, None);
        let mut now = begun;
        while now < begun + Duration::from_millis(400) {
            acks.retain(|(at, ack)| {
                let due = *at <= now;
                if due {
                    pacer.received(ack, now);
                }
                !due
            });
            // Whether a packet of the better rank could leave at this moment.
            let ready = pacer.connections.iter().any(|(flow, chat)| {
                flow.3 == CHAT && !chat.queue.is_empty() && chat.next_free <= now
            });
            match pacer.pop(now) {
                Ok(Some(packet)) => {
                    let sent = segment(&packet).unwrap();
                    if sent.len == 0 {
                        continue;
                    }
                    first.get_or_insert(sent.destination.1);
                    if sent.destination.1 == CHAT {
                        chat_left += 1;
                    } else {
                        assert!(
                            !ready,
                            "round {round}: the worse rank left ahead of a ready better one"
                        );
                        body_left += 1;
                    }
                    let ack = tcp(
                        sent.destination.1,
                        sent.source.1,
                        1,
                        Some(sent.seq.wrapping_add(sent.len)),
                        0,
                    );
                    acks.push((now + Duration::from_millis(20), ack));
                }
                Ok(None) | Err(_) => now += Duration::from_millis(1),
            }
        }
        assert_eq!(
            first,
            Some(CHAT),
            "round {round}: the better rank's data was not the next to leave"
        );
        assert_eq!(chat_left, 6, "round {round}");
        assert!(body_left > 0, "round {round}: the worse rank did not go on afterwards");
    }
}

/// Order inside a connection is kept whatever its rank does to it: held, let through one
/// packet at a time by the starve rule, then released.
#[test]
fn order_inside_each_connection_is_kept() {
    let start = Instant::now();
    let mut pacer = ranked();
    backlog(&mut pacer, BODY, 300, start);
    backlog(&mut pacer, PLAIN, 300, start);
    backlog(&mut pacer, CHAT, 300, start);
    let mut next = std::collections::HashMap::new();
    let mut now = start;
    let mut acks: Vec<(Instant, Vec<u8>)> = Vec::new();
    let mut left = 0;
    while left < 900 && now < start + Duration::from_secs(60) {
        acks.retain(|(at, ack)| {
            let due = *at <= now;
            if due {
                pacer.received(ack, now);
            }
            !due
        });
        match pacer.pop(now) {
            Ok(Some(packet)) => {
                let sent = segment(&packet).unwrap();
                if sent.len == 0 {
                    continue;
                }
                let expected = next.entry(sent.destination.1).or_insert(1u32);
                assert_eq!(sent.seq, *expected, "port {} out of order", sent.destination.1);
                *expected = sent.seq + sent.len;
                left += 1;
                let ack = tcp(sent.destination.1, sent.source.1, 1, Some(sent.seq + sent.len), 0);
                acks.push((now + Duration::from_millis(20), ack));
            }
            Ok(None) | Err(_) => now += Duration::from_millis(1),
        }
    }
    assert_eq!(left, 900, "every segment left");
}

/// The starve bound for every held rank at once: with the best rank never done, each worse
/// one still sends a packet in every window of twice [`STARVE_AFTER`].
#[test]
fn every_held_rank_sends_within_the_starve_bound() {
    let start = Instant::now();
    let mut pacer = ranked();
    backlog(&mut pacer, BODY, 400, start);
    backlog(&mut pacer, PLAIN, 400, start);
    backlog(&mut pacer, CHAT, 3000, start);
    let left = run(&mut pacer, start, Duration::from_secs(4));
    assert!(bytes(&left, CHAT) < 3000 * SEGMENT, "the best rank still has a backlog at the end");
    for port in [PLAIN, BODY] {
        let times: Vec<Duration> = left
            .iter()
            .filter(|(_, to, len)| *to == port && *len > 0)
            .map(|(at, _, _)| *at)
            .collect();
        assert!(times.len() >= 8, "port {port}: {} packets in 4 s", times.len());
        // Past the first packets (a short queue is not held), never a gap over the bound.
        for pair in times.windows(2).skip(6) {
            assert!(
                pair[1] - pair[0] <= 2 * STARVE_AFTER,
                "port {port}: starved {:?}",
                pair[1] - pair[0]
            );
        }
        let last = times.last().copied().unwrap();
        assert!(
            Duration::from_secs(4) - last <= 2 * STARVE_AFTER,
            "port {port}: silent since {last:?}"
        );
    }
}

/// A port named again takes its new rank, for the connections open now too.
#[test]
fn a_port_ranked_again_takes_the_new_rank() {
    let start = Instant::now();
    let mut pacer = ranked();
    backlog(&mut pacer, BODY, 200, start);
    backlog(&mut pacer, CHAT, 200, start);
    // An ephemeral port's rank, as the phone link ranks its input stream: best of all.
    pacer.set_port_rank(40_000 + BODY % 100, 10);
    let left = run(&mut pacer, start, Duration::from_secs(30));
    let done = |port: u16| {
        left.iter()
            .filter(|(_, to, len)| *to == port && *len > 0)
            .map(|(at, _, _)| *at)
            .max()
            .unwrap()
    };
    assert!(done(BODY) < done(CHAT), "{:?} {:?}", done(BODY), done(CHAT));
}
