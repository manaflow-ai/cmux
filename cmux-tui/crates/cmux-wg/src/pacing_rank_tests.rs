//! Ranks between bulk connections ([`Pacer::set_port_rank`]).
//!
//! No segment is acknowledged here, so nothing is paced or held by a delay window: what
//! leaves, and in which order, is the ranks' doing alone. A test that needs time passing pops
//! one packet a millisecond (a path of about 1.2 MB/s).

use std::time::Duration;

use tokio::time::Instant;

use super::{LINGER, Pacer, Priority, STARVE_AFTER, segment};

const SEGMENT: u32 = 1200;
/// The ports of a better and a worse stream, and one no rank names.
const CHAT: u16 = 7430;
const BODY: u16 = 7431;
const PLAIN: u16 = 7420;
/// The list's stream: a strict rank after the open chat's, which leaves it the guard's share.
const LIST: u16 = 7432;
/// A stream given the input rank where a test needs one.
const INPUT: u16 = 7433;

fn local(port: u16) -> u16 {
    40_000 + port % 100
}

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

/// The link's ranks with the transfers' share off: the order between ranks alone, which is
/// what most tests here are about. [`shared`] has the share the link runs with.
fn ranked() -> Pacer {
    let mut pacer = shared();
    pacer.set_transfer_share(0);
    pacer
}

/// The link's ranks as it runs them: the weighted ranks keep their share under the strict ones.
fn shared() -> Pacer {
    let mut pacer = Pacer::default();
    pacer.set_port_rank(CHAT, 40);
    pacer.set_port_rank(BODY, 200);
    pacer.set_port_rank(LIST, 50);
    pacer
}

/// One packet leaves each millisecond for `ms` milliseconds while the stream to `busy` always
/// has twenty packets waiting: how many data packets each port sent.
fn pour(pacer: &mut Pacer, busy: u16, ms: u64) -> std::collections::HashMap<u16, u64> {
    let start = Instant::now();
    let mut sent = std::collections::HashMap::new();
    let mut next = 0;
    for at in 0..ms {
        let now = start + Duration::from_millis(at);
        let more = if at == 0 { 21 } else { 1 };
        push(pacer, busy, next, next + more, now);
        next += more;
        let (port, _) = pop_data(pacer, now).expect("something leaves each millisecond");
        *sent.entry(port).or_default() += 1;
    }
    sent
}

fn of(sent: &std::collections::HashMap<u16, u64>, port: u16) -> u64 {
    sent.get(&port).copied().unwrap_or(0)
}

/// Media and files are weighted, not strictly last (Aziz, 2026-12-14): under an open chat that
/// never stops sending, a transfer keeps about a twentieth of the bytes for ten seconds. With
/// the starve rule alone it had 40 packets of 10,000 (one each [`STARVE_AFTER`]).
#[test]
fn a_transfer_under_a_saturated_open_chat_keeps_a_twentieth() {
    let mut pacer = shared();
    push(&mut pacer, BODY, 0, 2000, Instant::now());
    let sent = pour(&mut pacer, CHAT, 10_000);
    let body = of(&sent, BODY);
    assert!((450..=550).contains(&body), "the transfer sent {body} of 10000 packets: {sent:?}");
    assert_eq!(of(&sent, CHAT) + body, 10_000);
}

/// Two weighted streams under the open chat split the share by weight: the unranked one two
/// packets for each of the transfer's, a twentieth between them.
#[test]
fn weighted_ranks_split_the_share_under_a_strict_rank_by_weight() {
    let mut pacer = shared();
    let start = Instant::now();
    push(&mut pacer, BODY, 0, 1000, start);
    push(&mut pacer, PLAIN, 0, 1000, start);
    let sent = pour(&mut pacer, CHAT, 10_000);
    let (body, plain) = (of(&sent, BODY), of(&sent, PLAIN));
    assert!((450..=550).contains(&(body + plain)), "{sent:?}");
    assert!((body * 17..=body * 23).contains(&(plain * 10)), "{sent:?}");
}

