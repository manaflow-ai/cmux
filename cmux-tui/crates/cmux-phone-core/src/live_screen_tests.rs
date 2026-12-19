use super::*;

fn device(unique_id: &str, name: &str) -> CaptureDevice {
    CaptureDevice { unique_id: unique_id.into(), model_id: MODEL_ID.into(), name: name.into() }
}

fn run(events: &[(Event, u64)]) -> (State, Vec<Vec<Action>>) {
    let mut state = State::default();
    let mut all = vec![];
    for (event, now) in events {
        let (next, actions) = step(&state, event, *now);
        state = next;
        all.push(actions);
    }
    (state, all)
}

fn want() -> Event {
    Event::Want { camera: Camera::Granted }
}

#[test]
fn the_phones_device_is_its_udid_without_dashes_before_its_name() {
    let devices = vec![
        device("00008140001E3C840E8B001C", "Phone"),
        device("00008160001074203A080036", "Phone"),
        CaptureDevice {
            unique_id: "cam".into(),
            model_id: "UVC Camera".into(),
            name: "Phone".into(),
        },
    ];
    assert_eq!(
        pick("00008160-001074203A080036", "Phone", &devices).as_deref(),
        Some("00008160001074203A080036")
    );
    assert_eq!(
        pick("00008140-001e3c840e8b001c", "", &devices).as_deref(),
        Some("00008140001E3C840E8B001C")
    );
}

#[test]
fn a_name_picks_only_one_ios_device_with_it() {
    let one = vec![device("A", "Lawrence's iPhone"), device("B", "Spare")];
    assert_eq!(pick("00008140-1", "Lawrence's iPhone", &one).as_deref(), Some("A"));
    let two = vec![device("A", "iPhone"), device("B", "iPhone")];
    assert_eq!(pick("00008140-1", "iPhone", &two), None);
    let camera = vec![CaptureDevice {
        unique_id: "C".into(),
        model_id: "FaceTime".into(),
        name: "iPhone".into(),
    }];
    assert_eq!(pick("00008140-1", "iPhone", &camera), None);
    assert_eq!(pick("", "", &one), None);
}

#[test]
fn a_granted_camera_finds_starts_and_goes_live_on_the_first_frame() {
    let (state, actions) = run(&[
        (want(), 1_000),
        (Event::Found { unique_id: "U".into() }, 1_200),
        (Event::Frame, 2_000),
        (Event::Frame, 2_016),
    ]);
    assert_eq!(
        actions[0],
        vec![Action::FindDevice, Action::Deadline { at_ms: 1_000 + FIND_WAIT_MS }]
    );
    assert_eq!(
        actions[1],
        vec![
            Action::Start { unique_id: "U".into() },
            Action::Deadline { at_ms: 1_200 + FIRST_FRAME_WAIT_MS }
        ]
    );
    assert_eq!(actions[2], vec![Action::ShowLive]);
    assert!(actions[3].is_empty());
    assert_eq!(state.phase, Phase::Live);
}

#[test]
fn camera_not_asked_yet_asks_and_a_refusal_keeps_still_frames_until_allowed() {
    let not_asked = Event::Want { camera: Camera::NotDetermined };
    let (state, actions) = run(&[(not_asked, 0), (Event::CameraAnswered { granted: false }, 10)]);
    assert_eq!(actions[0], vec![Action::AskCamera]);
    assert!(actions[1].is_empty());
    assert_eq!((state.phase, state.reason.as_deref()), (Phase::Stills, Some("camera_denied")));
    let (same, none) = step(&state, &Event::Want { camera: Camera::Denied }, 999_999);
    assert!(none.is_empty());
    assert_eq!(same, state);
    let (next, find) = step(&state, &want(), 1_000_000);
    assert_eq!(next.phase, Phase::Finding);
    assert_eq!(find[0], Action::FindDevice);
}

