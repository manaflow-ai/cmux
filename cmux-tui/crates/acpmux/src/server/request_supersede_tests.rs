#![cfg(acpmux_tests_server)]
use super::super::in_flight::InFlight;
use super::*;
use std::sync::Arc;
use tokio::sync::Semaphore;

fn open(window: &str, generation: u64) -> Supersede {
    of("_acpmux/chats_window", Some(&json!({"window": window, "gen": generation}))).unwrap()
}

#[test]
fn only_a_windows_requests_with_a_generation_have_a_key() {
    assert!(of("_acpmux/chats_window", Some(&json!({"window": "w"}))).is_none());
    assert!(of("_acpmux/chats", Some(&json!({"window": "w", "gen": 1}))).is_none());
    let close = of("_acpmux/chats_window_close", Some(&json!({"window": "w", "gen": 3}))).unwrap();
    assert!(close.supersedes(&open("w", 2)));
    assert!(!close.supersedes(&open("w", 3)), "an equal generation is a resend");
    assert!(!close.supersedes(&open("other", 1)));
    assert_eq!(open("w", 2).answer, json!({"window": "w", "gen": 2, "stale": true}));
}

#[test]
fn a_newer_request_frees_the_older_ones_slots_and_answers_them() {
    let slots = Arc::new(Semaphore::new(4));
    let flights = InFlight::default();
    let mut tickets = Vec::new();
    for generation in 1..=3u64 {
        let slot = slots.clone().try_acquire_owned().unwrap();
        let ticket = flights.begin(&json!(generation), "_acpmux/chats_window", Some(slot), None);
        flights.supersedable(&ticket, open("w", generation));
        tickets.push(ticket);
    }
    let other = flights.begin(&json!(9), "_acpmux/chats_window", None, None);
    flights.supersedable(&other, open("x", 1));
    assert_eq!(slots.available_permits(), 1);

    let taken = flights.supersede(&open("w", 3));
    let mut ids: Vec<_> = taken.iter().map(|(id, ..)| id.clone()).collect();
    ids.sort_by_key(|id| id.as_u64());
    assert_eq!(ids, vec![json!(1), json!(2)]);
    assert_eq!(slots.available_permits(), 3, "the superseded asks' slots are free");
    assert!(taken.iter().all(|(_, _, _, answer)| answer["stale"] == true));
    // Their tasks are told to stop, and their own late answers are dropped.
    for ticket in &mut tickets[..2] {
        assert!(ticket.cancel.try_recv().is_ok());
        assert!(!flights.finish(ticket));
    }
    assert!(flights.finish(&tickets[2]), "the newest ask answers itself");
    assert!(flights.finish(&other), "another window's ask is untouched");
}
