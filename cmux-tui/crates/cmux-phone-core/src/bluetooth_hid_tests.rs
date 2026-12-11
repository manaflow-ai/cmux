use super::*;

fn parse_element(bytes: &[u8], at: &mut usize) -> Element {
    let kind = bytes[*at];
    let size = u16::from_le_bytes([bytes[*at + 1], bytes[*at + 2]]);
    *at += 3;
    let word = |at: &mut usize| {
        let value =
            u32::from_le_bytes([bytes[*at], bytes[*at + 1], bytes[*at + 2], bytes[*at + 3]]);
        *at += 4;
        value
    };
    match (kind, size) {
        (1, 1) => Element::U8(word(at) as u8),
        (1, 2) => Element::U16(word(at) as u16),
        (1, 4) => Element::U32(word(at)),
        (3, 2) => Element::Uuid16(word(at) as u16),
        (4, n) => {
            let text = bytes[*at..*at + n as usize].to_vec();
            *at += n as usize;
            Element::Text(text)
        }
        (5, 1) => {
            *at += 1;
            Element::Bool(bytes[*at - 1] != 0)
        }
        (6, n) => Element::Seq((0..n).map(|_| parse_element(bytes, at)).collect()),
        other => panic!("unexpected element {other:?}"),
    }
}

#[test]
fn sdp_record_round_trips_in_bluetoothds_form() {
    let record = sdp_record("cmux");
    let count = u16::from_le_bytes([record[0], record[1]]);
    let mut at = 2;
    let mut read = Vec::new();
    for _ in 0..count {
        let id = u16::from_le_bytes([record[at], record[at + 1]]);
        at += 2;
        read.push((id, parse_element(&record, &mut at)));
    }
    assert_eq!(at, record.len());
    assert_eq!(read, sdp_attributes("cmux"));
    // ServiceClassIDList is the HID service and bluetoothd refuses a record without it.
    assert_eq!(read[0], (0x0001, Element::Seq(vec![Element::Uuid16(0x1124)])));
    // The report map rides in the descriptor list as a text element.
    let descriptor = read.iter().find(|(id, _)| *id == 0x0206).map(|(_, e)| e.clone());
    assert_eq!(
        descriptor,
        Some(Element::Seq(vec![Element::Seq(vec![
            Element::U8(0x22),
            Element::Text(REPORT_MAP.to_vec())
        ])]))
    );
}

#[test]
fn element_encoding_matches_a_recorded_keyboard_record() {
    // From a paired Magic Keyboard's CBClassicPeer.sdpRecordData: attribute 0x0100 "Keyboard" and 0x0202 = 0x40.
    let mut out = Vec::new();
    Element::text("Keyboard").encode(&mut out);
    assert_eq!(out, [0x04, 0x08, 0x00, b'K', b'e', b'y', b'b', b'o', b'a', b'r', b'd']);
    let mut out = Vec::new();
    Element::U8(0x40).encode(&mut out);
    assert_eq!(out, [0x01, 0x01, 0x00, 0x40, 0x00, 0x00, 0x00]);
    let mut out = Vec::new();
    Element::Bool(true).encode(&mut out);
    assert_eq!(out, [0x05, 0x01, 0x00, 0x01]);
}

#[test]
fn report_map_declares_the_four_report_ids_and_closes_every_collection() {
    let opens =
        REPORT_MAP.windows(2).filter(|w| w[0] == 0xA1 && (w[1] == 0x00 || w[1] == 0x01)).count();
    let closes = REPORT_MAP.iter().filter(|b| **b == 0xC0).count();
    assert_eq!(opens, closes);
    for id in [KEYBOARD_REPORT, MOUSE_REPORT, POINTER_REPORT, CONSUMER_REPORT] {
        assert!(REPORT_MAP.windows(2).any(|w| w == [0x85, id]), "report id {id}");
    }
}

#[test]
fn reports_have_the_header_id_and_little_endian_fields() {
    assert_eq!(keyboard(SHIFT, &[0x04]), [0xA1, 1, 0x02, 0, 0x04, 0, 0, 0, 0, 0]);
    assert_eq!(keyboard(0, &[1, 2, 3, 4, 5, 6, 7]).len(), 10);
    assert_eq!(mouse(1, -1, 300, -2, 0), [0xA1, 2, 1, 0xFF, 0xFF, 0x2C, 0x01, 0xFE, 0]);
    assert_eq!(pointer(1, 0x1234, 40000), [0xA1, 3, 1, 0x34, 0x12, 0xFF, 0x7F]);
    assert_eq!(consumer(AC_HOME), [0xA1, 4, 0x23, 0x02]);
}