/// The list's floor is of the whole link (Aziz, 2026-12-14: at least 20 % under a busy tab on
/// screen): with a transfer waiting too, its share comes out of the open chat's part, not the
/// list's. Chat, list and transfer all busy split 75 / 20 / 5. Shares are banked in whole
/// packets, so a count may be one packet short of its share at any moment.
#[test]
fn with_a_transfer_active_the_list_still_keeps_a_fifth_of_the_link() {
    let mut pacer = shared();
    let start = Instant::now();
    push(&mut pacer, LIST, 0, 2500, start);
    push(&mut pacer, BODY, 0, 1000, start);
    let sent = pour(&mut pacer, CHAT, 10_000);
    let (list, body, chat) = (of(&sent, LIST), of(&sent, BODY), of(&sent, CHAT));
    assert_eq!(list + body + chat, 10_000);
    assert!(list + 1 >= 2000, "the list sent {list} of 10000, under a fifth: {sent:?}");
    assert!(list <= 2040, "the list sent {list} of 10000: {sent:?}");
    assert!((495..=520).contains(&body), "the transfer sent {body} of 10000: {sent:?}");
    assert!((7440..=7510).contains(&chat), "the open chat sent {chat} of 10000: {sent:?}");
}

/// Keys are first outright: while the input rank has a backlog the weighted ranks get the
/// starve rule's packet and no share.
#[test]
fn under_the_input_rank_a_transfer_has_the_starve_rule_alone() {
    let mut pacer = shared();
    pacer.set_port_rank(INPUT, 25);
    push(&mut pacer, BODY, 0, 1000, Instant::now());
    let sent = pour(&mut pacer, INPUT, 4000);
    let window = u64::try_from(STARVE_AFTER.as_millis()).unwrap();
    let body = of(&sent, BODY);
    assert!((4000 / window - 1..=4000 / window + 1).contains(&body), "{sent:?}");
}

/// With the share off a transfer under the open chat has the starve rule alone, as before.
#[test]
fn with_the_share_off_a_transfer_has_the_starve_rule_alone() {
    let mut pacer = ranked();
    push(&mut pacer, BODY, 0, 1000, Instant::now());
    let sent = pour(&mut pacer, CHAT, 4000);
    let window = u64::try_from(STARVE_AFTER.as_millis()).unwrap();
    let body = of(&sent, BODY);
    assert!((4000 / window - 1..=4000 / window + 1).contains(&body), "{sent:?}");
}

/// Queue data segments number `from` up to `to` (not included) of the stream to `port`.
fn push(pacer: &mut Pacer, port: u16, from: u32, to: u32, now: Instant) {
    for index in from..to {
        pacer.push(tcp(local(port), port, 1 + index * SEGMENT, Some(1), SEGMENT as usize), now);
    }
}

/// The next data segment that may leave at `now`, as (remote port, sequence number). Pure
/// ACKs on the way are let through.
fn pop_data(pacer: &mut Pacer, now: Instant) -> Option<(u16, u32)> {
    loop {
        let packet = pacer.pop(now).ok().flatten()?;
        let sent = segment(&packet).unwrap();
        if sent.len > 0 {
            return Some((sent.destination.1, sent.seq));
        }
    }
}

/// The ports of every data segment that may leave at `now`, in order.
fn drain(pacer: &mut Pacer, now: Instant) -> Vec<u16> {
    std::iter::from_fn(|| pop_data(pacer, now)).map(|(port, _)| port).collect()
}

fn last_of(order: &[u16], port: u16) -> usize {
    order.iter().rposition(|left| *left == port).unwrap()
}

fn first_of(order: &[u16], port: u16) -> usize {
    order.iter().position(|left| *left == port).unwrap()
}

