//! The media pump against a fake encoder and the viewer core the Mac client
//! links (cmux-rd-ffi): frames reach the viewer as complete frames, an idle
//! page costs nothing, damage coalesces onto the latest frame, recovery
//! encodes the held frame, and rb input arrives exactly once.

use std::cell::RefCell;
use std::rc::Rc;

use cmux_rd_core::flow::Rect;
use cmux_rd_engine::EngineConfig;
use cmux_rd_ffi::{Carrier, InputChannel, Session};
use cmux_rd_proto::{InputEvent as RdInput, flags};
use cmux_remote_browser::proto::InputEvent;
use cmux_remote_browser_host::pump::{
    DEFAULT_FPS, FrameEncoder, MAX_FPS, Pump, PumpOut, negotiate_fps,
};

/// What the fake shim saw: frame ids encoded and frame ids released.
#[derive(Default)]
struct Log {
    encoded: Vec<(u32, bool)>,
    released: Vec<u32>,
    fps_updates: Vec<u32>,
}

/// A captured frame; dropping it releases its lease.
struct Frame {
    id: u32,
    log: Rc<RefCell<Log>>,
}

impl Drop for Frame {
    fn drop(&mut self) {
        self.log.borrow_mut().released.push(self.id);
    }
}

struct Fake {
    log: Rc<RefCell<Log>>,
    kbps: u32,
    fail_next: bool,
}

impl FrameEncoder for Fake {
    type Frame = Frame;

    fn encode(
        &mut self,
        frame: &Frame,
        _damage: Rect,
        force_idr: bool,
        _pts_us: i64,
        out: &mut Vec<u8>,
    ) -> Result<bool, String> {
        out.clear();
        if std::mem::take(&mut self.fail_next) {
            return Err("fake failure".into());
        }
        let idr = force_idr || self.log.borrow().encoded.is_empty();
        self.log.borrow_mut().encoded.push((frame.id, idr));
        out.extend_from_slice(&[0, 0, 0, 1, if idr { 0x65 } else { 0x41 }]);
        out.extend(std::iter::repeat_n(u8::try_from(frame.id % 251).unwrap_or(0), 3000));
        Ok(idr)
    }

    fn set_kbps(&mut self, kbps: u32) {
        self.kbps = kbps;
    }

    fn kbps(&self) -> u32 {
        self.kbps
    }

    fn set_fps(&mut self, fps: u32) {
        self.log.borrow_mut().fps_updates.push(fps);
    }
}

const W: u32 = 640;
const H: u32 = 400;

struct Rig {
    pump: Pump<Fake>,
    viewer: Session,
    log: Rc<RefCell<Log>>,
    now: u64,
    /// Complete frames the viewer got: (frame number, keyframe, first payload byte).
    got: Vec<(u32, bool, u8)>,
    /// Complete frames of popup streams: (stream, keyframe, first payload byte).
    popup_got: Vec<(u16, bool, u8)>,
}

impl Rig {
    fn new() -> Self {
        let log = Rc::new(RefCell::new(Log::default()));
        let cfg = EngineConfig { width: W, height: H, max_fps: 60, ..EngineConfig::default() };
        let encoder = Fake { log: log.clone(), kbps: 4000, fail_next: false };
        Self {
            pump: Pump::new(cfg, encoder, 0),
            viewer: Session::new(Carrier::Datagram, 500_000, 50_000),
            log,
            now: 0,
            got: Vec::new(),
            popup_got: Vec::new(),
        }
    }

    fn frame(&self, id: u32) -> Frame {
        Frame { id, log: self.log.clone() }
    }

    fn advance(&mut self, us: u64) {
        self.now += us;
    }

    /// Delivers the pump's datagrams to the viewer and collects frames.
    fn deliver(&mut self, out: &PumpOut) {
        for d in &out.datagrams {
            self.viewer.push_datagram(d, self.now).expect("viewer accepts the datagram");
        }
        while let Some((stream, frame)) = self.viewer.pop_frame() {
            if stream != 0 {
                let first = frame.body.access_unit.get(5).copied().unwrap_or(0);
                self.popup_got.push((stream, frame.flags & flags::KEYFRAME != 0, first));
                continue;
            }
            let first = frame.body.access_unit.get(5).copied().unwrap_or(0);
            self.got.push((frame.frame, frame.flags & flags::KEYFRAME != 0, first));
        }
    }

