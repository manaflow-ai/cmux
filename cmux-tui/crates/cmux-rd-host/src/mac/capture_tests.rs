use super::*;

#[test]
fn a_frame_from_before_the_newest_exclusion_list_is_dropped() {
    // The stream opened with no list (generation 0); the app's first list is generation 1.
    assert!(frame_current(0, 0, 0, Some(5)));
    assert!(!frame_current(0, 0, 1, Some(5)), "the filter does not leave out list 1 yet");
    // List 1 took effect at mach 100: frames composited before it still show the windows.
    assert!(!frame_current(1, 100, 1, Some(99)));
    assert!(frame_current(1, 100, 1, Some(100)));
    assert!(frame_current(1, 100, 1, None), "no display time: the filter's generation decides");
    assert!(!frame_current(1, 100, 2, Some(200)), "a newer list is not applied yet");
}

#[test]
fn an_older_list_never_replaces_a_newer_on_a_stream() {
    let filter = FilterGen::new(0, 0);
    filter.applied(2, 300);
    filter.applied(1, 400);
    assert_eq!(filter.generation.load(Ordering::Acquire), 2);
    assert_eq!(filter.since_mach.load(Ordering::Acquire), 300);
    filter.applied(3, 500);
    assert_eq!(filter.generation.load(Ordering::Acquire), 3);
    assert_eq!(filter.since_mach.load(Ordering::Acquire), 500);
}

#[test]
fn a_session_starts_only_on_a_frame_filtered_with_the_newest_list() {
    let requested = requested_generation();
    let mut shared = Shared::default();
    assert!(!filtered_with_newest_list(&shared), "no frame yet");
    shared.newest_generation = requested;
    assert!(!filtered_with_newest_list(&shared), "still no frame");
    shared.dropped = true;
    assert!(!filtered_with_newest_list(&shared), "a dropped frame is not one");
}

#[test]
fn a_stop_from_the_menu_bar_ends_the_share() {
    let mut at = Vec::new();
    let ended = restart_allowed(STOPPED_BY_PERSON, "stopped", &mut at, Instant::now());
    assert_eq!(ended.unwrap_err().to_string(), "sharing was stopped from the macOS menu bar");
    assert!(at.is_empty());
}

#[test]
fn other_stops_restart_until_they_repeat_too_often() {
    let start = Instant::now();
    let mut at = Vec::new();
    for i in 0..MAX_RESTARTS as u64 {
        let now = start + Duration::from_secs(i);
        assert!(restart_allowed(-3821, "display changed", &mut at, now).is_ok());
    }
    let now = start + Duration::from_secs(MAX_RESTARTS as u64);
    let ended = restart_allowed(-3821, "display changed", &mut at, now).unwrap_err();
    assert_eq!(ended.to_string(), "the screen capture keeps stopping (display changed)");
    // Once the window has passed, a stop restarts again.
    let later = start + RESTART_WINDOW + Duration::from_secs(MAX_RESTARTS as u64);
    assert!(restart_allowed(-3821, "display changed", &mut at, later).is_ok());
}

#[test]
fn sizes_fit_the_decoder_and_stay_even() {
    assert_eq!(fit(3456, 2234, None), (3342, 2160));
    assert_eq!(fit(1920, 1080, Some(1280)), (1280, 720));
    assert_eq!(fit(1366, 768, None), (1366, 768));
}

#[test]
fn refresh_rates_round_and_zero_means_unknown() {
    assert_eq!(hz_to_fps(120.0), Some(120));
    assert_eq!(hz_to_fps(119.88), Some(120));
    assert_eq!(hz_to_fps(59.94), Some(60));
    assert_eq!(hz_to_fps(0.0), None);
    assert_eq!(hz_to_fps(f64::NAN), None);
    assert_eq!(hz_to_fps(500.0), Some(MAX_REFRESH_FPS));
    assert!(!raise_refresh_asked(false, None), "off by default");
    assert!(!raise_refresh_asked(false, Some(std::ffi::OsStr::new("0"))));
    assert!(raise_refresh_asked(false, Some(std::ffi::OsStr::new("1"))));
    assert!(raise_refresh_asked(true, None), "the setup line's opt-in");
}

#[test]
fn the_minimum_frame_interval_stays_clear_of_the_display_cadence() {
    let seconds = |t: CMTime| t.value as f64 / f64::from(t.timescale);
    // 60 fps on a 120 Hz panel: below two refreshes (16.67 ms), above one (8.33 ms).
    let at_60 = seconds(min_frame_interval(60));
    assert!(at_60 < 2.0 / 120.0 - 0.001 && at_60 > 1.0 / 120.0, "{at_60}");
    // At the refresh rate itself: below one refresh.
    assert!(seconds(min_frame_interval(120)) < 1.0 / 120.0 - 0.0005);
    assert!(seconds(min_frame_interval(0)) > 0.0);
    assert_eq!(min_frame_interval(1000).timescale, (MAX_REFRESH_FPS * 10) as i32);
}