/// Strict between ranks: with both backlogs queued, all of the better rank's leaves before
/// any of the worse rank's, though the worse one queued first and is shorter.
#[test]
fn a_better_ranks_backlog_leaves_before_a_worse_ranks() {
    let now = Instant::now();
    let mut pacer = ranked();
    push(&mut pacer, BODY, 0, 10, now);
    push(&mut pacer, CHAT, 0, 30, now);
    let order = drain(&mut pacer, now);
    assert_eq!(order.len(), 40, "everything left");
    assert!(last_of(&order, CHAT) < first_of(&order, BODY), "{order:?}");
}

/// The control: without ranks the shorter queue goes first, so the same backlogs leave the
/// other way round.
#[test]
fn without_ranks_the_shorter_queue_goes_first() {
    let now = Instant::now();
    let mut pacer = Pacer::default();
    push(&mut pacer, BODY, 0, 10, now);
    push(&mut pacer, CHAT, 0, 30, now);
    let order = drain(&mut pacer, now);
    assert_eq!(order.len(), 40, "everything left");
    assert!(last_of(&order, BODY) < first_of(&order, CHAT), "{order:?}");
}

/// A port no rank names sits between the two: it waits for the strict rank, and then
/// shares with the worse one by weight (6 to 3), neither waiting for the other to be done.
#[test]
fn an_unranked_port_waits_for_a_strict_rank_and_shares_with_a_worse_one() {
    let now = Instant::now();
    let mut pacer = ranked();
    push(&mut pacer, BODY, 0, 300, now);
    push(&mut pacer, PLAIN, 0, 300, now);
    push(&mut pacer, CHAT, 0, 20, now);
    let order = drain(&mut pacer, now);
    assert_eq!(order.len(), 620, "everything left");
    let chat_done = last_of(&order, CHAT);
    assert!(chat_done < first_of(&order, PLAIN) && chat_done < first_of(&order, BODY), "{order:?}");
    // While both have a backlog: two of the unranked for one of the worse.
    let both = &order[chat_done + 1..chat_done + 1 + 300];
    let plain = both.iter().filter(|port| **port == PLAIN).count();
    assert!((190..=210).contains(&plain), "{plain} of 300 were the unranked stream's");
}

/// The open chat's rank (40) and the list's (50) are strict over the weighted ranks: the
/// backlog of each leaves before any new data of the unranked stream or the body stream.
#[test]
fn the_open_chats_and_the_lists_ranks_are_strict_over_the_weighted_ranks() {
    let now = Instant::now();
    let mut pacer = ranked();
    push(&mut pacer, BODY, 0, 300, now);
    push(&mut pacer, PLAIN, 0, 300, now);
    push(&mut pacer, LIST, 0, 100, now);
    push(&mut pacer, CHAT, 0, 200, now);
    let order = drain(&mut pacer, now);
    assert_eq!(order.len(), 900, "everything left");
    let (list_done, chat_done) = (last_of(&order, CHAT), last_of(&order, LIST));
    assert!(list_done < first_of(&order, PLAIN) && list_done < first_of(&order, BODY), "{order:?}");
    assert!(chat_done < first_of(&order, PLAIN) && chat_done < first_of(&order, BODY), "{order:?}");
}