    /// Sends every due viewer feedback datagram to the pump.
    fn feedback(&mut self) -> PumpOut {
        let mut all = PumpOut::default();
        self.viewer.tick(self.now);
        while let Some(d) = self.viewer.feedback(self.now) {
            let out = self.pump.datagram(&d, true, self.now);
            all.datagrams.extend(out.datagrams);
            all.input.extend(out.input);
            all.refresh |= out.refresh;
        }
        all
    }

    fn capture(&mut self, id: u32, damage: Rect) -> PumpOut {
        let frame = self.frame(id);
        let out = self.pump.frame(frame, damage, self.now, self.now);
        self.deliver(&out);
        out
    }
}

fn small() -> Rect {
    Rect { x: 200, y: 200, width: 32, height: 32 }
}

#[test]
fn start_without_a_frame_asks_for_a_refresh_and_the_first_frame_is_a_keyframe() {
    let mut rig = Rig::new();
    let start = rig.pump.start(0);
    assert!(start.refresh, "no captured frame yet: the capture must refresh");
    assert!(start.datagrams.is_empty());
    rig.advance(1000);
    let out = rig.capture(1, small());
    assert!(!out.datagrams.is_empty());
    assert_eq!(rig.got.len(), 1);
    assert!(rig.got[0].1, "the first frame is a keyframe");
    assert_eq!(rig.log.borrow().encoded, vec![(1, true)]);
}

#[test]
fn an_idle_page_sends_nothing_and_needs_no_wakeup() {
    let mut rig = Rig::new();
    rig.pump.start(0);
    rig.capture(1, small());
    rig.advance(20_000);
    rig.feedback();
    rig.advance(20_000);
    rig.feedback();
    let encoded = rig.log.borrow().encoded.len();
    for _ in 0..50 {
        rig.advance(100_000);
        let out = rig.pump.tick(true, rig.now);
        assert!(out.datagrams.is_empty(), "an idle page sends no datagram");
        assert!(!out.refresh);
    }
    assert_eq!(rig.pump.next_deadline_us(), None, "an idle pump needs no wakeup");
    assert_eq!(rig.log.borrow().encoded.len(), encoded, "an idle page encodes nothing");
}

#[test]
fn damage_while_a_frame_is_in_flight_is_encoded_from_the_latest_frame_after_the_ack() {
    let mut rig = Rig::new();
    rig.pump.start(0);
    rig.capture(1, small());
    // Two frames before the viewer acknowledged frame 1: the gate holds them.
    rig.advance(1000);
    rig.capture(2, small());
    rig.advance(1000);
    rig.capture(3, small());
    assert_eq!(rig.log.borrow().encoded.len(), 1, "one frame in flight");
    assert!(rig.log.borrow().released.contains(&1), "frame 1's lease went back");
    assert!(rig.log.borrow().released.contains(&2), "frame 2 was replaced by frame 3");
    assert!(!rig.log.borrow().released.contains(&3), "the latest frame is held");
    // The ack opens the gate: frame 3 (not 2) goes out without a refresh.
    for _ in 0..10 {
        rig.advance(20_000);
        let out = rig.feedback();
        assert!(!out.refresh, "the held frame serves the request");
        rig.deliver(&out);
        let tick = rig.pump.tick(true, rig.now);
        rig.deliver(&tick);
        if rig.log.borrow().encoded.len() == 2 {
            break;
        }
    }
    assert_eq!(rig.log.borrow().encoded.last().copied(), Some((3, false)));
    assert_eq!(rig.got.len(), 2);
    assert_eq!(rig.got[1].2, 3, "the viewer got frame 3's pixels");
}

#[test]
fn a_viewer_recovery_request_is_served_from_the_held_frame_as_a_keyframe() {
    let mut rig = Rig::new();
    rig.pump.start(0);
    rig.capture(1, small());
    rig.advance(300_000);
    rig.feedback();
    rig.viewer.request_keyframe(0).expect("stream 0");
    let mut served = false;
    for _ in 0..10 {
        rig.advance(300_000);
        let out = rig.feedback();
        assert!(!out.refresh, "recovery needs no new capture");
        rig.deliver(&out);
        if rig.log.borrow().encoded.len() == 2 {
            served = true;
            break;
        }
    }
    assert!(served, "the recovery request produced a frame");
    assert_eq!(rig.log.borrow().encoded.last().copied(), Some((1, true)));
    assert!(rig.got.last().is_some_and(|g| g.1), "the viewer got a keyframe");
}

