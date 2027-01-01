use super::*;

/// 2026-12-02, word for word: Antigravity's two quota errors name their reset as a
/// wait. Before, neither was read and the chat retried on its 60 s backoff until it parked.
#[test]
fn parses_antigravity_resets_in() {
    let claude = "Third-party quota reached. Please switch to Gemini models or upgrade your subscription to increase your limits. Resets in 4h25m5s.";
    assert_eq!(reset_at(claude, None, 1000), Some(1000 + (4 * 3600 + 25 * 60 + 5) * 1000));
    let gemini = "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 11m24s.";
    assert_eq!(reset_at(gemini, None, 1000), Some(1000 + (11 * 60 + 24) * 1000));
    assert_eq!(reset_at("quota reached. Resets in 2 hours, 5 minutes", None, 0), Some(7_500_000));
    assert_eq!(reset_at("quota reached. Resets in a while", None, 0), None);
    assert_eq!(reset_at("quota reached. Resets in 99999d", None, 0), None);
}

fn at(y: i32, mo: time::Month, d: u8, h: u8, mi: u8) -> u64 {
    time::PrimitiveDateTime::new(
        time::Date::from_calendar_date(y, mo, d).unwrap(),
        time::Time::from_hms(h, mi, 0).unwrap(),
    )
    .assume_utc()
    .unix_timestamp_nanos() as u64
        / 1_000_000
}

/// 2026-12-09, word for word: Claude Code's weekly limit names the day of its reset. Unread, a
/// desktop chat on it was held a guessed hour, replayed into the limit and held again, over and
/// over ("i want acpmux/etc to stop spamming my account").
#[test]
fn parses_a_weekly_limit_reset_that_names_its_day() {
    let now = at(2026, time::Month::December, 9, 12, 0);
    // 3pm PST on Dec 14 is 23:00Z.
    let reset = at(2026, time::Month::December, 14, 23, 0);
    let weekly = "You've hit your weekly limit · resets Dec 14 at 3pm (America/Los_Angeles)";
    assert_eq!(reset_at(weekly, None, now), Some(reset));
    assert_eq!(
        reset_at("You've hit your limit · resets Dec 14, 3pm (America/Los_Angeles)", None, now),
        Some(reset)
    );
    assert_eq!(
        reset_at(
            "You've hit your limit · resets December 14th at 3:00pm (America/Los_Angeles)",
            None,
            now
        ),
        Some(reset)
    );
    assert_eq!(
        reset_at("You've hit your weekly limit · resets Dec 14 at 3pm (UTC)", None, now),
        Some(at(2026, time::Month::December, 14, 15, 0))
    );
    assert_eq!(
        reset_at("You've hit your weekly limit · resets Dec 14 at 3pm (+01:00)", None, now),
        Some(at(2026, time::Month::December, 14, 14, 0))
    );
    // Across the new year.
    let late = at(2026, time::Month::December, 30, 12, 0);
    assert_eq!(
        reset_at("You've hit your weekly limit · resets Jan 2 at 9am (UTC)", None, late),
        Some(at(2027, time::Month::January, 2, 9, 0))
    );
    // A day too far to be a usage window, or no day at all, is no reset.
    assert_eq!(
        reset_at("You've hit your weekly limit · resets Jun 2 at 9am (UTC)", None, now),
        None
    );
    assert_eq!(
        reset_at("You've hit your weekly limit · resets Feb 31 at 9am (UTC)", None, now),
        None
    );
}

#[test]
fn weekly_limit_uses_the_reported_year() {
    use time::Month::{December, February, January};

    let now = at(2026, December, 31, 12, 0);
    let weekly = "You've hit your weekly limit · resets Jan 5, 2027 at 9am (UTC)";
    assert_eq!(reset_at(weekly, None, now), Some(at(2027, January, 5, 9, 0)));
    assert_eq!(reset_at("resets Jan 5, 2027 at 9am", None, now), Some(at(2027, January, 5, 9, 0)));
    assert_eq!(
        reset_at("resets Dec 31, 2026 at 11pm (-0800)", None, now),
        Some(at(2027, January, 1, 7, 0))
    );
    assert_eq!(
        reset_at("resets Jan 5, 2027 at 9am (America/Los_Angeles)", None, now),
        Some(at(2027, January, 5, 17, 0))
    );
    assert_eq!(
        reset_at("resets Jan 1, 2027 at 12:15am (+05:30)", None, now),
        Some(at(2026, December, 31, 18, 45))
    );
    assert_eq!(
        reset_at("resets Feb 29, 2028 at 12pm (UTC)", None, at(2028, February, 21, 0, 0)),
        Some(at(2028, February, 29, 12, 0))
    );
}