/// The tab on screen is first, and the list keeps a floor under it: while the open chat's
/// backlog holds the list's, the list still sends one packet in five, spread out, so a chat
/// that streams for minutes slows a full read of the list and never stops it. The weighted
/// ranks get none of it, and the input rank (25) leaves the chat none.
#[test]
fn a_list_the_open_chat_holds_keeps_a_fifth() {
    let now = Instant::now();
    let mut pacer = ranked();
    push(&mut pacer, PLAIN, 0, 300, now);
    push(&mut pacer, LIST, 0, 300, now);
    push(&mut pacer, CHAT, 0, 400, now);
    let order: Vec<u16> = (0..400).map(|_| pop_data(&mut pacer, now).unwrap().0).collect();
    let chat = order.iter().filter(|port| **port == LIST).count();
    assert!((76..=84).contains(&chat), "{chat} of 400 were the list's");
    assert!(
        order.iter().all(|port| *port != PLAIN),
        "the unranked stream sent under the open chat"
    );
    let longest = order.split(|port| *port == LIST).map(<[u16]>::len).max().unwrap();
    assert!(longest <= 8, "{longest} chat packets in a row");

    // A list that had no backlog banked nothing: it does not start with a burst.
    let mut pacer = ranked();
    push(&mut pacer, CHAT, 0, 400, now);
    for _ in 0..200 {
        assert_eq!(pop_data(&mut pacer, now).unwrap().0, CHAT);
    }
    push(&mut pacer, LIST, 0, 300, now);
    let order: Vec<u16> = (0..10).map(|_| pop_data(&mut pacer, now).unwrap().0).collect();
    assert!(order.iter().filter(|port| **port == LIST).count() <= 3, "{order:?}");

    // The input rank is absolute: nothing of the chat's leaves under it.
    let mut pacer = ranked();
    pacer.set_port_rank(INPUT, 25);
    push(&mut pacer, LIST, 0, 100, now);
    push(&mut pacer, INPUT, 0, 100, now);
    let order = drain(&mut pacer, now);
    assert!(last_of(&order, INPUT) < first_of(&order, LIST), "{order:?}");
}

/// The list's floor is one number ([`Pacer::set_guard_share`]). At 0 the tab on screen is
/// strictly first: nothing of the list's leaves while the open chat has a backlog. At 50
/// they alternate, and it goes no higher.
#[test]
fn the_lists_floor_is_tunable_and_zero_is_the_open_chat_alone() {
    let now = Instant::now();
    let list_of = |share: u64| {
        let mut pacer = ranked();
        pacer.set_guard_share(share);
        push(&mut pacer, LIST, 0, 300, now);
        push(&mut pacer, CHAT, 0, 400, now);
        let order: Vec<u16> = (0..400).map(|_| pop_data(&mut pacer, now).unwrap().0).collect();
        order.iter().filter(|port| **port == LIST).count()
    };
    assert_eq!(list_of(0), 0, "the list sent under the open chat with the floor at 0");
    let fifth = list_of(20);
    assert!((76..=84).contains(&fifth), "{fifth} of 400 at 20 %");
    let tenth = list_of(10);
    assert!((36..=44).contains(&tenth), "{tenth} of 400 at 10 %");
    let half = list_of(50);
    assert!((196..=204).contains(&half), "{half} of 400 at 50 %");
    assert_eq!(list_of(90), half, "past a half the open chat would not be first");
}

/// With no tab on screen nothing but the input rank is ahead of the list: its backlog
/// leaves before any new data of the unranked stream (the other chats, the list's deltas)
/// and of the body stream, whole.
#[test]
fn with_no_open_chat_the_list_is_first() {
    let now = Instant::now();
    let mut pacer = ranked();
    push(&mut pacer, BODY, 0, 300, now);
    push(&mut pacer, PLAIN, 0, 300, now);
    push(&mut pacer, LIST, 0, 300, now);
    let order: Vec<u16> = (0..300).map(|_| pop_data(&mut pacer, now).unwrap().0).collect();
    assert!(order.iter().all(|port| *port == LIST), "something left ahead of the list");
}

/// The ranks past the strict ones share by weight while each has a backlog: 6 to 3 for
/// ranks 100 and 200, whichever queued first and however long each queue is, once the
/// list's backlog is gone.
#[test]
fn weighted_ranks_share_by_weight() {
    let now = Instant::now();
    let mut pacer = ranked();
    push(&mut pacer, BODY, 0, 1500, now);
    push(&mut pacer, PLAIN, 0, 1000, now);
    push(&mut pacer, LIST, 0, 100, now);
    let order: Vec<u16> =
        (0..1000).filter_map(|_| pop_data(&mut pacer, now)).map(|(port, _)| port).collect();
    assert_eq!(order.len(), 1000);
    assert!(
        order.iter().take(100).all(|port| *port == LIST),
        "the list first: {:?}",
        &order[..110]
    );
    let shared = &order[100..];
    let count = |port: u16| shared.iter().filter(|left| **left == port).count();
    assert!((585..=615).contains(&count(PLAIN)), "unranked {}", count(PLAIN));
    assert!((285..=315).contains(&count(BODY)), "body {}", count(BODY));
    // Evenly, not in runs: in any 100 packets in a row the worse stream has its share.
    for window in shared.windows(100).step_by(50) {
        let body = window.iter().filter(|left| **left == BODY).count();
        assert!((26..=40).contains(&body), "{body} of 100 were the body stream's");
    }
}