#[test]
fn rb_input_in_service_events_arrives_once_in_order() {
    let mut rig = Rig::new();
    rig.pump.start(0);
    let mut input = InputChannel::new(Carrier::Datagram, 50_000);
    let down = br#"{"e":"pointer","surface":0,"kind":"down","x":12.0,"y":30.0,"button":0,"buttons":1,"click_count":1,"modifiers":0,"pointer_type":"mouse"}"#;
    let up = br#"{"e":"pointer","surface":0,"kind":"up","x":12.0,"y":30.0,"button":0,"buttons":0,"click_count":1,"modifiers":0,"pointer_type":"mouse"}"#;
    let down_seq = input.push(RdInput::Service { must_deliver: true, bytes: down.to_vec() });
    input.push(RdInput::Service { must_deliver: true, bytes: b"not json".to_vec() });
    let up_seq = input.push(RdInput::Service { must_deliver: true, bytes: up.to_vec() });
    let packet = input.packet(rig.now).expect("an input datagram");
    let first = rig.pump.datagram(&packet, true, rig.now);
    let again = rig.pump.datagram(&packet, true, rig.now);
    assert_eq!(first.input.len(), 2, "two rb events; the bad one is dropped");
    assert_eq!(first.input_seqs, vec![Some(down_seq), Some(up_seq)], "each event's rd seq");
    assert!(matches!(first.input[0], InputEvent::Pointer { .. }));
    assert!(again.input.is_empty(), "a repeated packet applies nothing");
    assert!(!first.datagrams.is_empty(), "the pump acknowledges input");
    assert_eq!(rig.pump.stats().bad_input, 1);
}

#[test]
fn an_encoder_failure_opens_the_gate_for_the_next_frame() {
    let mut rig = Rig::new();
    rig.pump.start(0);
    rig.capture(1, small());
    rig.advance(20_000);
    rig.feedback();
    rig.pump_encoder_fails_next();
    rig.advance(20_000);
    rig.capture(2, small());
    assert_eq!(rig.pump.stats().encode_errors, 1);
    rig.advance(20_000);
    rig.capture(3, small());
    assert_eq!(rig.log.borrow().encoded.last().map(|e| e.0), Some(3));
}

impl Rig {
    fn pump_encoder_fails_next(&mut self) {
        self.pump.encoder_mut().fail_next = true;
    }
}

/// A popup stream with its own fake encoder and log.
fn add_popup(rig: &mut Rig, stream: u16) -> Rc<RefCell<Log>> {
    let log = Rc::new(RefCell::new(Log::default()));
    let encoder = Fake { log: log.clone(), kbps: 300, fail_next: false };
    rig.pump.add_stream(stream, 200, 100, encoder).expect("a new stream");
    rig.viewer.open_stream(stream).expect("the viewer opens the stream");
    log
}

#[test]
fn a_popup_stream_is_encoded_by_its_own_encoder_and_reaches_the_viewer_on_its_stream() {
    let mut rig = Rig::new();
    rig.pump.start(0);
    rig.capture(1, small());
    let popup = add_popup(&mut rig, 1);
    rig.advance(1000);
    let frame = Frame { id: 100, log: popup.clone() };
    let out = rig.pump.frame_on(1, frame, small(), rig.now, rig.now);
    assert!(!out.refresh, "a popup frame never asks the page capture for a refresh");
    rig.deliver(&out);
    assert_eq!(popup.borrow().encoded, vec![(100, true)], "the popup's first frame is a keyframe");
    assert_eq!(rig.log.borrow().encoded.len(), 1, "the page encoder did not see it");
    assert_eq!(rig.popup_got, vec![(1, true, 100)]);
    // A frame of an unknown stream is dropped and its lease goes back.
    let frame = Frame { id: 900, log: popup.clone() };
    let out = rig.pump.frame_on(9, frame, small(), rig.now, rig.now);
    assert!(out.datagrams.is_empty());
    assert!(popup.borrow().released.contains(&900));
    // Removing the stream gives its held frame back.
    assert!(!popup.borrow().released.contains(&100), "the popup holds its latest frame");
    rig.pump.remove_stream(1);
    assert!(popup.borrow().released.contains(&100));
}

#[test]
fn a_viewer_recovery_request_on_a_popup_stream_is_served_from_its_held_frame() {
    let mut rig = Rig::new();
    rig.pump.start(0);
    rig.capture(1, small());
    let popup = add_popup(&mut rig, 2);
    let out = rig.pump.frame_on(2, Frame { id: 7, log: popup.clone() }, small(), rig.now, rig.now);
    rig.deliver(&out);
    rig.advance(300_000);
    rig.feedback();
    rig.viewer.request_keyframe(2).expect("stream 2");
    for _ in 0..10 {
        rig.advance(300_000);
        let out = rig.feedback();
        rig.deliver(&out);
        if popup.borrow().encoded.len() == 2 {
            break;
        }
    }
    assert_eq!(popup.borrow().encoded, vec![(7, true), (7, true)]);
    assert_eq!(rig.log.borrow().encoded.len(), 1, "the page stream was not re-encoded");
}

