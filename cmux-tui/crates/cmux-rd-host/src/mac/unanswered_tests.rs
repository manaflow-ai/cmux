use super::*;

const TEN: Duration = Duration::from_secs(10);

#[test]
fn an_unanswered_capture_with_the_grant_names_a_wedged_replayd() {
    // 2026-12-16: a Mac whose replayd hung in CoreMediaIO for 2 h with Screen Recording granted, and
    // every host leg captured 0 frames under a hint to check the grant.
    let granted = text(TEN, Some(true));
    assert!(granted.contains("replayd"), "{granted}");
    assert!(!granted.contains("is Screen Recording allowed"), "{granted}");
    assert!(text(TEN, Some(false)).contains("not granted"));
    assert!(text(TEN, None).contains("Screen Recording"));
}