/// A stream that had nothing to send banks no credit: when its backlog comes it gets its
/// share from then on, not the bytes it did not send before.
#[test]
fn a_weighted_rank_that_was_idle_banks_no_credit() {
    let now = Instant::now();
    let mut pacer = ranked();
    push(&mut pacer, PLAIN, 0, 2000, now);
    for _ in 0..900 {
        assert_eq!(pop_data(&mut pacer, now).map(|(port, _)| port), Some(PLAIN));
    }
    push(&mut pacer, BODY, 0, 600, now);
    let order: Vec<u16> =
        (0..300).filter_map(|_| pop_data(&mut pacer, now)).map(|(port, _)| port).collect();
    let body = order.iter().filter(|left| **left == BODY).count();
    assert!((90..=112).contains(&body), "{body} of 300 were the late stream's");
}

/// A port named again takes its new rank, for the connections open now too (the phone link
/// ranks its input stream by the port its connection got).
#[test]
fn a_port_ranked_again_takes_the_new_rank() {
    let now = Instant::now();
    let mut pacer = ranked();
    push(&mut pacer, BODY, 0, 20, now);
    push(&mut pacer, CHAT, 0, 20, now);
    pacer.set_port_rank(local(BODY), 10);
    let order = drain(&mut pacer, now);
    assert_eq!(order.len(), 40, "everything left");
    assert!(last_of(&order, BODY) < first_of(&order, CHAT), "{order:?}");
}

/// The starve bound: with the best rank's backlog never done, every held rank still sends
/// one data packet each [`STARVE_AFTER`], and no more than that.
#[test]
fn every_held_rank_sends_one_packet_each_starve_window_and_no_more() {
    let start = Instant::now();
    let mut pacer = ranked();
    push(&mut pacer, BODY, 0, 100, start);
    push(&mut pacer, PLAIN, 0, 100, start);
    let mut chat = 0;
    let mut times: std::collections::HashMap<u16, Vec<u64>> = std::collections::HashMap::new();
    for ms in 0..4000u64 {
        let now = start + Duration::from_millis(ms);
        // The best rank always has twenty packets waiting.
        push(&mut pacer, CHAT, chat, chat + 1, now);
        chat += 1;
        if ms == 0 {
            push(&mut pacer, CHAT, chat, chat + 20, now);
            chat += 20;
        }
        let (port, _) = pop_data(&mut pacer, now).expect("something leaves each millisecond");
        times.entry(port).or_default().push(ms);
    }
    let window = u64::try_from(STARVE_AFTER.as_millis()).unwrap();
    for port in [PLAIN, BODY] {
        let times = times.get(&port).unwrap_or_else(|| panic!("port {port} was starved"));
        // 4 s of windows, less the first (a connection is not starved when it is new).
        let expected = 4000 / window - 1;
        assert!(
            (expected..=expected + 1).contains(&(times.len() as u64)),
            "port {port}: {} packets, expected {expected}: {times:?}",
            times.len()
        );
        for pair in times.windows(2) {
            let gap = pair[1] - pair[0];
            // One or two milliseconds over: the other held rank's packet may be in front.
            assert!(
                (window..=window + 2).contains(&gap),
                "port {port}: a gap of {gap} ms: {times:?}"
            );
        }
    }
    let chat_left = times.get(&CHAT).map_or(0, Vec::len);
    assert!(chat_left >= 3960, "the best rank lost {} of 4000 turns", 4000 - chat_left);
}

