use super::*;

#[test]
fn on_by_default_when_signed_in_unless_killed() {
    assert!(on_by_default(None, true));
    assert!(on_by_default(Some("1"), true));
    assert!(!on_by_default(None, false));
    for off in ["0", "off", "FALSE", " no "] {
        assert!(!on_by_default(Some(off), true), "{off}");
    }
}

#[test]
fn an_untargeted_chat_that_stays_here_says_why_and_the_fix() {
    for v1_off in [false, true] {
        assert_eq!(note_for(None, true, v1_off), None);
        assert_eq!(note_for(Some("1"), true, v1_off), None);
        for off in ["0", "off", " no "] {
            let killed = note_for(Some(off), true, v1_off).expect("the kill switch says why");
            assert!(killed.contains(&format!("{KILL_SWITCH}={}", off.trim())), "{killed}");
            assert!(note_for(Some(off), false, v1_off).unwrap().contains(KILL_SWITCH));
        }
        // Every case that stays here has a note; every case that goes to AutoCloud has none.
        for (kill, signed_in) in
            [(None, true), (None, false), (Some("0"), true), (Some("0"), false)]
        {
            assert_eq!(on_by_default(kill, signed_in), note_for(kill, signed_in, v1_off).is_none());
        }
    }
    let out = note_for(None, false, false).expect("signed out says why");
    assert!(out.contains("not signed in") && out.contains("`cmux autocloud login`"), "{out}");
    assert!(out.contains("`cmux login` does not carry over"), "{out}");
    // Cloud v1 off: signing in would only end in a refusal, so it is not offered as the fix.
    let off = note_for(None, false, true).expect("v1 off says why");
    assert!(off.contains("does not start AutoCloud machines") && !off.contains("login"), "{off}");
}

#[test]
fn api_words_name_the_backends() {
    assert_eq!(api_base("prod"), cmux_cloud_environment::PRODUCTION_API);
    assert_eq!(api_base(""), cmux_cloud_environment::PRODUCTION_API);
    assert_eq!(api_base("staging"), cmux_cloud_environment::STAGING_API);
    assert_eq!(api_base("https://example.test/"), "https://example.test");
}

#[test]
fn the_create_is_the_chat_start_size_and_says_who_started_it() {
    let p = serde_json::to_value(create_params("autocloud")).unwrap();
    assert_eq!(p["name"], "autocloud");
    assert_eq!(p["size"]["cpu"], 4);
    assert_eq!(p["size"]["memory_mb"], 16_384);
    assert_eq!(p["size"]["disk_mb"], 65_536);
    assert_eq!(p["origin"]["label"], "cmux autocloud");
    assert!(p.get("ttl_seconds").is_none());
}
