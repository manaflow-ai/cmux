use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::Value;

use super::{Capture, FrameSource, PollingPreview};
use crate::desktop::{Point, RawFrame, Rect};
use crate::preview::PreviewHub;

/// Frames by window; a missing window is closed.
#[derive(Default)]
struct Frames {
    windows: Mutex<HashMap<String, Option<u8>>>,
    captures: Mutex<usize>,
}

impl FrameSource for Frames {
    fn preview_capture(&self, window: &str) -> Capture {
        *self.captures.lock().unwrap() += 1;
        match self.windows.lock().unwrap().get(window) {
            Some(Some(shade)) => Capture::Frame(RawFrame {
                width: 40,
                height: 20,
                rgba: vec![*shade; 40 * 20 * 4],
                scale: 1.0,
                origin: Point { x: 0.0, y: 0.0 },
            }),
            Some(None) => Capture::Skip,
            None => Capture::Closed,
        }
    }
    fn window_open(&self, window: &str) -> bool {
        self.windows.lock().unwrap().contains_key(window)
    }
}

fn wait_for(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while !done() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn rig() -> (Arc<PreviewHub>, Arc<Frames>, Arc<Mutex<Vec<Value>>>) {
    let poll = Arc::new(PollingPreview::new());
    let hub = Arc::new(PreviewHub::new(poll.clone(), true));
    let frames = Arc::new(Frames::default());
    let weak: Arc<dyn FrameSource> = frames.clone();
    poll.attach(&hub, Arc::downgrade(&weak));
    let lines = Arc::new(Mutex::new(Vec::new()));
    {
        let lines = Arc::clone(&lines);
        hub.watch(Arc::new(move |line: &Value| {
            lines.lock().unwrap().push(line.clone());
            true
        }));
    }
    (hub, frames, lines)
}

fn rect() -> Rect {
    Rect { x: 0.0, y: 0.0, width: 40.0, height: 20.0 }
}

#[test]
fn a_running_card_gets_a_jpeg_frame_and_a_still_window_sends_no_more() {
    let (hub, frames, lines) = rig();
    frames.windows.lock().unwrap().insert("7".into(), Some(90));
    hub.activate("s1", "Claude Code");
    hub.note_window("s1", "Claude Code", "7", rect(), "Safari");
    wait_for("a frame", || hub.card("s1").is_some());
    let card = hub.card("s1").unwrap();
    let frame = card["frame"].as_str().unwrap();
    assert!(frame.starts_with("data:image/jpeg;base64,/9j/"), "{frame:.40}");
    // The same pixels again: polled, but no new line.
    let sent = lines.lock().unwrap().len();
    let polled = *frames.captures.lock().unwrap();
    wait_for("more polls", || *frames.captures.lock().unwrap() >= polled + 2);
    assert_eq!(lines.lock().unwrap().len(), sent, "a still window sends no frame");
    // New pixels: a new frame.
    frames.windows.lock().unwrap().insert("7".into(), Some(10));
    wait_for("a changed frame", || hub.card("s1").is_some_and(|c| c["frame"] != frame));
}

#[test]
fn a_closed_window_drops_its_card_and_a_skipped_one_keeps_it() {
    let (hub, frames, _lines) = rig();
    frames.windows.lock().unwrap().insert("7".into(), Some(90));
    hub.activate("s1", "Claude Code");
    hub.note_window("s1", "Claude Code", "7", rect(), "Safari");
    wait_for("a frame", || hub.card("s1").is_some());
    // Not allowed now (denied, locked): no frame, the card stays.
    frames.windows.lock().unwrap().insert("7".into(), None);
    let polled = *frames.captures.lock().unwrap();
    wait_for("more polls", || *frames.captures.lock().unwrap() >= polled + 2);
    assert!(hub.card("s1").is_some());
    frames.windows.lock().unwrap().remove("7");
    wait_for("the card to go", || hub.card("s1").is_none());
}

#[test]
fn nothing_is_captured_without_a_running_card() {
    let (hub, frames, _lines) = rig();
    frames.windows.lock().unwrap().insert("7".into(), Some(90));
    std::thread::sleep(Duration::from_millis(400));
    assert_eq!(*frames.captures.lock().unwrap(), 0);
    hub.activate("s1", "Claude Code");
    hub.note_window("s1", "Claude Code", "7", rect(), "Safari");
    wait_for("a frame", || hub.card("s1").is_some());
    hub.deactivate("s1");
    std::thread::sleep(Duration::from_millis(300));
    let after = *frames.captures.lock().unwrap();
    std::thread::sleep(Duration::from_millis(600));
    assert_eq!(*frames.captures.lock().unwrap(), after, "a done card streams nothing");
    // Its window closing still drops it.
    frames.windows.lock().unwrap().remove("7");
    wait_for("the done card to go", || !hub.streaming().contains(&"7".to_string()));
}

#[test]
fn encode_scales_the_long_side_down() {
    let frame = RawFrame {
        width: 2000,
        height: 1000,
        rgba: vec![128; 2000 * 1000 * 4],
        scale: 2.0,
        origin: Point { x: 0.0, y: 0.0 },
    };
    let (_, jpeg) = super::encode(&frame, 960).unwrap();
    assert_eq!(&jpeg[..2], &[0xFF, 0xD8]);
    // SOF0 carries height then width.
    let sof = jpeg.windows(2).position(|w| w == [0xFF, 0xC0]).unwrap();
    let height = u16::from_be_bytes([jpeg[sof + 5], jpeg[sof + 6]]);
    let width = u16::from_be_bytes([jpeg[sof + 7], jpeg[sof + 8]]);
    assert_eq!((width, height), (960, 480));
}

#[test]
fn unchanged_preview_never_invokes_jpeg_encoder() {
    let mut frame = RawFrame {
        width: 40,
        height: 20,
        rgba: vec![90; 40 * 20 * 4],
        scale: 1.0,
        origin: Point { x: 0.0, y: 0.0 },
    };
    let (hash, _) = super::encode(&frame, 960).unwrap();
    assert!(super::encode_with(&frame, 960, Some(hash), |_, _, _| {
        panic!("an unchanged preview must not invoke the JPEG encoder")
    })
    .is_none());

    // Identical bytes with a different width/height still need a new JPEG.
    frame.width = 20;
    frame.height = 40;
    let (rotated, _) = super::encode_with(&frame, 960, Some(hash), |w, h, _| {
        assert_eq!((w, h), (20, 40));
        Some(vec![1])
    })
    .unwrap();
    assert_ne!(rotated, hash);

    // A changed image invokes the encoder even with the same dimensions.
    frame.rgba[0] = 100;
    let (changed, _) =
        super::encode_with(&frame, 960, Some(rotated), |_, _, _| Some(vec![2])).unwrap();
    assert_ne!(changed, rotated);
    assert!(super::encode_with(&frame, 960, Some(rotated), |_, _, _| None).is_none());
}

#[test]
fn delayed_stream_requests_cannot_replace_newer_windows_or_restart_stopped_preview() {
    use crate::preview::PreviewSource;
    use std::sync::atomic::Ordering;

    for count in [1usize, 2, 4, 8, 16, 32] {
        let poll = PollingPreview::new();
        // Exercise the real request admission path without starting a thread.
        poll.shared.started.store(true, Ordering::SeqCst);
        let previous: Vec<String> = (0..count).map(|i| format!("previous-{i}")).collect();
        let current: Vec<String> = (0..count).map(|i| format!("current-{i}")).collect();

        poll.stream(&current, 1600, 4, 3);
        poll.stream(&previous, 960, 2, 2);
        poll.stream(&[], 640, 1, 1);
        {
            let wanted = poll.shared.wanted.lock().unwrap();
            assert_eq!(wanted.generation, 3);
            assert_eq!(wanted.windows, current);
            assert_eq!((wanted.long_side, wanted.fps), (1600, 4));
        }

        poll.stream(&[], 1600, 4, 4);
        poll.stream(&current, 960, 2, 3);
        {
            let wanted = poll.shared.wanted.lock().unwrap();
            assert_eq!(wanted.generation, 4);
            assert!(wanted.windows.is_empty());
        }

        // A genuinely newer request can still resume preview.
        poll.stream(&previous, 960, 2, 5);
        let wanted = poll.shared.wanted.lock().unwrap();
        assert_eq!(wanted.generation, 5);
        assert_eq!(wanted.windows, previous);
        assert_eq!((wanted.long_side, wanted.fps), (960, 2));
    }
}

#[test]
fn preview_stream_request_order_survives_generation_wrap() {
    use crate::preview::PreviewSource;
    use std::sync::atomic::Ordering;

    let poll = PollingPreview::new();
    poll.shared.started.store(true, Ordering::SeqCst);
    poll.shared.wanted.lock().unwrap().generation = u64::MAX - 1;
    let windows = vec!["fixture".to_string()];
    poll.stream(&windows, 1600, 4, u64::MAX);
    poll.stream(&[], 1600, 4, 0);
    poll.stream(&windows, 960, 2, u64::MAX);
    {
        let wanted = poll.shared.wanted.lock().unwrap();
        assert_eq!(wanted.generation, 0);
        assert!(wanted.windows.is_empty());
    }
    poll.stream(&windows, 960, 2, 1);
    let wanted = poll.shared.wanted.lock().unwrap();
    assert_eq!(wanted.generation, 1);
    assert_eq!(wanted.windows, windows);
}
