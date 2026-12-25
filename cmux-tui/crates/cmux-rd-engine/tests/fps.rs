//! Dynamic refresh-rate negotiation and input-immediate frame pacing for
//! `MediaEngine` (remote browser page streams at up to 120 Hz).

use cmux_rd_core::flow::Rect;
use cmux_rd_engine::{EncodeRequest, Encoded, EngineConfig, MediaEngine};
use cmux_rd_proto::{DatagramHeader, DatagramKind, Feedback};

fn feedback(fb: &Feedback) -> Vec<u8> {
    let mut d = DatagramHeader {
        flags: 0,
        kind: DatagramKind::Feedback,
        stream: 0,
        frame: 0,
        index: 0,
        count: 0,
        fec_count: 0,
        transport_seq: 0,
    }
    .encode()
    .to_vec();
    d.extend_from_slice(&fb.encode());
    d
}

fn send(e: &mut MediaEngine, req: &EncodeRequest, idr: bool, len: usize, now: u64) -> Vec<Vec<u8>> {
    let au: Vec<u8> = (0..len).map(|i| i as u8).collect();
    e.encoded(req, Some(Encoded { access_unit: au, idr, t_capture_us: now, ltr_token: None }), now)
        .expect("encoded")
        .datagrams
}

#[test]
fn set_max_fps_dynamically_updates_frame_gate_and_page_config_enables_input_frame_now() {
    let page_cfg = EngineConfig::page(1280, 720, 60, 1152);
    assert!(page_cfg.input_frame_now, "remote browser page streams ship input frames immediately");
    assert_eq!(page_cfg.max_fps, 60);

    let mut e = MediaEngine::new(page_cfg, 0);
    let damage = Rect { x: 0, y: 0, width: 16, height: 16 };
    let first = e.start(0).expect("first frame");
    send(&mut e, &first, true, 1_000, 0);
    // Ack first frame so only the fps gate bounds the next frame.
    e.on_datagram(
        &feedback(&Feedback { acked_frame: first.frame, ..Feedback::default() }),
        true,
        1_000,
    );

    // At 60 fps (16_666 us interval), damage at 8_333 us is held back.
    assert!(e.damage(0, damage, 8_333).is_none(), "60 fps gate holds frame at 8.33 ms");

    // Negotiate 120 fps (8_333 us interval): once the in-flight 60 fps slot finishes at
    // 16_666 us, subsequent frames pace at the new 8_333 us (120 Hz) cadence.
    e.set_max_fps(120);
    assert_eq!(e.max_fps(), 120);
    let second = e.poll(16_666).expect("in-flight slot releases at 16.67 ms");
    send(&mut e, &second, false, 1_000, 16_666);
    e.on_datagram(
        &feedback(&Feedback { acked_frame: second.frame, ..Feedback::default() }),
        true,
        17_000,
    );
    let third = e.damage(0, damage, 25_000).expect("120 fps gate admits next frame 8.33 ms later");
    send(&mut e, &third, false, 1_000, 25_000);

    // Dropping back to 60 fps re-applies the 16.67 ms interval on the next scheduled slot.
    e.set_max_fps(60);
    assert_eq!(e.max_fps(), 60);
    e.on_datagram(
        &feedback(&Feedback { acked_frame: third.frame, ..Feedback::default() }),
        true,
        25_500,
    );
    let fourth = e.damage(0, damage, 33_333).expect("previous 120 Hz slot completes");
    send(&mut e, &fourth, false, 1_000, 33_333);
    e.on_datagram(
        &feedback(&Feedback { acked_frame: fourth.frame, ..Feedback::default() }),
        true,
        34_000,
    );
    assert!(
        e.damage(0, damage, 41_666).is_none(),
        "60 fps gate holds frame at +8.33 ms after downgrade"
    );
}