#[test]
fn negotiate_fps_respects_display_refresh_cap_and_bounds() {
    assert_eq!(negotiate_fps(120, Some(120)), 120);
    assert_eq!(negotiate_fps(60, Some(120)), 60);
    assert_eq!(negotiate_fps(120, Some(60)), 60);
    assert_eq!(negotiate_fps(240, Some(240)), MAX_FPS);
    assert_eq!(negotiate_fps(120, None), 120);
    assert_eq!(negotiate_fps(0, Some(120)), 120);
    assert_eq!(negotiate_fps(0, Some(0)), DEFAULT_FPS);
    assert_eq!(negotiate_fps(0, None), DEFAULT_FPS);
}

#[test]
fn set_max_fps_propagates_to_main_and_popup_encoders_and_doubles_120hz_throughput() {
    // Deterministic 120 Hz capture cadence (8_333 us per frame) over 1 second (120 frames).
    // Compare baseline (60 Hz hardcoded, input_frame_now: false) vs 120 Hz negotiated
    // (EngineConfig::page with input_frame_now: true + set_max_fps(120)).
    fn run_120hz_stream(target_fps: u32, input_frame_now: bool) -> (usize, Vec<u64>) {
        let log = Rc::new(RefCell::new(Log::default()));
        let mut cfg = EngineConfig::page(W, H, DEFAULT_FPS, 1152);
        cfg.input_frame_now = input_frame_now;
        let encoder = Fake { log: log.clone(), kbps: 8000, fail_next: false };
        let mut rig = Rig {
            pump: Pump::new(cfg, encoder, 0),
            viewer: Session::new(Carrier::Datagram, 500_000, 50_000),
            log,
            now: 0,
            got: Vec::new(),
            popup_got: Vec::new(),
        };
        if target_fps != DEFAULT_FPS {
            rig.pump.set_max_fps(target_fps);
        }
        rig.pump.start(0);
        let mut encode_times = Vec::new();
        for i in 1..=120u32 {
            let before = rig.log.borrow().encoded.len();
            rig.capture(i, small());
            // Advance 1 ms for viewer receipt + ACK so in-flight never masks the FPS gate.
            rig.advance(1_000);
            let fb = rig.feedback();
            rig.deliver(&fb);
            if rig.log.borrow().encoded.len() > before {
                encode_times.push(rig.now - 1_000);
            }
            // Complete the 8_333 us (120 Hz) frame period.
            rig.advance(7_333);
        }
        let gaps: Vec<u64> = encode_times.windows(2).map(|w| w[1] - w[0]).collect();
        (encode_times.len(), gaps)
    }

    let (before_frames, before_gaps) = run_120hz_stream(60, false);
    let (after_frames, after_gaps) = run_120hz_stream(negotiate_fps(120, Some(120)), true);

    let before_max = before_gaps.iter().copied().max().unwrap_or(0);
    let after_max = after_gaps.iter().copied().max().unwrap_or(0);
    eprintln!(
        "remote-browser 120Hz stream (1s, 120 captures): before(60Hz) frames={before_frames} max_gap={before_max}us -> after(120Hz) frames={after_frames} max_gap={after_max}us"
    );
    assert_eq!(before_frames, 60, "hardcoded 60 Hz caps a 120 Hz capture stream to 60 fps");
    assert_eq!(after_frames, 120, "120 Hz negotiation delivers every 8.33 ms frame");
    assert_eq!(before_max, 16_666);
    assert_eq!(after_max, 8_333);

    // Also verify dynamic propagation to both page and popup encoders.
    let mut rig = Rig::new();
    rig.pump.start(0);
    let popup = add_popup(&mut rig, 1);
    rig.pump.set_max_fps(120);
    assert_eq!(rig.pump.max_fps(), 120);
    assert_eq!(rig.log.borrow().fps_updates, vec![120]);
    assert_eq!(popup.borrow().fps_updates, vec![120]);
    rig.pump.set_max_fps(60);
    assert_eq!(rig.pump.max_fps(), 60);
    assert_eq!(rig.log.borrow().fps_updates, vec![120, 60]);
    assert_eq!(popup.borrow().fps_updates, vec![120, 60]);
}