#[test]
fn weekly_limit_never_guesses_a_replacement_year() {
    use time::Month::{December, February};

    let now = at(2026, December, 31, 12, 0);
    for hint in [
        "resets Jan 5, 2026 at 9am (UTC)",
        "resets Jan 5, 2026 at 9am (-0800)",
        "resets Jan 5, 2028 at 9am (UTC)",
        "resets Dec 31, 2026 at 12pm (UTC)",
        "resets Feb 2, 2027 at 9am (UTC)",
        "resets Jan 5, 27 at 9am (UTC)",
        "resets Jan 5, 20270 at 9am (UTC)",
        "resets Jan 5, 2027at 9am (UTC)",
        "resets Jan 5, 2027 (UTC)",
        "resets Jan 5, 2027 at 13pm (UTC)",
        "resets Jan 5, 2027 at 9:60am (UTC)",
        "resets Jan 5, 2027 at 9:6am (UTC)",
        "resets Jan 5, 2027 at 9am PST",
        "resets Jan 5, 2027 at 9am (America/Los_Angeles",
        "resets Jan 5, 2027 at 9am (Unknown)",
    ] {
        assert_eq!(reset_at(hint, None, now), None, "{hint}");
    }
    assert_eq!(
        reset_at("resets Feb 29, 2027 at 9am (UTC)", None, at(2027, February, 21, 0, 0)),
        None
    );
}

#[test]
fn parses_router_claude_and_http_hints() {
    assert_eq!(reset_at("503 retry after 2401s", None, 1000), Some(2_402_000));
    assert_eq!(
        reset_at("usage limit|1760000000", None, 1_759_999_500_000),
        Some(1_760_000_000_000)
    );
    assert_eq!(reset_at("Retry-After: 2m", None, 1000), Some(121_000));
    assert_eq!(reset_at("Retry-After: 500 milliseconds", None, 1000), Some(1500));
    assert_eq!(reset_at("Retry-After: 999999999999999999d", None, 1000), None);
    assert_eq!(reset_at("Retry-After: 999999999999", None, 1000), None);
    assert_eq!(
        reset_at("You've hit your limit · resets 3pm", None, 12 * 3_600_000),
        Some(15 * 3_600_000)
    );
    assert_eq!(
        reset_at("You've hit your limit · resets 3pm", None, 16 * 3_600_000),
        Some(39 * 3_600_000)
    );
    let now = time::PrimitiveDateTime::new(
        time::Date::from_calendar_date(2026, time::Month::October, 30).unwrap(),
        time::Time::from_hms(12, 0, 0).unwrap(),
    )
    .assume_utc()
    .unix_timestamp_nanos() as u64
        / 1_000_000;
    assert_eq!(
        reset_at("You've hit your limit · resets 3pm (America/Los_Angeles)", None, now,),
        Some(now + 10 * 3_600_000)
    );
    assert_eq!(
        reset_at("You've hit your limit · resets 3pm (Europe/London)", None, now,),
        Some(now + 3 * 3_600_000)
    );
    let spring = time::PrimitiveDateTime::new(
        time::Date::from_calendar_date(2026, time::Month::March, 8).unwrap(),
        time::Time::from_hms(7, 30, 0).unwrap(),
    )
    .assume_utc()
    .unix_timestamp_nanos() as u64
        / 1_000_000;
    assert_eq!(
        reset_at("You've hit your limit · resets 12am (America/Los_Angeles)", None, spring,),
        Some(spring + 30 * 60_000)
    );
    let fall = time::PrimitiveDateTime::new(
        time::Date::from_calendar_date(2026, time::Month::November, 1).unwrap(),
        time::Time::from_hms(6, 30, 0).unwrap(),
    )
    .assume_utc()
    .unix_timestamp_nanos() as u64
        / 1_000_000;
    assert_eq!(
        reset_at("You've hit your limit · resets 3am (America/New_York)", None, fall,),
        Some(fall + 90 * 60_000)
    );
    let fall_back = time::PrimitiveDateTime::new(
        time::Date::from_calendar_date(2026, time::Month::November, 1).unwrap(),
        time::Time::from_hms(5, 45, 0).unwrap(),
    )
    .assume_utc()
    .unix_timestamp_nanos() as u64
        / 1_000_000;
    assert_eq!(
        reset_at("You've hit your limit · resets 1:30am (America/New_York)", None, fall_back,),
        Some(fall_back + 45 * 60_000)
    );
    assert_eq!(
        reset_at("You've hit your limit · resets 3pm (Europe/Berlin)", None, now,),
        Some(now + 2 * 3_600_000)
    );
    assert_eq!(reset_at("You've hit your limit · resets 3pm (€a)", None, now), None);
    let usage = serde_json::json!({
        "windows": [
            {"usedPercent": 100, "resetsAt": 1},
            {"usedPercent": 100, "resetsAt": 200},
            {"usedPercent": 100, "resetsAt": 300}
        ]
    });
    assert_eq!(reset_at("usage limit", Some(&usage), 150_000), Some(300_000));
    let far_usage = serde_json::json!({
        "windows": [{"usedPercent": 100, "resetsAt": 9_999_999_999u64}]
    });
    assert_eq!(reset_at("usage limit", Some(&far_usage), 0), None);
    assert_eq!(error_reset_at(Some(&serde_json::json!({"Retry-After":"2m"})), 1000), Some(121_000));
    assert_eq!(error_reset_at(Some(&serde_json::json!({"Retry-After":"500ms"})), 1000), Some(1500));
    assert_eq!(
        error_reset_at(Some(&serde_json::json!({"Retry-After":999999999999u64})), 1000),
        None
    );
    assert_eq!(
        error_reset_at(Some(&serde_json::json!({"details":{"Retry-After":"120"}})), 1000),
        Some(121_000)
    );
    assert_eq!(
        error_reset_at(
            Some(&serde_json::json!({"Retry-After":"Sun, 06 Nov 1994 08:49:37 GMT"})),
            784111000000
        ),
        Some(784111777000)
    );
    assert_eq!(
        reset_at(
            "limit",
            Some(&serde_json::json!({"windows":[{"usedPercent":100,"resetsAt":200}]})),
            0
        ),
        Some(200_000)
    );
}