/// The chunk bound: a better rank's data that arrives while a worse rank pours is the next
/// data to leave, all of it, and then the worse rank goes on.
#[test]
fn a_better_ranks_data_is_the_next_to_leave_while_a_worse_rank_pours() {
    let start = Instant::now();
    let mut pacer = ranked();
    push(&mut pacer, BODY, 0, 2000, start);
    let mut chat = 0;
    let mut ms = 0u64;
    let pop = |pacer: &mut Pacer, ms: &mut u64| {
        let left = pop_data(pacer, start + Duration::from_millis(*ms));
        *ms += 1;
        left.map(|(port, _)| port)
    };
    for round in 0..30 {
        // The worse rank alone: it has the path.
        for _ in 0..37 {
            assert_eq!(
                pop(&mut pacer, &mut ms),
                Some(BODY),
                "round {round}: alone, the worse rank sends"
            );
        }
        // Six packets: more than a short queue, so only its rank puts it first.
        push(&mut pacer, CHAT, chat, chat + 6, start + Duration::from_millis(ms));
        chat += 6;
        for packet in 0..6 {
            assert_eq!(
                pop(&mut pacer, &mut ms),
                Some(CHAT),
                "round {round}: packet {packet} waited"
            );
        }
    }
}

/// Order inside a connection is kept whatever its rank does to it: held, let through one
/// packet at a time by the starve rule, then released.
#[test]
fn order_inside_each_connection_is_kept() {
    let start = Instant::now();
    let mut pacer = ranked();
    push(&mut pacer, BODY, 0, 300, start);
    push(&mut pacer, PLAIN, 0, 300, start);
    push(&mut pacer, CHAT, 0, 300, start);
    let mut next = std::collections::HashMap::new();
    let mut left = 0;
    // Two packets a millisecond for the first 400 ms (the starve rule lets held ranks through
    // meanwhile), then whatever is left.
    for ms in 0..2000u64 {
        let now = start + Duration::from_millis(ms);
        for _ in 0..(if ms < 400 { 1 } else { 5 }) {
            let Some((port, seq)) = pop_data(&mut pacer, now) else { break };
            let expected = next.entry(port).or_insert(1u32);
            assert_eq!(seq, *expected, "port {port} out of order");
            *expected = seq + SEGMENT;
            left += 1;
        }
    }
    assert_eq!(left, 900, "every segment left");
}

/// What a held connection owes the peer still leaves: the ACK of the peer's data does not
/// wait for the better rank's backlog.
#[test]
fn a_held_connections_ack_still_leaves() {
    let now = Instant::now();
    let mut pacer = ranked();
    push(&mut pacer, BODY, 0, 100, now);
    push(&mut pacer, CHAT, 0, 400, now);
    for _ in 0..40 {
        assert_eq!(pop_data(&mut pacer, now).map(|(port, _)| port), Some(CHAT));
    }
    // The peer's data on the held connection arrives; the stack acknowledges it.
    pacer.push(tcp(local(BODY), BODY, 1 + 100 * SEGMENT, Some(7001), 0), now);
    let mut found = false;
    for _ in 0..20 {
        let Ok(Some(packet)) = pacer.pop(now) else { break };
        let sent = segment(&packet).unwrap();
        assert!(sent.destination.1 != BODY || sent.len == 0, "held data left");
        found |= sent.destination.1 == BODY && sent.ack == Some(7001);
    }
    assert!(found, "the ACK waited behind the better rank's backlog");
}

/// A short queue is interactive whatever its rank: a few packets on the worse stream do not
/// wait for the better one's backlog.
#[test]
fn a_few_packets_on_a_worse_rank_do_not_wait() {
    let now = Instant::now();
    let mut pacer = ranked();
    push(&mut pacer, CHAT, 0, 400, now);
    push(&mut pacer, BODY, 0, 2, now);
    let first: Vec<u16> =
        (0..2).filter_map(|_| pop_data(&mut pacer, now)).map(|(port, _)| port).collect();
    assert_eq!(first, [BODY, BODY]);
}