#[test]
fn the_queue_depth_override_stays_in_screencapturekits_range() {
    assert_eq!(queue_depth(None, 60), QUEUE_DEPTH);
    assert_eq!(queue_depth(None, 120), QUEUE_DEPTH_HIGH_FPS);
    assert_eq!(queue_depth(Some("5"), 120), 5);
    assert_eq!(queue_depth(Some("6"), 60), 6);
    assert_eq!(queue_depth(Some(" 8 "), 60), 8);
    assert_eq!(queue_depth(Some("1"), 120), 3);
    assert_eq!(queue_depth(Some("99"), 60), 8);
    assert_eq!(queue_depth(Some("deep"), 60), QUEUE_DEPTH);
    assert_eq!(queue_depth(Some("deep"), 120), QUEUE_DEPTH_HIGH_FPS);
}

#[test]
fn the_refresh_raise_picks_the_fastest_mode_of_the_same_size() {
    let mode = |px: usize, pt: usize, hz: f64| ModeShape {
        pixels: (px, px / 2),
        points: (pt, pt / 2),
        hz,
    };
    let current = mode(1920, 1920, 60.0);
    let modes = [
        mode(1920, 1920, 60.0),
        mode(1920, 1920, 120.0),
        mode(1920, 1920, 100.0),
        // HiDPI at the same points (other pixels) and another size: not taken.
        mode(3840, 1920, 144.0),
        mode(2560, 2560, 240.0),
    ];
    assert_eq!(faster_mode(current, &modes), Some(1));
    // 59.94 or 60.5 against 60 is the same rate.
    assert_eq!(faster_mode(current, &[mode(1920, 1920, 59.94), mode(1920, 1920, 60.5)]), None);
    assert_eq!(faster_mode(mode(1920, 1920, 120.0), &modes), None);
    assert_eq!(faster_mode(current, &[]), None);
}

#[test]
fn exclusion_lists_are_sorted_unique_and_skip_zero() {
    assert_eq!(exclusion_list([456, 0, 123, 456]), vec![123, 456]);
    assert_eq!(exclusion_list([]), Vec::<u32>::new());
    assert!(exclusion_list([9, 3, 7]).binary_search(&7).is_ok());
}

#[test]
fn dirty_points_become_clamped_pixels() {
    let rect = to_pixels((10.0, 20.0, 5.0, 5.0), 2.0, (100, 100));
    assert_eq!(rect, Some(Rect { x: 20, y: 40, width: 10, height: 10 }));
    assert_eq!(to_pixels((60.0, 60.0, 10.0, 10.0), 2.0, (100, 100)), None);
}

#[test]
fn half_capture_is_off_by_default_and_halves_when_asked() {
    use std::ffi::OsStr;
    assert!(!capture_half_asked(None));
    assert!(!capture_half_asked(Some(OsStr::new("0"))));
    assert!(!capture_half_asked(Some(OsStr::new("yes"))));
    assert!(capture_half_asked(Some(OsStr::new("1"))));
    // Off: the same sizes as before.
    assert_eq!(fit_scaled(3024, 1964, None, false), (3024, 1964));
    assert_eq!(fit_scaled(3456, 2234, None, false), (3342, 2160));
    // On: half of the native size, even, aspect kept.
    assert_eq!(fit_scaled(3024, 1964, None, true), (1512, 982));
    assert_eq!(fit_scaled(1920, 1080, None, true), (960, 540));
    // A max_width already below half wins; above half, half wins.
    assert_eq!(fit_scaled(3024, 1964, Some(1280), true), (1280, 830));
    assert_eq!(fit_scaled(3024, 1964, Some(2560), true), (1512, 982));
    // Never below the smallest even picture.
    assert_eq!(fit_scaled(2, 2, None, true), (2, 2));
}

#[test]
fn an_unanswered_capture_with_the_grant_names_a_wedged_replayd() {
    // 2026-12-16: a Mac whose replayd hung in CoreMediaIO for 2 h with Screen Recording granted, and
    // every host leg captured 0 frames under a hint to check the grant.
    let granted = unanswered(Some(true));
    assert!(granted.contains("replayd"), "{granted}");
    assert!(!granted.contains("is Screen Recording allowed"), "{granted}");
    assert!(unanswered(Some(false)).contains("not granted"));
    assert!(unanswered(None).contains("Screen Recording"));
}
