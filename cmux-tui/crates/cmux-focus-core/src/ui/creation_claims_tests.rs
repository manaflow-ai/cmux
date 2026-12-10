use super::*;

#[test]
fn a_claim_holds_until_the_window_shows_its_workspace() {
    let mut claims = CreationKeyboardClaims::default();
    claims.claim(7, 1, Some(2.0), 3);
    assert!(claims.holds(7, true, Some("home"), 3, None));
    claims.made("w1", 2, 7);
    assert!(claims.holds(7, true, Some("w1"), 3, None), "another create's reply named it");
    claims.made("w1", 1, 7);
    assert!(claims.holds(7, true, Some("home"), 3, None));
    assert!(!claims.holds(7, true, Some("w1"), 3, None));
    assert!(claims.is_empty());
}

#[test]
fn the_persons_own_move_ends_a_claim_but_not_the_one_that_asked_for_it() {
    let mut claims = CreationKeyboardClaims::default();
    claims.claim(7, 1, Some(2.0), 3);
    assert!(claims.holds(7, true, None, 4, Some(2.0)), "the asking input's move ended it");
    assert!(!claims.person_acted(7, Some(2.0)));
    assert!(claims.person_acted(7, Some(2.5)));
    assert!(!claims.person_acted(7, Some(2.5)));
    claims.claim(7, 1, Some(2.0), 3);
    assert!(!claims.holds(7, true, None, 4, None));
    claims.claim(7, 1, Some(2.0), 3);
    assert!(!claims.holds(7, false, None, 3, None), "another window with its number");
}

#[test]
fn keys_are_kept_but_bindings_and_escape_go_on() {
    let mut claims = CreationKeyboardClaims::default();
    claims.claim(7, 1, None, 0);
    assert_eq!(claims.keeps(7, 0, false, false), Some(true));
    assert_eq!(claims.keeps(7, 36, false, false), Some(true));
    assert_eq!(claims.keeps(7, 48, false, true), Some(false));
    assert_eq!(claims.keeps(7, 0, true, false), Some(false));
    assert!(claims.take_ended().is_empty());
    assert_eq!(claims.keeps(7, ESCAPE, false, false), None);
    assert!(claims.is_empty());
    assert_eq!(claims.take_ended(), vec![EndedClaim { window: 7, kept: 2 }]);
}
