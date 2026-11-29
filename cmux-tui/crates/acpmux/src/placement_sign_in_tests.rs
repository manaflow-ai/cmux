use super::*;

const NOW: u64 = 1_000_000_000_000;
const MIN: u64 = 60_000;

fn ev(harness: &str, ago: u64, seen: Seen) -> Evidence {
    Evidence { harness: harness.into(), at: NOW - ago, seen, detail: format!("{seen:?}") }
}

#[test]
fn the_census_lists_only_harnesses_whose_newest_fresh_evidence_is_broken() {
    let v = census(
        [
            // Codex: a refused refresh token after a completed turn.
            ev("codex", 30 * MIN, Seen::Ready),
            ev("codex", 5 * MIN, Seen::Expired),
            // Claude: signed out once, then a turn completed.
            ev("claude", 20 * MIN, Seen::SignedOut),
            ev("claude", 2 * MIN, Seen::Ready),
            // Gemini: signed out, then credentials changed (a login).
            ev("gemini", 20 * MIN, Seen::SignedOut),
            ev("gemini", 10 * MIN, Seen::Changed),
            // Amp: signed out too long ago to keep a host out.
            ev("amp", FRESH_MS + MIN, Seen::SignedOut),
        ],
        NOW,
    );
    assert_eq!(v, json!({"codex": {"state": "expired", "ageMs": 5 * MIN, "detail": "Expired"}}));
}

#[test]
fn a_host_signed_out_for_the_harness_placed_is_broken_and_others_are_not() {
    let health = json!({"signIn": census([ev("codex", 5 * MIN, Seen::SignedOut)], NOW)});
    let why = broken(&health, "codex", 0).unwrap();
    assert_eq!(why, "codex is signed out here (seen 5 min ago: SignedOut)");
    assert_eq!(broken(&health, "claude", 0), None);
    assert_eq!(broken(&json!({}), "codex", 0), None);
}

#[test]
fn a_broken_sign_in_ages_out_with_the_reading_that_carried_it() {
    let health = json!({"signIn": {"codex": {"state": "expired", "ageMs": FRESH_MS - MIN}}});
    assert!(broken(&health, "codex", 0).unwrap().contains("has an expired sign-in"));
    // The peer's reading is two minutes old: the evidence is past FRESH_MS now.
    assert_eq!(broken(&health, "codex", 2 * MIN), None);
}

#[test]
fn a_long_detail_is_capped() {
    let mut e = ev("codex", MIN, Seen::Expired);
    e.detail = "x".repeat(1000);
    let v = census([e], NOW);
    assert_eq!(v["codex"]["detail"].as_str().unwrap().len(), DETAIL_CHARS);
}

/// A peer's reading keeps `signIn` through the trim every link applies, so this host's
/// placement sees the peer's broken sign-ins.
#[test]
fn a_peer_reading_keeps_its_sign_in_census() {
    let sign_in = census([ev("claude", MIN, Seen::SignedOut)], NOW);
    let trimmed =
        crate::peer_health::trim(json!({"cpus": 4, "signIn": sign_in.clone(), "uptimeSecs": 9}));
    assert_eq!(trimmed, json!({"cpus": 4, "signIn": sign_in}));
    assert!(broken(&trimmed, "claude", 0).is_some());
}
