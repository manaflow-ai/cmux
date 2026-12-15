//! The refusal text table: each code has its own plain-words text, and no
//! code falls back to a generic "did not make this move".

use std::collections::HashSet;

use super::model::*;

#[test]
fn every_refusal_round_trips_and_has_its_own_text() {
    let mut texts = HashSet::new();
    for refusal in Refusal::ALL {
        assert_eq!(Refusal::from_code(refusal.as_str()), Some(refusal));
        let text = refusal.text();
        assert!(texts.insert(text), "{refusal} shares its text: {text}");
        assert_eq!(change_failure_text(refusal.as_str()), text);
        assert!(!text.to_lowercase().contains("did not make this move"), "{refusal}: {text}");
    }
    for failure in CHANGE_FAILURES {
        assert!(Refusal::from_code(failure).is_none());
        assert!(texts.insert(change_failure_text(failure)), "{failure} shares its text");
    }
}

#[test]
fn an_unknown_code_is_a_failure_not_a_refusal() {
    assert_eq!(Refusal::from_code("nope"), None);
    assert_eq!(change_failure_text("nope"), change_failure_text("failed"));
    assert_eq!(change_failure_text(""), change_failure_text("failed"));
}

#[test]
fn the_limits_the_text_names_are_the_reducers() {
    assert!(Refusal::InvalidTitle.text().contains(&format!("1 to {MAX_TITLE_CHARS}")));
    assert!(Refusal::Nesting.text().contains(&MAX_GROUP_DEPTH.to_string()));
}

/// The sidebar takes any number of sections and items: no refusal says it is
/// full (issue 74711: "The sidebar is full: 64 sections and 20,000 items at
/// most"), and an older daemon's `too_many` reads as a plain failure.
#[test]
fn no_refusal_says_the_sidebar_is_full() {
    for refusal in Refusal::ALL {
        assert!(!refusal.text().contains("full"), "{refusal}: {}", refusal.text());
    }
    assert_eq!(Refusal::from_code("too_many"), None);
    assert_eq!(change_failure_text("too_many"), change_failure_text("failed"));
}
