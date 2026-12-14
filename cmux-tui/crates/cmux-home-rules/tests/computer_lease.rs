//! `ChiefComputerControlStore`'s and `ChiefComputerWiring`'s rules, pinned to the Swift behaviour
//! (`ChiefComputerControlTests`, `HomeChiefProfileViewTests` vectors).

use cmux_home_rules::call;
use cmux_home_rules::chief_settings::computer::Holder;
use cmux_home_rules::chief_settings::computer_lease::*;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("chief_settings.{name}"), &request).expect(name)
}

/// A store as Swift runs it: the table, a clock and the effects heard.
#[derive(Default)]
struct Store {
    lease: Option<Lease>,
    now: i64,
    effects: Vec<Effect>,
}

impl Store {
    fn state(&mut self) -> ControlState {
        let (lease, mut effects) = current(self.lease.take(), true, self.now);
        self.lease = lease;
        self.effects.append(&mut effects);
        state(self.lease.as_ref(), true).unwrap()
    }

    fn perform(&mut self, action: &str, reason: Option<&str>, by_person: bool) -> Value {
        let reply = op(
            "computerLeasePerform",
            json!({"lease": self.lease, "action": action, "reason": reason, "byPerson": by_person, "nowMs": self.now}),
        );
        self.lease = serde_json::from_value(reply["lease"].clone()).unwrap();
        let effects: Vec<Effect> = serde_json::from_value(reply["effects"].clone()).unwrap();
        self.effects.extend(effects);
        reply
    }

    fn note_input(&mut self) {
        if self.state().holder == Holder::Human {
            self.lease.as_mut().unwrap().last_human_ms = self.now;
        }
    }

    fn notifies(&self) -> usize {
        self.effects.iter().filter(|e| **e == Effect::Notify).count()
    }
}

#[test]
fn a_machine_nobody_changed_is_the_chiefs() {
    let mut store = Store::default();
    assert_eq!(store.state(), ControlState::chief(0));
    assert_eq!(
        store.perform("status", None, false)["state"],
        json!({"holder": "chief", "sinceMs": 0})
    );
    assert_eq!(state(None, false), None, "an unknown agent has no lease");
}

#[test]
fn the_chief_asks_the_person_and_ends_its_own_ask() {
    let mut store = Store { now: 1_700_000_000_000, ..Default::default() };
    let asked = store.perform("request_human", Some("  Sign in to Gmail \n"), false);
    assert_eq!(
        asked["state"],
        json!({"holder": "human", "sinceMs": 1_700_000_000_000i64, "reason": "Sign in to Gmail"})
    );
    assert_eq!(store.effects, [Effect::HumanRequested, Effect::Notify]);
    // The Chief may give back what it asked for.
    let back = store.perform("hand_back", None, false);
    assert_eq!(back["state"]["holder"], json!("chief"));
    assert_eq!(store.effects[2..], [Effect::AskEnded, Effect::Notify]);
}

#[test]
fn only_the_person_gives_back_what_the_person_took_over() {
    let mut store = Store { now: 5, ..Default::default() };
    assert_eq!(store.perform("take_over", None, false)["refusal"], json!("userOriginRequired"));
    store.perform("take_over", None, true);
    assert_eq!(store.state().holder, Holder::Human);
    let refused = store.perform("hand_back", None, false);
    assert_eq!(refused["refusal"], json!("userOriginRequired"));
    assert_eq!(store.state().holder, Holder::Human);
    // A Chief's ask while the person drives changes nothing.
    store.perform("request_human", Some("x"), false);
    assert_eq!(store.state().reason, None);
    store.perform("hand_back", None, true);
    assert_eq!(store.state(), ControlState::chief(5));
    // Handing back a Chief's lease is a no-op.
    let before = store.effects.len();
    store.perform("hand_back", None, false);
    assert_eq!(store.effects.len(), before);
}

#[test]
fn a_take_over_during_an_ask_keeps_since_and_clears_the_reason() {
    let mut store = Store { now: 100, ..Default::default() };
    store.perform("request_human", Some("Sign in"), false);
    store.now = 200;
    store.perform("request_human", Some("Again"), false);
    assert_eq!(store.state().reason.as_deref(), Some("Again"), "its own ask's reason updates");
    store.now = 300;
    store.perform("take_over", None, true);
    assert_eq!(store.state(), ControlState { holder: Holder::Human, since_ms: 100, reason: None });
    assert_eq!(store.effects.last(), Some(&Effect::Notify));
    assert!(store.effects.contains(&Effect::AskEnded));
}

