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
/// 2026-12-09, word for word: Claude Code's weekly limit names the day of its reset. Unread, a
/// desktop chat on it was held a guessed hour, replayed into the limit and held again, over and
/// over ("i want acpmux/etc to stop spamming my account").
#[test]
fn parses_a_weekly_limit_reset_that_names_its_day() {
    let at = |y, mo, d, h, mi| {
        time::PrimitiveDateTime::new(
            time::Date::from_calendar_date(y, mo, d).unwrap(),
            time::Time::from_hms(h, mi, 0).unwrap(),
        )
        .assume_utc()
        .unix_timestamp_nanos() as u64
            / 1_000_000
    };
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
fn recovery_waits_for_the_active_model_or_a_shared_window() {
    use crate::claude_stdio::usage_limit_reached;
    let models = serde_json::json!({"windows": [
        {"id": "weekly_fable", "usedPercent": 100, "resetsAt": 900},
        {"id": "weekly_opus", "usedPercent": 100, "resetsAt": 600},
        {"id": "weekly_sonnet", "usedPercent": 50, "resetsAt": 800}
    ]});
    for (model, expected) in [
        // A named family: only its own week (and the shared windows) hold the chat.
        (Some("claude-fable-5"), Some(900_000)),
        (Some("Opus"), Some(600_000)),
        (Some("opus[1m]"), Some(600_000)),
        (Some("claude-sonnet-5"), None),
        (Some("sonnet[1m]"), None),
        (Some("haiku"), None),
        // Opus plans and Sonnet executes: the Opus week holds it.
        (Some("opusplan"), Some(600_000)),
        // No family named: any exhausted week may be the one it runs on.
        (Some("default"), Some(900_000)),
        (Some("unrelated"), Some(900_000)),
        (None, Some(900_000)),
    ] {
        let limits = limits_for_model(models.clone(), model);
        assert_eq!(usage_limit_reached(Some(&limits), 150), expected.is_some());
        assert_eq!(reset_at("usage limit", Some(&limits), 150_000), expected);
        assert!(!usage_limit_reached(Some(&limits), 900));
    }
    for id in ["session", "weekly", "primary", "secondary", "60m"] {
        let limits = limits_for_model(
            serde_json::json!({"windows": [
                {"id": "weekly_fable", "usedPercent": 100, "resetsAt": 900},
                {"id": id, "usedPercent": 100, "resetsAt": 300}
            ]}),
            Some("claude-opus-5"),
        );
        assert!(usage_limit_reached(Some(&limits), 150));
        assert_eq!(reset_at("usage limit", Some(&limits), 150_000), Some(300_000));
    }
}

#[test]
fn a_sonnet_week_holds_the_aliases_that_may_run_sonnet() {
    use crate::claude_stdio::usage_limit_reached;
    let sonnet = serde_json::json!({"windows": [
        {"id": "weekly_sonnet", "usedPercent": 100, "resetsAt": 800},
        {"id": "weekly_other", "usedPercent": 100, "resetsAt": 700}
    ]});
    for (model, expected) in [
        (Some("sonnet"), Some(800_000)),
        (Some("opusplan"), Some(800_000)),
        (Some("default"), Some(800_000)),
        (None, Some(800_000)),
        // A week of a family not on the list still holds every model.
        (Some("claude-opus-5"), Some(700_000)),
        (Some("fable"), Some(700_000)),
    ] {
        let limits = limits_for_model(sonnet.clone(), model);
        assert_eq!(usage_limit_reached(Some(&limits), 150), expected.is_some(), "{model:?}");
        assert_eq!(reset_at("usage limit", Some(&limits), 150_000), expected, "{model:?}");
    }
}
