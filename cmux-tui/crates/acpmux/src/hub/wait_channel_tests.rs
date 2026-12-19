use super::*;

fn at(status: SessionStatus) -> Facts {
    Facts { status: Some(status), ..Facts::default() }
}

#[test]
fn a_running_turn_wins_over_every_hold() {
    let f = Facts { person_hold: true, bg_tasks: 2, ..at(SessionStatus::Running) };
    assert_eq!(derive(&f), wc("running", "turn"));
    assert_eq!(derive(&at(SessionStatus::Waiting)), wc("waiting", "permission"));
}

#[test]
fn an_idle_chat_names_what_holds_it() {
    let idle = at(SessionStatus::Idle);
    assert_eq!(derive(&Facts { person_hold: true, ..idle.clone() }).on, "person-hold");
    assert_eq!(derive(&Facts { taken_over: true, ..idle.clone() }).on, "taken-over");
    let rate = derive(&Facts { rate_limited_until: Some(9), ..idle.clone() });
    assert_eq!((rate.state, rate.on, rate.until), ("held", "rate-limit", Some(9)));
    let parked =
        derive(&Facts { rate_parked_since: Some(5), rate_limited_until: Some(9), ..idle.clone() });
    assert_eq!((parked.on, parked.since), ("rate-parked", Some(5)));
    let cont = derive(&Facts { continuation_at: Some(77), ..idle.clone() });
    assert_eq!((cont.state, cont.on, cont.until), ("sleeping", "continuation", Some(77)));
    assert_eq!(derive(&Facts { waits_for_slot: true, ..idle.clone() }).on, "run-slot");
    let bg = derive(&Facts { bg_tasks: 3, ..idle.clone() });
    assert_eq!((bg.on, bg.count), ("bg-task", Some(3)));
    let hib = derive(&Facts { hibernated_since: Some(4), ..idle.clone() });
    assert_eq!((hib.state, hib.since), ("hibernated", Some(4)));
    assert_eq!(derive(&idle), wc("idle", "prompt"));
    assert_eq!(derive(&at(SessionStatus::Ready)), wc("ready", "prompt"));
}

#[test]
fn a_hold_outranks_a_continuation_and_a_continuation_outranks_hibernation() {
    let f = Facts {
        person_hold: true,
        continuation_at: Some(1),
        hibernated_since: Some(1),
        ..at(SessionStatus::Idle)
    };
    assert_eq!(derive(&f).on, "person-hold");
    let f = Facts { person_hold: false, ..f };
    assert_eq!(derive(&f).on, "continuation");
}

#[test]
fn the_wire_shape_is_camel_case_and_drops_empty_fields() {
    let v = serde_json::to_value(derive(&Facts {
        continuation_at: Some(12),
        ..at(SessionStatus::Idle)
    }))
    .unwrap();
    assert_eq!(v, serde_json::json!({"state": "sleeping", "on": "continuation", "until": 12}));
}

#[test]
fn off_unless_the_switch_says_on() {
    assert_eq!(super::super::cold_wake::env_flag(None), None);
    assert_eq!(ENV, "ACPMUX_WAIT_CHANNEL");
}