#[test]
fn a_hold_on_a_machine_ends_ten_minutes_after_the_persons_last_input() {
    assert_eq!(LEASE_IDLE_MS, 600_000, "the Worker's LEASE_IDLE_MS");
    let idle = LEASE_IDLE_MS;
    let mut store = Store { now: 1_000_000, ..Default::default() };
    store.perform("take_over", None, true);
    assert_eq!(store.notifies(), 1);
    store.now += idle - 1;
    assert_eq!(store.state().holder, Holder::Human);
    store.note_input();
    let last_input = store.now;
    store.now += idle - 1;
    assert_eq!(store.state().holder, Holder::Human, "the input restarted the clock");
    assert_eq!(not_held(false, Some(&store.state())), Err(Refusal::HumanHasControl));
    assert_eq!(not_held(true, Some(&store.state())), Ok(()));
    store.now += 1;
    assert_eq!(not_held(false, Some(&store.state())), Ok(()));
    assert_eq!(store.state(), ControlState::chief(last_input + idle));
    assert_eq!(store.notifies(), 2, "observers hear it once");
    store.note_input();
    assert_eq!(store.state().holder, Holder::Chief, "a late input does not bring it back");
    store.perform("take_over", None, true);
    assert_eq!(store.state().since_ms, store.now);
}

#[test]
fn a_chiefs_ask_on_a_machine_expires_and_withdraws_its_notice() {
    let idle = LEASE_IDLE_MS;
    let mut store = Store { now: 1_000_000, ..Default::default() };
    store.perform("request_human", Some("Sign in"), false);
    store.now += idle;
    assert_eq!(store.state(), ControlState::chief(1_000_000 + idle));
    let ended = |s: &Store| s.effects.iter().filter(|e| **e == Effect::AskEnded).count();
    assert_eq!(ended(&store), 1);
    store.state();
    assert_eq!(ended(&store), 1, "only the read that ended it withdraws the notice");
    store.perform("request_human", Some("Sign in"), false);
    store.now += idle - 1;
    store.perform("take_over", None, true);
    store.now += idle - 1;
    assert_eq!(store.state().holder, Holder::Human, "the take-over counts as input");
}

#[test]
fn perform_reads_through_current_first() {
    // A lease that expired is stored back as the Chief's even by a status read.
    let lease = Lease {
        state: ControlState { holder: Holder::Human, since_ms: 0, reason: None },
        asked_by_chief: true,
        last_human_ms: 0,
    };
    let reply = op(
        "computerLeasePerform",
        json!({"lease": lease, "action": "status", "nowMs": LEASE_IDLE_MS}),
    );
    assert_eq!(reply["lease"]["state"], json!({"holder": "chief", "sinceMs": LEASE_IDLE_MS}));
    assert_eq!(reply["effects"], json!(["askEnded", "notify"]));
    // Agent leases never expire here.
    let (kept, effects) = current(Some(lease.clone()), false, 10 * LEASE_IDLE_MS);
    assert_eq!(kept, Some(lease));
    assert!(effects.is_empty());
}

#[test]
fn a_run_without_a_machine_or_with_an_unknown_action_is_refused() {
    let run = |machine: Value, action: Value, other: bool, knows: bool| {
        op(
            "computerLeaseRun",
            json!({"machine": machine, "action": action, "fromAnotherClient": other, "knows": knows}),
        )
    };
    assert_eq!(run(Value::Null, json!("status"), false, true)["refusal"], json!("noMachine"));
    assert_eq!(run(json!("vm one"), json!("status"), false, true)["refusal"], json!("noMachine"));
    assert_eq!(run(json!("vm_1"), json!("nope"), false, true)["refusal"], json!("badAction"));
    assert_eq!(
        run(json!("vm_1"), Value::Null, true, true)["refusal"],
        json!("badAction"),
        "the action before the client"
    );
    for action in ["take_over", "hand_back", "request_human"] {
        assert_eq!(run(json!("vm_1"), json!(action), true, true)["refusal"], json!("notHere"));
    }
    assert_eq!(
        run(json!(" vm_1\n"), json!("status"), true, false),
        json!({"machine": "vm_1", "action": "status"})
    );
    assert_eq!(
        run(json!("vm_1"), json!("request_human"), false, false)["refusal"],
        json!("noMachine")
    );
    assert_eq!(
        run(json!("vm_1"), json!("take_over"), false, false),
        json!({"machine": "vm_1", "action": "take_over"})
    );
}