/// macOS 27 with iOS 27.2: the device is listed, the stream never delivers ("valeria connection
/// not seen"). The pane stays on still frames and tries again only after a growing back-off.
#[test]
fn a_stream_with_no_frame_falls_back_and_backs_off() {
    let start = [(want(), 0), (Event::Found { unique_id: "U".into() }, 100)];
    let (state, _) = run(&start);
    let (early, nothing) = step(&state, &Event::Deadline, 100 + FIRST_FRAME_WAIT_MS - 1);
    assert!(nothing.is_empty());
    let (failed, stop) = step(&early, &Event::Deadline, 100 + FIRST_FRAME_WAIT_MS);
    assert_eq!(stop, vec![Action::Stop]);
    assert_eq!(failed.phase, Phase::Stills);
    assert_eq!(failed.reason.as_deref(), Some("no_frame"));
    let failed_at = 100 + FIRST_FRAME_WAIT_MS;
    assert_eq!(failed.retry_at_ms, Some(failed_at + RETRY_FIRST_MS));

    let (held, none) = step(&failed, &want(), failed_at + RETRY_FIRST_MS - 1);
    assert!(none.is_empty());
    let (again, find) = step(&held, &want(), failed_at + RETRY_FIRST_MS);
    assert_eq!(find[0], Action::FindDevice);
    let (twice, _) = step(&again, &Event::Deadline, failed_at + RETRY_FIRST_MS + FIND_WAIT_MS);
    assert_eq!(twice.reason.as_deref(), Some("no_capture_device"));
    assert_eq!(twice.failures, 2);
    let at = failed_at + RETRY_FIRST_MS + FIND_WAIT_MS;
    assert_eq!(twice.retry_at_ms, Some(at + 2 * RETRY_FIRST_MS));

    let mut many = twice;
    many.failures = 30;
    let (capped, _) = fail(&many, "no_frame", 0);
    assert_eq!(capped.retry_at_ms, Some(RETRY_MAX_MS));
}

#[test]
fn a_live_stream_that_stops_shows_stills_and_may_start_again_at_once() {
    let (live, _) =
        run(&[(want(), 0), (Event::Found { unique_id: "U".into() }, 1), (Event::Frame, 2)]);
    let (stopped, actions) = step(&live, &Event::Failed { why: "disconnected".into() }, 50);
    assert_eq!(actions, vec![Action::Stop, Action::ShowStills { reason: "disconnected".into() }]);
    assert_eq!(stopped.retry_at_ms, Some(50));
    let (_, find) = step(&stopped, &want(), 50);
    assert_eq!(find[0], Action::FindDevice);
}

#[test]
fn hiding_the_pane_stops_and_a_late_frame_or_deadline_changes_nothing() {
    let (live, _) =
        run(&[(want(), 0), (Event::Found { unique_id: "U".into() }, 1), (Event::Frame, 2)]);
    let (off, actions) = step(&live, &Event::Unwanted, 10);
    assert_eq!(actions, vec![Action::Stop, Action::ShowStills { reason: "unwanted".into() }]);
    assert_eq!(off.phase, Phase::Off);
    for late in [Event::Frame, Event::Deadline, Event::Failed { why: "x".into() }] {
        let (same, none) = step(&off, &late, 1_000_000);
        assert!(none.is_empty());
        assert_eq!(same, off);
    }
    let (finding, _) = run(&[(want(), 0)]);
    let (off, actions) = step(&finding, &Event::Unwanted, 5);
    assert_eq!((off.phase, actions), (Phase::Off, vec![Action::Stop]));
}

#[test]
fn a_back_off_outlives_hiding_the_pane() {
    let (finding, _) = run(&[(want(), 0)]);
    let (stills, _) = step(&finding, &Event::Deadline, FIND_WAIT_MS);
    let (hidden, none) = step(&stills, &Event::Unwanted, FIND_WAIT_MS + 1);
    assert!(none.is_empty());
    assert_eq!(hidden, stills);
}
