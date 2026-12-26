//! What a hostile or broken daemon sends. The real daemon is in `tests/daemon_interop.rs`.

use super::*;
use cmux_remote_protocol::MUX_LINE_MAGIC;

fn frame(lane: Lane, sequence: u64, acknowledgement: u64) -> WireFrame {
    WireFrame {
        session: SessionId([3; 16]),
        generation: 0,
        lane,
        flags: FrameFlags::RELIABLE,
        sequence,
        acknowledgement,
        stream: 1,
        payload: Vec::new(),
    }
}

fn packet(message: u64, part: u32, parts: u32, payload: &[u8]) -> Vec<u8> {
    [
        &MUX_LINE_MAGIC[..],
        &message.to_be_bytes(),
        &part.to_be_bytes(),
        &parts.to_be_bytes(),
        payload,
    ]
    .concat()
}

fn opened_control() -> ControlStream {
    let mut stream = ControlStream::new(1);
    let opened =
        serde_json::to_vec(&ServiceControl::Opened { service: Service::MuxControl }).unwrap();
    for lane in [Lane::Interactive, Lane::Control, Lane::Bulk] {
        stream.receive(&WireFrame { payload: opened.clone(), ..frame(lane, 1, 0) }).unwrap();
    }
    assert_eq!(stream.phase(), &Phase::Open);
    stream
}

#[test]
fn each_lane_counts_its_own_frames_from_one() {
    let mut lanes = Lanes::default();
    for lane in [Lane::Bulk, Lane::Interactive, Lane::Interactive] {
        lanes.queue(lane, 1, FrameFlags::empty(), b"x".to_vec()).unwrap();
    }
    let sent = std::iter::from_fn(|| lanes.next(SessionId([3; 16]), 0))
        .map(|frame| (frame.lane, frame.sequence))
        .collect::<Vec<_>>();
    assert_eq!(sent, [(Lane::Interactive, 1), (Lane::Interactive, 2), (Lane::Bulk, 1)]);
}

#[test]
fn a_full_window_waits_for_the_daemon_and_a_full_queue_refuses() {
    let mut lanes = Lanes::default();
    let session = SessionId([3; 16]);
    for _ in 0..2_000 {
        lanes.queue(Lane::Interactive, 1, FrameFlags::empty(), b"x".to_vec()).unwrap();
    }
    assert_eq!(std::iter::from_fn(|| lanes.next(session, 0)).count(), 1_024);
    let ack = WireFrame { flags: FrameFlags::ACK_ONLY, ..frame(Lane::Interactive, 0, 1_000) };
    assert!(!lanes.admit(&ack).unwrap());
    assert_eq!(std::iter::from_fn(|| lanes.next(session, 0)).count(), 976);
    let mib = vec![0; 1024 * 1024];
    let refused = (0..64)
        .find_map(|_| lanes.queue(Lane::Interactive, 1, FrameFlags::empty(), mib.clone()).err());
    assert!(matches!(refused, Some(RemoteWebError::Backpressure)));
}

#[test]
fn a_gap_a_zero_and_a_false_acknowledgement_end_the_session() {
    for bad in [frame(Lane::Control, 2, 0), frame(Lane::Control, 0, 0), frame(Lane::Control, 1, 1)]
    {
        assert!(Lanes::default().admit(&bad).is_err(), "{bad:?}");
    }
    let mut lanes = Lanes::default();
    assert!(lanes.admit(&frame(Lane::Control, 1, 0)).unwrap());
    assert!(!lanes.admit(&frame(Lane::Control, 1, 0)).unwrap(), "a repeat is not read twice");
    let ack = lanes.next(SessionId([3; 16]), 0).unwrap();
    assert!(ack.flags.contains(FrameFlags::ACK_ONLY));
    assert_eq!((ack.lane, ack.acknowledgement), (Lane::Control, 1));
}

#[test]
fn packets_that_lie_about_their_size_are_refused() {
    for bad in [
        b"CMXL".to_vec(),
        packet(1, 0, 0, b"x"),
        packet(1, 1, 1, b"x"),
        packet(1, 0, u32::MAX, b"x"),
        [b"CMXZ", &packet(1, 0, 1, b"x")[4..]].concat(),
    ] {
        let sent = WireFrame { payload: bad.clone(), ..frame(Lane::Control, 2, 0) };
        assert!(opened_control().receive(&sent).is_err(), "{bad:?}");
    }
    let mut stream = opened_control();
    let mut part = |lane, payload| stream.receive(&WireFrame { payload, ..frame(lane, 2, 0) });
    part(Lane::Control, packet(1, 0, 2, b"a")).unwrap();
    assert!(part(Lane::Control, packet(1, 0, 2, b"a")).is_err(), "a part comes once");
    assert!(part(Lane::Bulk, packet(1, 1, 2, b"a")).is_err(), "a line keeps its lane");
    let flood = (2..1_000).find_map(|id| part(Lane::Control, packet(id, 0, 2, b"a")).err());
    assert!(flood.is_some(), "unfinished lines are bounded");
}

#[test]
fn a_refused_open_says_why_and_takes_no_more_lines() {
    let mut stream = ControlStream::new(1);
    let refusal = serde_json::to_vec(&ServiceControl::Rejected {
        code: "permission-denied".into(),
        message: "not yours".into(),
    })
    .unwrap();
    stream.send(b"{}").unwrap();
    let out =
        stream.receive(&WireFrame { payload: refusal, ..frame(Lane::Interactive, 1, 0) }).unwrap();
    assert!(out.is_empty());
    assert_eq!(stream.phase(), &Phase::Closed("permission-denied: not yours".into()));
    assert!(matches!(stream.send(b"{}"), Err(RemoteWebError::StreamClosed(_))));
}

#[test]
fn a_message_cannot_smuggle_a_second_line() {
    let mut control = opened_control();
    assert!(control.send(b"{}\n{}").is_err());
    assert_eq!(control.send(b"{}\n").unwrap().len(), 1);
    assert!(AcpmuxStream::new(1).send(b"{}\n{}").is_err());
}