#[test]
fn machine_keys_and_reasons() {
    assert_eq!(machine_key("  vm_AB-12\t").as_deref(), Some("vm_AB-12"));
    assert_eq!(machine_key(""), None);
    assert_eq!(machine_key("   "), None);
    assert_eq!(machine_key("vm.1"), None);
    assert_eq!(machine_key("vm/1"), None);
    assert_eq!(machine_key(&"a".repeat(128)).map(|k| k.len()), Some(128));
    assert_eq!(machine_key(&"a".repeat(129)), None);
    assert_eq!(
        machine_key("vmé1").as_deref(),
        Some("vmé1"),
        "Unicode letters count as Swift's alphanumerics"
    );
    assert_eq!(trimmed_reason(None), None);
    assert_eq!(trimmed_reason(Some(" \n ")), None);
    assert_eq!(trimmed_reason(Some(&"é".repeat(300))).map(|r| r.chars().count()), Some(200));
    assert_eq!(op("computerMachineKey", json!({"raw": " x "})), json!({"machine": "x"}));
    assert_eq!(op("computerTrimmedReason", json!({})), json!({"reason": null}));
}

#[test]
fn in_use_input_and_apply() {
    assert!(!in_use(None, 0));
    assert!(in_use(Some(1_000), 1_000 + USE_WINDOW_MS - 1));
    assert!(!in_use(Some(1_000), 1_000 + USE_WINDOW_MS));
    assert_eq!(input_match("vm-lease", ["other", "VM-Lease"]), Some("VM-Lease"));
    assert_eq!(input_match("vm-x", ["VM-Lease"]), None);
    let human = |since| ControlState { holder: Holder::Human, since_ms: since, reason: None };
    let chief = ControlState::chief;
    // The Worker's since_ms only grows; 0 (a reset sandbox) always lands.
    assert!(apply_lands(None, &chief(5)));
    assert!(!apply_lands(Some(&human(9)), &chief(5)));
    assert!(apply_lands(Some(&human(9)), &chief(12)));
    assert!(!apply_lands(Some(&chief(12)), &chief(12)));
    assert!(apply_lands(Some(&human(20)), &chief(0)));
    assert!(apply_lands(Some(&human(9)), &chief(9)), "same since, other holder");
    assert_eq!(
        op("computerLeaseApply", json!({"known": human(9), "state": chief(5)})),
        json!({"lands": false})
    );
    assert_eq!(
        op("computerLeaseInUse", json!({"lastAutomatedMs": 0, "nowMs": 1})),
        json!({"inUse": true})
    );
}

#[test]
fn wiring_names_status_and_gone_machines() {
    assert_eq!(machine_name("conv-0123456789abcdef"), "Chief 89abcdef");
    assert_eq!(machine_name("short"), "Chief short");
    // HomeChiefProfileViewTests: before the first list nothing is gone; non-Cloud picks never are.
    let machines = vec!["vm_a".to_string()];
    assert!(!machine_gone("machine:vm_b", false, &machines));
    assert!(machine_gone("machine:vm_b", true, &machines));
    assert!(machine_gone("vm_b", true, &machines));
    assert!(!machine_gone("machine:vm_a", true, &machines));
    assert!(!machine_gone("machine:mac-mini", true, &machines));
    assert!(!machine_gone("local", true, &[]));
    assert_eq!(machine_status("provisioning"), "running");
    assert_eq!(machine_status("pausing"), "suspending");
    assert_eq!(machine_status("running"), "running");
    assert!(agent_acts(true, None));
    assert!(agent_acts(true, Some(Holder::Chief)));
    assert!(!agent_acts(true, Some(Holder::Human)));
    assert!(!agent_acts(false, Some(Holder::Chief)));
    let records = json!([
        {"id": "vm_dead", "title": "Chief 89abcdef", "status": "destroyed"},
        {"id": "vm_del", "title": "Chief 89abcdef", "status": "deleting"},
        {"id": "vm_other", "title": "Chief 00000000", "status": "running"},
        {"id": "vm_live", "title": "Chief 89abcdef", "status": "paused"},
        {"id": "vm_late", "title": "Chief 89abcdef", "status": "running"},
    ]);
    assert_eq!(
        op(
            "computerAttached",
            json!({"conversation": "conv-0123456789abcdef", "records": records})
        ),
        json!({"machine": "vm_live"})
    );
    assert_eq!(
        op("computerMachineName", json!({"conversation": "abc"})),
        json!({"name": "Chief abc"})
    );
    assert_eq!(
        op("computerMachineStatus", json!({"raw": "pausing"})),
        json!({"state": "suspending"})
    );
}