#[test]
fn absolute_maps_points_to_the_pointer_range() {
    let id = Axis::default();
    assert_eq!(absolute((400.0, 800.0), (0.0, 0.0), id, id), Ok((0, 0)));
    assert_eq!(absolute((400.0, 800.0), (400.0, 800.0), id, id), Ok((POINTER_MAX, POINTER_MAX)));
    assert_eq!(absolute((400.0, 800.0), (200.0, 400.0), id, id), Ok((16384, 16384)));
    assert_eq!(absolute((400.0, 800.0), (401.0, 10.0), id, id), Err(OutsideScreen));
    assert_eq!(absolute((0.0, 800.0), (1.0, 1.0), id, id), Err(OutsideScreen));
}

#[test]
fn calibration_fits_and_inverts_a_measured_axis() {
    // The cursor lands 2% short and 5 points right of what was commanded.
    let samples: Vec<(f64, f64)> =
        [20.0, 100.0, 200.0, 380.0].iter().map(|c| (*c, c * 0.98 + 5.0)).collect();
    let axis = fit_axis(&samples);
    assert!((axis.scale - 0.98).abs() < 1e-9 && (axis.offset - 5.0).abs() < 1e-9);
    let commanded = axis.inverse(200.0);
    assert!((commanded * 0.98 + 5.0 - 200.0).abs() < 1e-9);
    // One sample is an offset; none is the identity.
    assert_eq!(fit_axis(&[(10.0, 13.0)]), Axis { scale: 1.0, offset: 3.0 });
    assert_eq!(fit_axis(&[]), Axis::default());
    // The corrected report coordinate lands where asked.
    let (x, _) = absolute((400.0, 800.0), (200.0, 400.0), axis, Axis::default()).unwrap_or((0, 0));
    let landed = f64::from(x) / f64::from(POINTER_MAX) * 400.0 * 0.98 + 5.0;
    assert!((landed - 200.0).abs() < 0.05, "{landed}");
}

#[test]
fn tap_moves_presses_and_releases_at_one_point() {
    let steps = plan(&HidInput::Tap { x: 100.0, y: 200.0 }, (400.0, 800.0), PointerMode::default())
        .unwrap_or_default();
    let reports: Vec<&[u8]> = steps.iter().map(|s| s.report.as_slice()).collect();
    let at = absolute((400.0, 800.0), (100.0, 200.0), Axis::default(), Axis::default())
        .unwrap_or((0, 0));
    assert_eq!(reports, [pointer(0, at.0, at.1), pointer(1, at.0, at.1), pointer(0, at.0, at.1)]);
    assert_eq!(steps[1].after_ms, CLICK_MS);
    let double =
        plan(&HidInput::DoubleTap { x: 100.0, y: 200.0 }, (400.0, 800.0), PointerMode::default())
            .unwrap_or_default();
    assert_eq!(double.iter().filter(|s| s.report[2] == 1).count(), 2);
    let long = plan(
        &HidInput::LongPress { x: 1.0, y: 1.0, seconds: 1.5 },
        (400.0, 800.0),
        PointerMode::default(),
    )
    .unwrap_or_default();
    assert_eq!(long[1].after_ms, 1500);
}

#[test]
fn tap_outside_the_screen_has_no_plan() {
    assert_eq!(
        plan(&HidInput::Tap { x: -1.0, y: 2.0 }, (400.0, 800.0), PointerMode::default()),
        Err(PlanError::OutsideScreen)
    );
}

#[test]
fn swipe_holds_the_button_along_the_path() {
    let input =
        HidInput::Swipe { from_x: 200.0, from_y: 700.0, to_x: 200.0, to_y: 100.0, seconds: 0.3 };
    let steps = plan(&input, (400.0, 800.0), PointerMode::default()).unwrap_or_default();
    assert_eq!(steps.first().map(|s| s.report[2]), Some(0));
    assert_eq!(steps.last().map(|s| s.report[2]), Some(0));
    let pressed = steps.iter().filter(|s| s.report[2] == 1).count();
    assert!(pressed >= 10, "{pressed}");
    let total: u32 = steps.iter().map(|s| s.after_ms).sum();
    assert!((300..600).contains(&total), "{total}");
}

#[test]
fn relative_mode_pins_to_the_corner_then_moves_in_bounded_steps() {
    let mode = PointerMode::Relative { points_per_count: 0.5, max_step: 100 };
    let steps =
        plan(&HidInput::Move { x: 100.0, y: 30.0 }, (400.0, 800.0), mode).unwrap_or_default();
    let mut x = 0i64;
    let mut y = 0i64;
    let mut pinned = false;
    for s in &steps {
        let dx = i64::from(i16::from_le_bytes([s.report[3], s.report[4]]));
        let dy = i64::from(i16::from_le_bytes([s.report[5], s.report[6]]));
        assert!(dx.abs() <= 100 && dy.abs() <= 100);
        if dx < 0 {
            pinned = true;
            continue;
        }
        x += dx;
        y += dy;
    }
    assert!(pinned);
    assert_eq!((x, y), (200, 60));
}