#[test]
fn weekly_reset_takes_the_zone_next_to_the_clock() {
    let now = at(2026, time::Month::December, 31, 12, 0);
    let reset = at(2027, time::Month::January, 5, 17, 0);
    let inline = "weekly limit · resets Jan 5, 2027 at 9am (America/Los_Angeles) · Other (UTC)";
    assert_eq!(reset_at(inline, None, now), Some(reset));
    for zone in ["America/Los_Angeles", "-08:00", "-0800", "-8"] {
        let text = format!("weekly limit · resets Jan 5, 2027 at 9am ({zone})\nOther text (UTC)");
        assert_eq!(reset_at(&text, None, now), Some(reset), "{text}");
    }
}

#[test]
fn a_malformed_offset_cannot_supply_a_reset() {
    let now = at(2026, time::Month::December, 31, 12, 0);
    for zone in [
        "+-08:00",
        "--08",
        "++0800",
        "-+08:00",
        "+08:-30",
        "+08:+0",
        "+08:5",
        "+08:60",
        "+24:00",
        "+008",
        "0800",
        "",
        "America/Los_Angeles (UTC",
    ] {
        let text = format!("weekly limit · resets Jan 5, 2027 at 9am ({zone})");
        assert_eq!(reset_at(&text, None, now), None, "{text}");
    }
}

#[test]
fn a_dated_reset_cannot_shorten_a_full_usage_window() {
    let now = at(2026, time::Month::December, 31, 12, 0);
    let reset = at(2027, time::Month::January, 5, 17, 0);
    let saved = serde_json::json!({"windows": [
        {"usedPercent":100,"resetsAt":reset / 1000},
        {"usedPercent":99,"resetsAt":reset / 1000 + 3600}
    ]});
    for hint in
        ["9am (America/Los_Angeles)\nMore text (UTC)", "9am (+-08:00)", "9am (UTC)", "9am (-07:30)"]
    {
        let text = format!("weekly limit · resets Jan 5, 2027 at {hint}");
        assert_eq!(reset_at(&text, Some(&saved), now), Some(reset), "{text}");
    }
    // The existing Retry-After and undated clock paths retain precedence.
    assert_eq!(reset_at("weekly limit · retry after 60s", Some(&saved), now), Some(now + 60_000));
    assert_eq!(
        reset_at("weekly limit · resets 1pm (UTC)", Some(&saved), now),
        Some(now + 3_600_000)
    );
    let later = "weekly limit · resets Jan 5, 2027 at 10am (-0800)";
    assert_eq!(reset_at(later, Some(&saved), now), Some(reset + 3_600_000));
}

#[test]
fn the_reset_zone_can_wrap_across_text_blocks() {
    let now = at(2026, time::Month::December, 31, 12, 0);
    let reset = at(2027, time::Month::January, 5, 17, 0);
    let saved = serde_json::json!({"windows": [{"usedPercent":100,"resetsAt":reset / 1000}]});
    for date in ["Jan 5", "Jan 5, 2027"] {
        let clock = format!("weekly limit · resets {date} at 9am");
        for gap in ["", " ", "\t", "\n", "\r\n", "\n \n", "\u{a0}", " \r\n\t\u{2009}"] {
            for zone in ["America/Los_Angeles", "-08:00", "-0800"] {
                let text = format!("{clock}{gap}({zone})\nOther time (UTC)");
                assert_eq!(reset_at(&text, None, now), Some(reset), "{text:?}");
            }
        }
        // A later note or punctuation ends the clock. Only whitespace connects a zone.
        for tail in ["\nOther time (America/Los_Angeles)", ".\n(America/Los_Angeles)"] {
            let text = format!("{clock}{tail}");
            assert_eq!(reset_at(&text, None, now), Some(at(2027, time::Month::January, 5, 9, 0)));
        }
        for tail in ["(+-08:00)", "(America/Los_Angeles", "(Unknown)", "(-08:5)"] {
            let text = format!("{clock}\n{tail}\nOther time (UTC)");
            assert_eq!(reset_at(&text, None, now), None, "{text:?}");
            assert_eq!(reset_at(&text, Some(&saved), now), Some(reset), "{text:?}");
        }
        let earlier = format!("{clock}\n(UTC)");
        assert_eq!(reset_at(&earlier, Some(&saved), now), Some(reset));
        let later = format!("{clock}\r\n(-09:00)");
        assert_eq!(reset_at(&later, Some(&saved), now), Some(reset + 3_600_000));
    }
}