/// The class the next packet that may leave at `now` leaves in, with its remote port.
fn pop_class(pacer: &mut Pacer, now: Instant) -> Option<(u16, Priority)> {
    let (packet, priority) = pacer.pop_classified(now).ok().flatten()?;
    Some((segment(&packet).unwrap().destination.1, priority))
}

/// Measured (pair run V9, 1.5 Mbit/s and 150 ms, 2026-12-14): an upload on the body stream ran
/// at 30 to 36 KB/s, half the main stream's rate, with twice the bytes on the path. That slow,
/// it has under [`super::MIN_FLIGHT`] unacknowledged and a short queue here, so the pacer let
/// it leave with the interactive connections, and each packet left in the input class: four
/// parities per four packets, a group closed at every pass. The parity filled the path the
/// upload needed to grow past the line, so it stayed under it. A stream ranked after the
/// unranked ones is a transfer by declaration: its few packets still do not wait (the test
/// above), and they leave in the bulk class, with bulk's repair.
#[test]
fn a_body_rank_sender_under_the_flight_floor_leaves_in_the_bulk_class() {
    let mut now = Instant::now();
    let mut pacer = ranked();
    // A steady trickle: three segments a round, each round acknowledged before the next.
    for round in 0..20 {
        push(&mut pacer, BODY, round * 3, round * 3 + 3, now);
        for _ in 0..3 {
            assert_eq!(pop_class(&mut pacer, now), Some((BODY, Priority::Bulk)), "round {round}");
            now += Duration::from_millis(40);
        }
        acknowledge(&mut pacer, BODY, round * 3 + 3, now);
    }
    assert_eq!(pop_class(&mut pacer, now), None);
}

/// The control: the same trickle on the open chat's stream, on the list's and on a stream no
/// rank names leaves in the interactive class, as before. Only a rank after the unranked ones
/// says "a transfer".
#[test]
fn a_trickle_on_any_other_rank_still_leaves_in_the_interactive_class() {
    for port in [CHAT, LIST, PLAIN, INPUT] {
        let mut now = Instant::now();
        let mut pacer = ranked();
        pacer.set_port_rank(INPUT, 25);
        for round in 0..5 {
            push(&mut pacer, port, round * 3, round * 3 + 3, now);
            for _ in 0..3 {
                assert_eq!(pop_class(&mut pacer, now), Some((port, Priority::Interactive)));
                now += Duration::from_millis(40);
            }
            acknowledge(&mut pacer, port, round * 3 + 3, now);
        }
    }
}

/// The peer's acknowledgement of the stream to `port`, up to data segment `upto` (not included).
fn acknowledge(pacer: &mut Pacer, port: u16, upto: u32, now: Instant) {
    let mut ack = tcp(port, local(port), 1, Some(1 + upto * SEGMENT), 0);
    ack[12..20].rotate_left(4); // The peer's: the addresses the other way round.
    pacer.received(&ack, now);
}

/// Queue the first window (ten segments) of the stream to `port`, with its handshake
/// acknowledged (so what left counts as unacknowledged), and let it leave.
fn first_window(pacer: &mut Pacer, port: u16, now: Instant) {
    push(pacer, port, 0, 10, now);
    acknowledge(pacer, port, 0, now);
    assert_eq!(drain(pacer, now), [port; 10]);
}

/// Measured (bench, a 2000 KB list with 8 background chats and no tab open): in the list's first
/// two seconds its window is small, so between two windows it has nothing queued here while it
/// waits for acknowledgements, and 144 KB of background left through those gaps. With no tab
/// open the full list read is first (Aziz, 2026-12-13): the gaps are the list's too.
#[test]
fn between_two_windows_the_list_still_holds_the_weighted_ranks() {
    let start = Instant::now();
    let mut pacer = ranked();
    first_window(&mut pacer, LIST, start);
    // The list's window is on the wire, unacknowledged; its next one is not queued yet.
    let gap = start + Duration::from_millis(50);
    push(&mut pacer, PLAIN, 0, 100, gap);
    push(&mut pacer, BODY, 0, 100, gap);
    assert_eq!(pop_data(&mut pacer, gap), None, "the background left in the list's gap");
    // Its next window comes: still first, and the hold starts over.
    push(&mut pacer, LIST, 10, 20, gap);
    assert_eq!(drain(&mut pacer, gap), [LIST; 10]);
    assert_eq!(pop_data(&mut pacer, gap + Duration::from_millis(100)), None);
}