#[test]
fn text_and_keys_press_then_release() {
    let steps = plan(&HidInput::Text { text: "aB".into() }, (1.0, 1.0), PointerMode::default())
        .unwrap_or_default();
    let reports: Vec<Vec<u8>> = steps.into_iter().map(|s| s.report).collect();
    assert_eq!(
        reports,
        [
            keyboard(0, &[0x04]),
            keyboard(0, &[]),
            keyboard(SHIFT, &[]),
            keyboard(SHIFT, &[0x05]),
            keyboard(SHIFT, &[]),
            keyboard(0, &[]),
        ]
    );
    let key = HidInput::Key { key: "left".into(), modifiers: vec!["command".into()], repeat: 2 };
    let steps = plan(&key, (1.0, 1.0), PointerMode::default()).unwrap_or_default();
    assert_eq!(steps.iter().filter(|s| s.report == keyboard(COMMAND, &[0x50])).count(), 2);
    assert!(matches!(
        plan(&HidInput::Text { text: "é".into() }, (1.0, 1.0), PointerMode::default()),
        Err(PlanError::Unsupported(_))
    ));
    assert!(matches!(
        plan(
            &HidInput::Key { key: "f13".into(), modifiers: vec![], repeat: 1 },
            (1.0, 1.0),
            PointerMode::default()
        ),
        Err(PlanError::Unsupported(_))
    ));
}

#[test]
fn buttons_are_consumer_presses() {
    let home =
        plan(&HidInput::Button { button: "home".into() }, (1.0, 1.0), PointerMode::default())
            .unwrap_or_default();
    assert_eq!(
        home.iter().map(|s| s.report.clone()).collect::<Vec<_>>(),
        [consumer(AC_HOME), consumer(0)]
    );
    let switcher =
        plan(&HidInput::Button { button: "app-switch".into() }, (1.0, 1.0), PointerMode::default())
            .unwrap_or_default();
    assert_eq!(switcher.len(), 4);
    assert!(
        plan(&HidInput::Button { button: "back".into() }, (1.0, 1.0), PointerMode::default())
            .is_err()
    );
}

#[test]
fn the_wire_reads_as_app_inputs() {
    let input: HidInput = serde_json::from_str(
        r#"{"kind":"swipe","from_x":1,"from_y":2,"to_x":3,"to_y":4,"seconds":0.2}"#,
    )
    .unwrap_or(HidInput::Text { text: String::new() });
    assert_eq!(
        input,
        HidInput::Swipe { from_x: 1.0, from_y: 2.0, to_x: 3.0, to_y: 4.0, seconds: 0.2 }
    );
    let mode: PointerMode =
        serde_json::from_str(r#"{"mode":"relative","points_per_count":0.4,"max_step":120}"#)
            .unwrap_or_default();
    assert_eq!(mode, PointerMode::Relative { points_per_count: 0.4, max_step: 120 });
}

fn ask(request: serde_json::Value) -> serde_json::Value {
    let reply = crate::respond(request.to_string().as_bytes()).unwrap_or_default();
    serde_json::from_slice(&reply).unwrap_or_default()
}

#[test]
fn the_ops_answer_record_plan_and_fit() {
    let record = ask(serde_json::json!({"op": "bluetooth_hid_record", "name": "cmux"}));
    let hex: String = sdp_record("cmux").iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(record["record"], hex);

    let tap = ask(serde_json::json!({
        "op": "bluetooth_hid_plan", "input": {"kind": "tap", "x": 0, "y": 0}, "screen": [400, 800]
    }));
    assert_eq!(
        tap["steps"][1],
        serde_json::json!({"report": "a1030100000000", "after_ms": CLICK_MS})
    );
    let outside = ask(serde_json::json!({
        "op": "bluetooth_hid_plan", "input": {"kind": "tap", "x": 900, "y": 0}, "screen": [400, 800]
    }));
    assert_eq!(outside["error"], "outside_screen");
    let unknown = ask(serde_json::json!({
        "op": "bluetooth_hid_plan", "input": {"kind": "rotate"}, "screen": [400, 800]
    }));
    assert_eq!(unknown["error"], "unsupported");

    let fit = ask(serde_json::json!({
        "op": "bluetooth_hid_fit", "x": [[0, 2], [100, 102]], "y": [[0, 0], [100, 200]]
    }));
    assert_eq!(
        fit["pointer"],
        serde_json::json!({
            "mode": "absolute", "x": {"scale": 1.0, "offset": 2.0}, "y": {"scale": 2.0, "offset": 0.0}
        })
    );
}
