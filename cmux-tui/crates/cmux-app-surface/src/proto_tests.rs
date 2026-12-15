use super::*;

#[test]
fn bodies_round_trip() {
    let hello =
        Hello { version: VERSION, width: 640, height: 400, flags: HELLO_RESIZABLE, pid: 42 };
    assert_eq!(hello.encode().len(), Hello::LEN);
    assert_eq!(Hello::decode(&hello.encode()), Some(hello));

    let surfaces = Surfaces { generation: 3, width: 1280, height: 800, count: 3 };
    assert_eq!(surfaces.encode().len(), Surfaces::LEN);
    assert_eq!(Surfaces::decode(&surfaces.encode()), Some(surfaces));

    let frame = Frame { generation: 3, index: 2, seq: u64::MAX - 1, drawn_at: 123_456_789 };
    assert_eq!(frame.encode().len(), Frame::LEN);
    assert_eq!(Frame::decode(&frame.encode()), Some(frame));

    let event = Event {
        kind: EVENT_KEY,
        code: 0x7b,
        down: 1,
        modifiers: 1 << 17,
        x: 1.5,
        y: -2.0,
        sent_at: 9,
    };
    assert_eq!(event.encode().len(), Event::LEN);
    assert_eq!(Event::decode(&event.encode()), Some(event));
}

#[test]
fn short_bodies_are_refused() {
    let frame = Frame { generation: 1, index: 0, seq: 1, drawn_at: 1 }.encode();
    assert_eq!(Frame::decode(&frame[..Frame::LEN - 1]), None);
    assert_eq!(Hello::decode(&[0; 4]), None);
    assert_eq!(Event::decode(&[]), None);
}

#[test]
fn surfaces_past_the_buffer_cap_are_refused() {
    let too_many = Surfaces { generation: 1, width: 1, height: 1, count: MAX_BUFFERS as u32 + 1 };
    assert_eq!(Surfaces::decode(&too_many.encode()), None);
}

#[test]
fn surface_size_follows_the_pane_only_for_resizable_apps() {
    let fixed = Hello { version: VERSION, width: 640, height: 400, flags: 0, pid: 1 };
    assert_eq!(surface_size(&fixed, (1500, 900), 8192), (640, 400));
    let resizable = Hello { flags: HELLO_RESIZABLE, ..fixed };
    assert_eq!(surface_size(&resizable, (1500, 900), 8192), (1500, 900));
    assert_eq!(surface_size(&resizable, (0, 99_999), 8192), (1, 8192));
}

#[test]
fn next_buffer_skips_the_last_and_the_ones_on_screen() {
    assert_eq!(next_buffer(3, None, |_| false), Some(0));
    assert_eq!(next_buffer(3, Some(0), |_| false), Some(1));
    assert_eq!(next_buffer(3, Some(2), |_| false), Some(0));
    // Buffer 0 is still on screen: take 1.
    assert_eq!(next_buffer(3, Some(2), |i| i == 0), Some(1));
    // Everything but the last is in use: nothing free.
    assert_eq!(next_buffer(3, Some(1), |i| i != 1), None);
    // One buffer: never redraw the one just sent.
    assert_eq!(next_buffer(1, Some(0), |_| false), None);
}