/// The hold never freezes the background: each held stream still sends its one packet of the
/// starve rule, as it does under a list with a backlog.
#[test]
fn the_lists_gap_still_lets_the_starve_rules_packet_through() {
    let start = Instant::now();
    let mut pacer = ranked();
    first_window(&mut pacer, LIST, start);
    let later = start + Duration::from_millis(100);
    push(&mut pacer, PLAIN, 0, 100, later);
    assert_eq!(pop_data(&mut pacer, later), None, "held in the list's gap");
    assert_eq!(pop_data(&mut pacer, later + Duration::from_millis(10)), None);
    // The list keeps sending windows, so the hold goes on; the starve rule's packet still leaves.
    let next = later + STARVE_AFTER - Duration::from_millis(50);
    push(&mut pacer, LIST, 10, 20, next);
    assert_eq!(drain(&mut pacer, next), [LIST; 10]);
    assert_eq!(drain(&mut pacer, later + STARVE_AFTER), [PLAIN]);
}

/// The hold's bounds: once the peer acknowledged everything, or the list queued no window for
/// [`LINGER`], the weighted ranks go.
#[test]
fn the_lists_hold_ends_when_all_is_acknowledged_or_after_the_linger() {
    let start = Instant::now();
    let mut pacer = ranked();
    first_window(&mut pacer, LIST, start);
    let done = start + Duration::from_millis(300);
    push(&mut pacer, PLAIN, 0, 100, done);
    acknowledge(&mut pacer, LIST, 10, done);
    assert_eq!(
        pop_data(&mut pacer, done).map(|(port, _)| port),
        Some(PLAIN),
        "the list is done: nothing is held"
    );

    let mut pacer = ranked();
    first_window(&mut pacer, LIST, start);
    // A list that stalls (its peer says nothing) does not hold the rest past the linger.
    push(&mut pacer, PLAIN, 0, 100, start + LINGER);
    assert_eq!(drain(&mut pacer, start + LINGER).len(), 100);
}

/// The hold's other bound: only the list's rank lingers. A tab on screen sends as its program
/// writes: its gaps are idle time, and the list and the background use them.
#[test]
fn a_tab_on_screen_between_two_bursts_holds_nothing() {
    let start = Instant::now();
    for waiting in [LIST, PLAIN] {
        let mut pacer = ranked();
        first_window(&mut pacer, CHAT, start);
        let gap = start + Duration::from_millis(50);
        push(&mut pacer, waiting, 0, 100, gap);
        assert_eq!(pop_data(&mut pacer, gap).map(|(port, _)| port), Some(waiting));
    }
}

/// The repair log names the connection the delay window holds: its window, what it has on
/// the wire and what waits behind it. With nothing queued there is none.
#[test]
fn the_connection_held_by_its_window_is_named_with_its_window_and_flight() {
    let start = Instant::now();
    let mut pacer = ranked();
    assert_eq!(pacer.held_most(), None);
    first_window(&mut pacer, BODY, start);
    assert_eq!(pacer.held_most(), None, "all of it left: nothing is held");
    push(&mut pacer, BODY, 10, 110, start);
    while pop_data(&mut pacer, start).is_some() {}
    let (window, flight, queued) = pacer.held_most().expect("the window holds the rest");
    assert!(queued > 0, "{queued} segments wait");
    assert!(flight <= window, "{flight} bytes on the wire within a window of {window}");
    let waiting = u32::try_from(queued).unwrap() * SEGMENT;
    assert_eq!(flight + waiting, 110 * SEGMENT, "what left is on the wire, the rest waits");
}