#[test]
fn input_frame_now_eliminates_fps_gate_pacing_stall_on_input_driven_frames() {
    // Deterministic 200-keystroke benchmark across all phases of a frame interval:
    // Each trial streams a background frame at t=0, then injects a viewer key-down at a
    // deterministic phase offset (1..=15 ms) and captures the page response 2 ms later.
    // Baseline (60 Hz, input_frame_now: false) stalls the response frame until the 16.67 ms
    // FPS gate opens; after (120 Hz, input_frame_now: true) encodes immediately (0 us stall).
    fn measure_input_stalls(max_fps: u32, input_frame_now: bool) -> (u64, u64, u64) {
        let mut stalls_us = Vec::with_capacity(200);
        let mut lcg: u64 = 0x9e37_79b9_7f4a_7c15;
        for trial in 0..200u32 {
            lcg = lcg.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            // Phase offset 2_000..=14_000 us after the last encoded frame (capture lands at
            // 4_000..=16_000 us, at or beyond the 4_000 us INPUT_FRAME_MIN_INTERVAL_US floor).
            let phase_us = 2_000 + ((lcg >> 33) % 12_001);

            let log = Rc::new(RefCell::new(Log::default()));
            let mut cfg = EngineConfig::page(W, H, max_fps, 1152);
            cfg.input_frame_now = input_frame_now;
            let encoder = Fake { log: log.clone(), kbps: 8000, fail_next: false };
            let mut rig = Rig {
                pump: Pump::new(cfg, encoder, 0),
                viewer: Session::new(Carrier::Datagram, 500_000, 50_000),
                log,
                now: 0,
                got: Vec::new(),
                popup_got: Vec::new(),
            };
            let mut input_ch = InputChannel::new(Carrier::Datagram, 50_000);
            rig.pump.start(0);
            // Background frame at t=0, acked at t=500 us so only the FPS gate can stall.
            rig.capture(1, small());
            rig.advance(500);
            let fb = rig.feedback();
            rig.deliver(&fb);

            // Viewer sends pointer-down input at t = phase_us.
            rig.now = phase_us;
            let pointer_json = br#"{"e":"pointer","surface":0,"kind":"down","x":12.0,"y":30.0,"button":0,"buttons":1,"click_count":1,"modifiers":0,"pointer_type":"mouse"}"#;
            input_ch.push(RdInput::Service { must_deliver: true, bytes: pointer_json.to_vec() });
            let pkt = input_ch.packet(rig.now).expect("input datagram");
            let in_out = rig.pump.datagram(&pkt, true, rig.now);
            assert_eq!(in_out.input.len(), 1, "trial {trial}: input reached host");

            // Page renders and captures its response frame 2_000 us after key arrival.
            let capture_at = phase_us + 2_000;
            rig.now = capture_at;
            let encoded_before = rig.log.borrow().encoded.len();
            rig.capture(2, small());
            let encoded_at = if rig.log.borrow().encoded.len() > encoded_before {
                capture_at
            } else {
                let due = rig.pump.next_deadline_us().expect("held frame must have a deadline");
                rig.now = due;
                let tick_out = rig.pump.tick(true, rig.now);
                rig.deliver(&tick_out);
                assert!(rig.log.borrow().encoded.len() > encoded_before, "deadline encodes frame");
                due
            };
            stalls_us.push(encoded_at - capture_at);
        }
        stalls_us.sort_unstable();
        let p50 = stalls_us[stalls_us.len() / 2];
        let p95 = stalls_us[(stalls_us.len() * 95) / 100];
        let max = *stalls_us.last().unwrap();
        (p50, p95, max)
    }

    let (b_p50, b_p95, b_max) = measure_input_stalls(60, false);
    let (a_p50, a_p95, a_max) = measure_input_stalls(120, true);
    eprintln!(
        "remote-browser input pacing stall (200 trials): before(60Hz, gate) p50={b_p50}us p95={b_p95}us max={b_max}us -> after(120Hz, input_frame_now) p50={a_p50}us p95={a_p95}us max={a_max}us"
    );
    assert!(b_p50 > 5_000, "baseline 60 Hz gate stalls median input response by >5 ms");
    assert!(b_p95 > 12_000, "baseline 60 Hz gate stalls p95 input response by >12 ms");
    assert_eq!(
        (a_p50, a_p95, a_max),
        (0, 0, 0),
        "input_frame_now eliminates FPS-gate stall completely"
    );
}
