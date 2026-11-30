//! Parity with the Swift app schedules and small decisions: AutoRetryTests, LateReplyBackoffTests,
//! DockBadgeTests, OpenPanelWarmGateTests, OpenPanelDefaultsTests, MadeAheadPanelStoreTests (the
//! decision parts), FirstFrameGateTests, GroupHoverCardSummaryTests and
//! ToastUndoStepWithoutToastTests case by case, plus golden cases (citing the Swift lines) for
//! the pieces no Swift test covers, every one through `ops::call` JSON.

use cmux_design_core::dialog::keys::{Button, Role, Spec};
use cmux_design_core::ops::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(name, &request).unwrap_or_else(|e| panic!("{name}: {e:?}"))
}

/// A state machine: each `step` runs its events on the state the last one left.
struct Machine {
    op: &'static str,
    state: Value,
}

impl Machine {
    fn new(op: &'static str) -> Self {
        Self { op, state: Value::Null }
    }

    fn with(op: &'static str, extra: Value) -> Self {
        let mut machine = Self::new(op);
        let reply = machine.step_with(extra, json!([]));
        assert!(reply["effects"].as_array().is_none_or(Vec::is_empty));
        machine
    }

    fn step_with(&mut self, extra: Value, events: Value) -> Value {
        let mut request = extra;
        if !self.state.is_null() {
            request["state"] = self.state.clone();
        }
        request["events"] = events;
        let reply = op(self.op, request);
        self.state = reply["state"].clone();
        reply
    }

    fn step(&mut self, events: Value) -> Value {
        self.step_with(json!({}), events)
    }
}

fn kinds(effects: &Value) -> Vec<&str> {
    effects.as_array().unwrap().iter().map(|e| e["kind"].as_str().unwrap()).collect()
}

// MARK: AutoRetryTests (CmuxNextDesignTests/AutoRetryTests.swift)

fn retry() -> Machine {
    Machine::with("app.autoRetry", json!({"backoff": {"initial": 1, "maximum": 4, "jitter": 0}}))
}

fn attempts(reply: &Value) -> usize {
    kinds(&reply["effects"]).iter().filter(|&&k| k == "attempt").count()
}

#[test]
fn a_failure_retries_after_the_backoff_with_no_button_and_no_line() {
    let mut r = retry();
    let reply = r.step(json!([{"kind": "failed"}]));
    assert_eq!(reply["state"]["isFailing"], true);
    assert_eq!(reply["state"]["showsNotice"], false, "nothing shows at first");
    assert_eq!(attempts(&r.step(json!([{"kind": "advance", "seconds": 1}]))), 1);
    let reply = r.step(json!([{"kind": "failed"}, {"kind": "advance", "seconds": 1}]));
    assert_eq!(attempts(&reply), 0, "the second spacing is longer (2 s)");
    assert_eq!(attempts(&r.step(json!([{"kind": "advance", "seconds": 1}]))), 1);
}

#[test]
fn the_quiet_line_shows_only_after_the_connection_bound() {
    let mut r = retry();
    r.step(json!([{"kind": "setInSight", "inSight": false}, {"kind": "failed"}]));
    let reply = r.step(json!([{"kind": "advance", "seconds": 9.999}]));
    assert_eq!(reply["state"]["showsNotice"], false);
    let reply = r.step(json!([{"kind": "advance", "seconds": 0.001}]));
    assert_eq!(reply["state"]["showsNotice"], true);
    assert_eq!(kinds(&reply["effects"]), ["showNotice"]);
    let reply = r.step(json!([{"kind": "succeeded"}]));
    assert_eq!(reply["state"]["showsNotice"], false);
    assert_eq!(reply["state"]["isFailing"], false);
}

#[test]
fn out_of_sight_arms_nothing_and_coming_back_tries_at_once() {
    let mut r = retry();
    assert_eq!(r.step(json!([{"kind": "failed"}]))["isScheduled"], true);
    let reply = r.step(json!([{"kind": "setInSight", "inSight": false}]));
    assert_eq!(reply["isScheduled"], false, "no retry timer while out of sight");
    assert_eq!(attempts(&r.step(json!([{"kind": "advance", "seconds": 30}]))), 0);
    let reply = r.step(json!([{"kind": "setInSight", "inSight": true}]));
    assert_eq!(attempts(&reply), 1, "one attempt at once when it shows again");
}

#[test]
fn a_success_stops_the_loop() {
    let mut r = retry();
    let reply = r.step(json!([{"kind": "failed"}, {"kind": "succeeded"}]));
    assert_eq!(reply["isScheduled"], false);
    let reply = r.step(json!([
        {"kind": "setInSight", "inSight": false},
        {"kind": "setInSight", "inSight": true},
    ]));
    assert_eq!(attempts(&reply), 0, "a load that works is not retried when it shows again");
}

#[test]
fn a_fresh_auto_retry_uses_the_swift_defaults() {
    // AutoRetry.swift's init: Backoff(initial: 1 s, maximum: 30 s, jitter: 0.3), quiet 10 s
    // (NoticeTiming.connectionQuiet).
    let reply = op("app.autoRetry", json!({}));
    let state = &reply["state"];
    assert_eq!(state["backoff"]["initial"], 1.0);
    assert_eq!(state["backoff"]["maximum"], 30.0);
    assert_eq!(state["backoff"]["jitter"], 0.3);
    assert_eq!(state["quiet"], 10.0);
    assert_eq!(state["inSight"], true);
    assert_eq!(op("app.constants", json!({}))["connectionQuiet"], 10.0);
}

// MARK: LateReplyBackoffTests (CmuxNextDaemonTests/LateReplyBackoffTests.swift)

#[test]
fn full_jitter_draws_below_the_capped_exponential_base() {
    let reply = op(
        "app.backoff",
        json!({"initial": 1, "maximum": 30, "fullJitter": true, "randoms": vec![0.999_999; 8]}),
    );
    let seconds: Vec<i64> =
        reply["waits"].as_array().unwrap().iter().map(|w| w.as_f64().unwrap() as i64).collect();
    assert_eq!(seconds, [0, 1, 3, 7, 15, 29, 29, 29]);
    let reply = op(
        "app.backoff",
        json!({"initial": 1, "maximum": 30, "fullJitter": true, "randoms": [0, 0, 0, 0, 0]}),
    );
    assert!(
        reply["waits"].as_array().unwrap().iter().all(|w| w == 0.0),
        "full jitter may re-send at once"
    );
}

#[test]
fn late_replies_are_spaced_by_capped_full_jitter() {
    let reply = op("app.backoff", json!({"initial": 1, "maximum": 30, "fullJitter": true}));
    assert_eq!(reply["backoff"]["full"], true);
    assert_eq!(reply["backoff"]["initial"], 1.0);
    assert_eq!(reply["backoff"]["maximum"], 30.0);
}

#[test]
fn backoff_defaults_and_clamps_match_backoff_init() {
    // Backoff.swift's init: 100 ms, ×2, 30 s, 20% jitter; a non-positive initial is 100 ms, a
    // maximum below the initial is the initial, a multiplier under 1 is 1, jitter clamps to 0...1.
    let reply = op("app.backoff", json!({"randoms": [0.5, 0.5, 0.5]}));
    let waits: Vec<f64> = serde_json::from_value(reply["waits"].clone()).unwrap();
    assert_eq!(waits, [0.1, 0.2, 0.4]);
    assert_eq!(reply["backoff"]["attempt"], 3);
    let reply = op(
        "app.backoff",
        json!({"initial": 0, "maximum": 0.05, "multiplier": 0.5, "jitter": 7, "randoms": [1.0]}),
    );
    let backoff = &reply["backoff"];
    assert_eq!((&backoff["initial"], &backoff["maximum"]), (&json!(0.1), &json!(0.1)));
    assert_eq!((&backoff["multiplier"], &backoff["jitter"]), (&json!(1.0), &json!(1.0)));
    assert_eq!(reply["waits"], json!([0.1]), "capped at the maximum");
    // Jitter at the bottom: never under initial × (1 − jitter).
    let reply = op("app.backoff", json!({"initial": 1, "jitter": 0.5, "randoms": [0]}));
    assert_eq!(reply["waits"], json!([0.5]));
}

// MARK: DockBadgeTests (CmuxNextDesignTests/DockBadgeTests.swift)

/// DockBadgeTests' FakeDock: every write counts; an equal label changes nothing.
#[derive(Default)]
struct FakeDock {
    shown: Option<String>,
    stored: Option<String>,
    writes: usize,
}

impl FakeDock {
    fn take(&mut self, reply: &Value) {
        for write in reply["writes"].as_array().unwrap() {
            self.writes += 1;
            let label = write["label"].as_str().map(str::to_owned);
            if label != self.stored {
                self.stored.clone_from(&label);
                self.shown = label;
            }
        }
    }

    fn remove_icon(&mut self) {
        self.shown = None;
    }
}

fn show(label: Option<&str>) -> Value {
    json!({"kind": "show", "label": label})
}

fn return_of_the_icon() -> Value {
    json!([{"kind": "policy", "policy": "accessory"}, {"kind": "policy", "policy": "regular"}])
}

#[test]
fn the_badge_comes_back_with_the_dock_icon() {
    let (mut badge, mut dock) = (Machine::new("app.dockBadge"), FakeDock::default());
    dock.take(&badge.step(json!([show(Some("7"))])));
    assert_eq!(dock.shown.as_deref(), Some("7"));
    dock.remove_icon();
    dock.take(&badge.step(return_of_the_icon()));
    assert_eq!(dock.shown.as_deref(), Some("7"), "the Dock icon came back without its badge");
}

#[test]
fn a_count_change_while_the_icon_is_away_shows_when_it_returns() {
    let (mut badge, mut dock) = (Machine::new("app.dockBadge"), FakeDock::default());
    dock.take(&badge.step(json!([show(Some("2"))])));
    dock.remove_icon();
    dock.take(&badge.step(json!([show(Some("3"))])));
    dock.take(&badge.step(return_of_the_icon()));
    assert_eq!(dock.shown.as_deref(), Some("3"));
}

#[test]
fn an_equal_count_writes_nothing() {
    let (mut badge, mut dock) = (Machine::new("app.dockBadge"), FakeDock::default());
    dock.take(&badge.step(json!([show(Some("4")), show(Some("4"))])));
    assert_eq!(dock.writes, 1);
}

#[test]
fn no_badge_stays_none_when_the_icon_returns() {
    let (mut badge, mut dock) = (Machine::new("app.dockBadge"), FakeDock::default());
    dock.take(&badge.step(json!([show(Some("1")), show(None)])));
    dock.remove_icon();
    dock.take(&badge.step(return_of_the_icon()));
    assert_eq!(dock.shown, None);
    assert_eq!(dock.writes, 2, "a return with no badge wrote to the Dock");
}

#[test]
fn the_unread_label_is_the_count_when_on_and_above_zero() {
    // NotificationCenterService+Lookup.swift:82.
    assert_eq!(op("app.dockBadgeLabel", json!({"enabled": true, "count": 3})), "3");
    assert_eq!(op("app.dockBadgeLabel", json!({"enabled": true, "count": 0})), Value::Null);
    assert_eq!(op("app.dockBadgeLabel", json!({"enabled": false, "count": 3})), Value::Null);
}

// MARK: OpenPanelWarmGateTests (CmuxNextDesignTests/OpenPanelWarmGateTests.swift)

fn gate(running: bool, on_console: bool, idle: bool) -> Value {
    op(
        "app.openPanelWarmCheck",
        json!({"appIsRunning": running, "sessionIsOnConsole": on_console, "personIsIdle": idle}),
    )
}

#[test]
fn a_running_app_off_the_console_session_never_warms() {
    assert_eq!(gate(true, false, true)["check"]["kind"], "never");
}

#[test]
fn a_process_that_never_ran_the_event_loop_never_warms() {
    assert_eq!(gate(false, true, true)["check"]["kind"], "never");
}

#[test]
fn on_the_console_a_pause_warms_and_input_waits() {
    assert_eq!(gate(true, true, true)["check"], json!({"kind": "ready"}));
    assert_eq!(gate(true, true, false)["check"], json!({"kind": "busy"}));
}

#[test]
fn the_gate_reads_no_more_than_it_needs() {
    assert_eq!(gate(true, false, true)["reads"], json!(["running", "console"]));
    assert_eq!(gate(false, false, false)["reads"], json!(["running"]));
    assert_eq!(gate(true, true, true)["reads"], json!(["running", "console", "idle"]));
}

#[test]
fn the_console_holder_is_the_session_on_the_console() {
    fn session(name: &str, uid: i64, on_console: bool, login_done: bool) -> Value {
        json!({
            "kCGSSessionUserNameKey": name,
            "kCGSSessionUserIDKey": uid,
            "kCGSSessionOnConsoleKey": on_console,
            "kCGSessionLoginDoneKey": login_done,
        })
    }
    let holder = |sessions: Vec<Value>| op("app.consoleHolderUid", json!({"sessions": sessions}));
    let pool = vec![
        session("cmuxci-gui-03", 5103, false, true),
        session("cmuxci-gui-01", 5101, false, true),
    ];
    let mut with_cmux = pool.clone();
    with_cmux.push(session("cmux", 502, true, true));
    assert_eq!(holder(with_cmux), 502);
    assert_eq!(holder(pool), Value::Null, "only background sessions: the login window");
    assert_eq!(holder(vec![session("cmux", 502, true, false)]), Value::Null);
    assert_eq!(holder(vec![session("loginwindow", 0, true, true)]), Value::Null);
    assert_eq!(holder(vec![]), Value::Null);
}

#[test]
fn the_person_is_idle_after_a_second_outside_a_tracking_loop() {
    // OpenPanelWarmGate.swift personPausedOutsideTrackingLoop: ≥ 1 s since input, default mode;
    // an inactive app (no input time) counts as idle.
    let idle = |seconds: Value, default_mode: bool| {
        op(
            "app.personIsIdle",
            json!({"secondsSinceInput": seconds, "runLoopModeIsDefault": default_mode}),
        )
    };
    assert_eq!(idle(json!(1.0), true), true);
    assert_eq!(idle(json!(0.999), true), false);
    assert_eq!(idle(json!(5), false), false);
    assert_eq!(idle(Value::Null, true), true);
}

// MARK: OpenPanelDefaultsTests (CmuxNextDesignTests/OpenPanelDefaultsTests.swift)

#[test]
fn a_panel_with_no_prompt_has_no_defaults() {
    assert_eq!(op("app.openPanelDefaults", json!({})), Value::Null);
}

#[test]
fn a_working_panel_gets_its_own_texts_back_on_reuse() {
    let defaults = op("app.openPanelDefaults", json!({"prompt": "Open", "message": ""}));
    assert_eq!(defaults, json!({"prompt": "Open", "message": ""}));
    // A missing message is "" (OpenPanelDefaults.swift `?? ""`).
    assert_eq!(op("app.openPanelDefaults", json!({"prompt": "Open"})), defaults);
}

// MARK: MadeAheadPanelStoreTests (CmuxNextDesignTests/MadeAheadPanelStoreTests.swift)

/// The warm-up's first check: warmWhenIdle, then its 2 s pass.
fn fire(store: &mut Machine) -> Value {
    store.step(json!([{"kind": "warmWhenIdle"}, {"kind": "advance", "seconds": 2}]))
}

#[test]
fn a_warm_up_that_got_a_dead_panel_keeps_none_and_arms_no_other_warm_up() {
    let mut store = Machine::new("app.panelStore");
    assert_eq!(store.step(json!([{"kind": "warmWhenIdle"}]))["isWarming"], true);
    let reply = store.step(json!([{"kind": "advance", "seconds": 2}]));
    assert_eq!(kinds(&reply["effects"]), ["check"]);
    assert_eq!(reply["state"]["warmChecks"], 1, "the warm-up check never ran");
    let reply = store.step(json!([{"kind": "checked", "check": {"kind": "ready"}}]));
    assert_eq!(reply["effects"], json!([{"kind": "makePanel", "speculative": true}]));
    let reply = store.step(json!([{"kind": "made"}]));
    assert_eq!(kinds(&reply["effects"]), ["drop", "log"]);
    assert_eq!(reply["isMade"], false, "a panel whose view service never answered was kept");
    let reply = store.step(json!([{"kind": "warmWhenIdle"}]));
    assert_eq!(reply["isWarming"], false, "a warm-up that got a dead panel armed another one");
}

#[test]
fn a_click_after_a_dead_warm_up_gets_a_fresh_panel_and_keeps_it_when_it_works() {
    let mut store = Machine::new("app.panelStore");
    fire(&mut store);
    store.step(json!([{"kind": "checked", "check": {"kind": "ready"}}, {"kind": "made"}]));
    let reply = store.step(json!([{"kind": "click"}]));
    assert_eq!(reply["effects"], json!([{"kind": "makePanel", "speculative": false}]));
    let reply = store.step(json!([{"kind": "made", "prompt": "Open", "message": ""}]));
    assert_eq!(kinds(&reply["effects"]), ["keep", "handOut"]);
    assert_eq!(reply["isMade"], true, "a working panel made on the click was not kept");
    let reply = store.step(json!([{"kind": "click", "keptIsFree": true}]));
    assert_eq!(reply["effects"], json!([{"kind": "reuse", "prompt": "Open", "message": ""}]));
}

#[test]
fn a_dead_panel_from_a_click_is_not_kept_or_handed_out() {
    let mut store = Machine::new("app.panelStore");
    for _ in 0..2 {
        let reply = store.step(json!([{"kind": "click"}, {"kind": "made"}]));
        assert_eq!(kinds(&reply["effects"]), ["makePanel", "drop", "log", "handOutNone"]);
        assert_eq!(reply["isMade"], false);
    }
    assert_eq!(store.state["droppedPanels"], 2);
    let reply = store.step(json!([{"kind": "warmWhenIdle"}]));
    assert_eq!(reply["isWarming"], false, "a dead panel on the click still armed a warm-up");
}

#[test]
fn a_process_that_cannot_make_a_panel_makes_none_and_ends_the_warm_up() {
    let mut store = Machine::new("app.panelStore");
    fire(&mut store);
    let reply =
        store.step(json!([{"kind": "checked", "check": {"kind": "never", "reason": "test host"}}]));
    assert_eq!(
        reply["effects"],
        json!([{"kind": "log", "text": "open panel warm-up off: test host; each click makes its panel"}])
    );
    assert_eq!((&reply["isMade"], &reply["isWarming"]), (&json!(false), &json!(false)));
}

#[test]
fn a_running_app_off_the_console_session_makes_no_panel() {
    let mut store = Machine::new("app.panelStore");
    fire(&mut store);
    let check = gate(true, false, true)["check"].clone();
    let reply = store.step(json!([{"kind": "checked", "check": check}]));
    assert!(
        !kinds(&reply["effects"]).contains(&"makePanel"),
        "the warm-up made a panel off the console"
    );
    assert_eq!((&reply["isMade"], &reply["isWarming"]), (&json!(false), &json!(false)));
}

#[test]
fn a_warm_up_with_no_make_on_record_makes_no_panel() {
    // The history's refusal (OpenPanelMakeHistory stays in Swift) is handed in with the check.
    let mut store = Machine::new("app.panelStore");
    fire(&mut store);
    let reply = store.step(json!([{
        "kind": "checked", "check": {"kind": "ready"}, "refusal": "no make on record",
    }]));
    assert_eq!(
        reply["effects"],
        json!([{"kind": "log", "text": "open panel warm-up skipped: no make on record; the click makes its panel"}])
    );
    assert_eq!(store.state["warmChecks"], 1);
    let reply = store.step(json!([{"kind": "click"}]));
    assert_eq!(kinds(&reply["effects"]), ["makePanel"], "the click did not make its panel");
}

#[test]
fn a_busy_check_retries_each_second_ten_tries() {
    // MadeAheadPanelStore.swift warmWhenIdle: first check after 2 s, then 1 s apart while busy,
    // 10 tries in all.
    let constants = op("app.constants", json!({}));
    assert_eq!(constants["panelFirstCheck"], 2.0);
    assert_eq!(constants["panelBusyRetry"], 1.0);
    assert_eq!(constants["panelTries"], 10);
    let mut store = Machine::new("app.panelStore");
    let mut checks = kinds(&fire(&mut store)["effects"]).len();
    for _ in 0..12 {
        store.step(json!([{"kind": "checked", "check": {"kind": "busy"}}]));
        let reply = store.step(json!([{"kind": "advance", "seconds": 1}]));
        checks += kinds(&reply["effects"]).len();
    }
    assert_eq!(checks, 10);
    assert_eq!(store.step(json!([]))["isWarming"], false);
}

// MARK: FirstFrameGateTests (CmuxNextAppTests/FirstFrameGateTests.swift)

fn ran(reply: &Value) -> Vec<String> {
    reply["effects"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| e["kind"] == "run")
        .map(|e| e["id"].as_str().unwrap().to_owned())
        .collect()
}

fn work(id: &str) -> Value {
    json!({"kind": "whenOpen", "waiter": {"kind": "work", "id": id}})
}

#[test]
fn work_waits_for_the_first_frame_then_runs_once_in_order() {
    let mut gate = Machine::new("launch.firstFrameGate");
    assert!(ran(&gate.step(json!([work("updater"), work("warm-ups")]))).is_empty());
    let reply = gate.step(json!([{"kind": "open"}, {"kind": "open"}]));
    assert_eq!(ran(&reply), ["updater", "warm-ups"]);
    assert_eq!(ran(&gate.step(json!([work("late")]))), ["late"]);
}

#[test]
fn a_launch_with_no_window_still_runs_the_work_after_the_backstop() {
    let mut gate = Machine::new("launch.firstFrameGate");
    let reply = gate.step(json!([work("w"), {"kind": "armBackstop", "seconds": 3}]));
    assert!(ran(&reply).is_empty());
    let reply = gate.step(json!([{"kind": "advance", "seconds": 3}]));
    assert_eq!(reply["state"]["isOpen"], true);
    assert_eq!(ran(&reply), ["w"]);
}

#[test]
fn a_hold_runs_its_work_after_the_gate_opens_not_inside_it_and_run_now_runs_it_once() {
    let mut hold = Machine::new("launch.firstFrameHold");
    let run = |id: &str, gate: &str| json!({"kind": "run", "id": id, "gate": gate});
    assert_eq!(ran(&hold.step(json!([run("no gate", "none")]))), ["no gate"], "no gate: at once");
    let reply = hold.step(json!([run("host", "closed"), run("second", "closed")]));
    assert!(ran(&reply).is_empty(), "ahead of the first frame");
    assert_eq!(reply["effects"], json!([{"kind": "drop", "id": "second"}]));
    assert!(ran(&hold.step(json!([{"kind": "gateOpened"}]))).is_empty(), "inside the completion");
    let reply = hold.step(json!([{"kind": "runNow"}, {"kind": "runNow"}]));
    assert_eq!(ran(&reply), ["host"], "runNow: the held work once");
    assert_eq!(ran(&hold.step(json!([run("open gate", "open")]))), ["open gate"]);
}

#[test]
fn the_first_frame_cancels_the_backstop() {
    let mut gate = Machine::new("launch.firstFrameGate");
    let reply = gate.step(json!([
        work("w"),
        {"kind": "armBackstop", "seconds": 3},
        {"kind": "open"},
        {"kind": "advance", "seconds": 3},
    ]));
    assert_eq!(ran(&reply), ["w"]);
    assert_eq!(reply["state"]["backstopAtNs"], Value::Null);
}

#[test]
fn a_held_work_runs_at_the_commit_after_the_gate_opens() {
    // FirstFrameGate.swift FirstFrameHold.run(after:): the gate's open schedules the held work
    // for the next frame commit (AfterFrameCommit), not inside the open.
    let mut hold = Machine::new("launch.firstFrameHold");
    hold.step(json!([{"kind": "run", "id": "host", "gate": "closed"}]));
    assert!(ran(&hold.step(json!([{"kind": "commit"}]))).is_empty(), "a commit before the open");
    let reply = hold.step(json!([{"kind": "gateOpened"}, {"kind": "commit"}, {"kind": "commit"}]));
    assert_eq!(ran(&reply), ["host"]);
}

#[test]
fn after_open_steps_run_one_per_frame_commit_with_their_marks() {
    // FirstFrameGate.swift afterOpen(stop:mark:_:) / runOnePerPass: each step at its own commit,
    // marked after_open.NAME_start / _done; a stopped chain runs no more.
    let mut gate = Machine::new("launch.firstFrameGate");
    let steps = |id: &str, steps: &[&str], marked: bool| json!({"kind": "whenOpen", "waiter": {"kind": "steps", "id": id, "steps": steps, "marked": marked}});
    let reply = gate.step(json!([
        steps("a", &["sidebar", "palette"], true),
        steps("b", &["x", "y", "z"], false),
        steps("empty", &[], false),
        {"kind": "open"},
    ]));
    assert_eq!(reply["effects"], json!([]), "the first step waits on a commit");
    let reply = gate.step(json!([{"kind": "commit"}]));
    assert_eq!(
        reply["effects"],
        json!([
            {"kind": "mark", "name": "after_open.sidebar_start"},
            {"kind": "step", "id": "a", "index": 0, "step": "sidebar"},
            {"kind": "mark", "name": "after_open.sidebar_done"},
            {"kind": "step", "id": "b", "index": 0, "step": "x"},
        ])
    );
    let reply = gate.step(json!([{"kind": "commit", "stopped": ["b"]}]));
    assert_eq!(
        reply["effects"],
        json!([
            {"kind": "mark", "name": "after_open.palette_start"},
            {"kind": "step", "id": "a", "index": 1, "step": "palette"},
            {"kind": "mark", "name": "after_open.palette_done"},
        ])
    );
    assert_eq!(gate.step(json!([{"kind": "commit"}]))["effects"], json!([]));
    assert_eq!(gate.state["chains"], json!([]));
}

// MARK: LaunchFileReader (golden: CmuxNextDesign/Launch/LaunchFileReader.swift:59-60)

#[test]
fn the_launch_reads_a_file_with_a_size_at_most_the_cap() {
    let verdict =
        |size: Value| op("launch.readVerdict", json!({"size": size, "maximumBytes": 16 << 20}));
    assert_eq!(
        verdict(json!(16 << 20)),
        json!({"reads": true, "skip": null}),
        "exactly at the cap"
    );
    assert_eq!(verdict(json!(0)), json!({"reads": true, "skip": null}));
    assert_eq!(verdict(json!((16 << 20) + 1)), json!({"reads": false, "skip": "tooLarge"}));
    assert_eq!(verdict(Value::Null), json!({"reads": false, "skip": "noSize"}));
}

// MARK: FrameNoticeHold (golden: CmuxNextDesign/FrameNoticeHold.swift:108-119, :130-142)

fn view(id: &str, posts: bool, children: Value) -> Value {
    json!({"id": id, "postsNotices": posts, "children": children})
}

#[test]
fn the_hold_quiets_posting_views_skips_scroll_views_and_tracks_readers() {
    let tree = json!([view(
        "root",
        true,
        json!([
            view("quiet", false, json!([view("deep", true, json!([]))])),
            {"id": "scroll", "isScrollView": true, "postsNotices": true,
             "children": [view("inScroll", true, json!([]))]},
            {"id": "reader", "isReader": true, "postsNotices": true,
             "children": [view("inReader", true, json!([]))]},
        ])
    )]);
    let held = op("app.frameNoticeHold", json!({"roots": tree}));
    assert_eq!(held, json!({"held": ["root", "deep"], "readers": ["reader"]}));
    // No FrameNoticeReadersHosting above: no view counts as a reader; it is held like any other.
    let held = op("app.frameNoticeHold", json!({"roots": tree, "readersHosted": false}));
    assert_eq!(held, json!({"held": ["root", "deep", "reader", "inReader"], "readers": []}));
}

#[test]
fn a_reader_moved_by_an_ancestor_is_poked_and_one_that_resized_is_not() {
    let reader = |id: &str, frame: [f64; 4], in_window: [f64; 4]| json!({"id": id, "frame": frame, "inWindow": in_window});
    let readers = json!([
        reader("moved", [0., 0., 10., 10.], [5., 5., 10., 10.]),
        reader("resized", [0., 0., 10., 10.], [5., 5., 10., 10.]),
        reader("still", [0., 0., 10., 10.], [5., 5., 10., 10.]),
        reader("gone", [0., 0., 10., 10.], [5., 5., 10., 10.]),
    ]);
    let now = json!([
        reader("moved", [0., 0., 10., 10.], [9., 5., 10., 10.]),
        reader("resized", [0., 0., 12., 10.], [5., 5., 12., 10.]),
        reader("still", [0., 0., 10., 10.], [5., 5., 10., 10.]),
    ]);
    let noted = op("app.frameNoticeNote", json!({"readers": readers, "now": now}));
    assert_eq!(noted["onAncestorMove"], json!(["moved"]));
    assert_eq!(noted["readers"][0]["inWindow"], json!([9., 5., 10., 10.]));
    assert_eq!(noted["readers"][1]["frame"], json!([0., 0., 12., 10.]));
    assert_eq!(noted["readers"][3], readers[3], "a gone reader keeps its old rects");
    // Out of the window (CGRect.null) and back: a change in the window rect.
    let away = json!([{"id": "moved", "frame": [0., 0., 10., 10.], "inWindow": null}]);
    let noted = op("app.frameNoticeNote", json!({"readers": [readers[0].clone()], "now": away}));
    assert_eq!(noted["onAncestorMove"], json!(["moved"]));
}

// MARK: Quit (golden: CmuxNextDesign/Quit/QuitFlushOutcome.swift:22-28,
// QuitUnsavedParticipant.swift:27 and :37-43)

#[test]
fn a_quit_flush_shows_its_reason() {
    let reason = |result: Value| op("overlay.quitFlushReason", json!({"result": result}));
    assert_eq!(reason(json!({"kind": "saved"})), Value::Null);
    assert_eq!(reason(json!({"kind": "failed", "reason": "disk full"})), "disk full");
    assert_eq!(reason(json!({"kind": "timedOut"})), "Saving did not finish in time");
    let error = |error: Value| op("overlay.quitFlushErrorReason", json!({"error": error}));
    assert_eq!(error(json!({"kind": "conflict", "name": "notes.md"})), "notes.md changed on disk");
    assert_eq!(error(json!({"kind": "readOnly", "name": "a.txt"})), "a.txt is read-only");
    assert_eq!(error(json!({"kind": "failed", "message": "no space"})), "no space");
    assert_eq!(op("overlay.quitParticipantDeadline", json!({})), 3.0);
}

// Golden: QuitFlushOutcome.swift:22-28 (`reason`: saved none, failed its own words, timedOut
// `QuitFlushStrings.timedOut`) and :31-35 (the `quitFlush.KIND` keys); QuitUnsavedParticipant.swift
// :42-48 (`QuitFlushError.reason`: conflict and readOnly localized, failed verbatim).

#[test]
fn a_quit_flush_reason_names_its_localized_kind() {
    let kind = |result: Value| op("overlay.quitFlushReasonKind", json!({"result": result}));
    assert_eq!(kind(json!({"kind": "saved"})), Value::Null); // QuitFlushOutcome.swift:24
    assert_eq!(kind(json!({"kind": "failed", "reason": "disk full"})), Value::Null); // :25
    assert_eq!(kind(json!({"kind": "timedOut"})), "timedOut"); // :26, :34
    let error = |error: Value| op("overlay.quitFlushErrorReasonKind", json!({"error": error}));
    // QuitUnsavedParticipant.swift:44 and QuitFlushOutcome.swift:32
    assert_eq!(error(json!({"kind": "conflict", "name": "notes.md"})), "conflict");
    // QuitUnsavedParticipant.swift:45 and QuitFlushOutcome.swift:33
    assert_eq!(error(json!({"kind": "readOnly", "name": "a.txt"})), "readOnly");
    // QuitUnsavedParticipant.swift:46
    assert_eq!(error(json!({"kind": "failed", "message": "no space"})), Value::Null);
}

#[test]
fn a_quit_flush_reason_without_a_kind_is_shown_as_given() {
    // A kindless reason is the text the Swift side shows verbatim (QuitFlushOutcome.swift:25,
    // QuitUnsavedParticipant.swift:46); the English reason op agrees.
    let failed = json!({"kind": "failed", "reason": "disk full"});
    assert_eq!(op("overlay.quitFlushReasonKind", json!({"result": failed.clone()})), Value::Null);
    assert_eq!(op("overlay.quitFlushReason", json!({"result": failed})), "disk full");
    let error = json!({"kind": "failed", "message": "no space"});
    assert_eq!(
        op("overlay.quitFlushErrorReasonKind", json!({"error": error.clone()})),
        Value::Null
    );
    assert_eq!(op("overlay.quitFlushErrorReason", json!({"error": error})), "no space");
}

// MARK: ToastUndoStepWithoutToastTests (CmuxNextDesignTests/ToastUndoStepWithoutToastTests.swift)

fn attach(inverse: &str, filling: Option<u64>) -> Value {
    json!({"kind": "attach", "title": "Move", "manager": "w", "inverse": inverse, "filling": filling})
}

fn inverses(reply: &Value) -> Vec<Value> {
    reply["effects"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| e["kind"] == "runInverse")
        .cloned()
        .collect()
}

#[test]
fn a_step_without_a_toast_undoes_from_the_undo_stack() {
    let mut undos = Machine::new("toast.undoStep");
    let reply = undos.step(json!([attach("i1", None)]));
    assert_eq!(
        reply["effects"],
        json!([
            {"kind": "registered", "step": 1, "manager": "w", "side": "undo"},
            {"kind": "attached", "step": 1},
        ])
    );
    assert_eq!(reply["state"]["steps"][0]["toast"], Value::Null, "a move showed a toast");
    assert_eq!(reply["stacks"]["w"]["canUndo"], true);
    assert_eq!(reply["stacks"]["w"]["undoActionName"], "Move");
    let reply = undos.step(json!([{"kind": "undo", "manager": "w"}]));
    let ran = inverses(&reply);
    assert_eq!(ran.len(), 1);
    assert_eq!((&ran[0]["inverse"], &ran[0]["finishes"]), (&json!("i1"), &json!("w")));
    undos.step(json!([{"kind": "finished", "manager": "w"}]));
    let reply = undos.step(json!([{"kind": "undo", "manager": "w"}]));
    assert!(inverses(&reply).is_empty(), "the inverse ran twice");
}

#[test]
fn the_inverse_registered_during_undo_is_the_redo() {
    let mut undos = Machine::new("toast.undoStep");
    undos.step(json!([attach("toBottom", None)]));
    let reply = undos.step(json!([{"kind": "undo", "manager": "w"}]));
    let ran = inverses(&reply);
    assert_eq!(ran[0]["inverse"], "toBottom");
    let filling = ran[0]["filling"].as_u64().expect("an undo's inverse fills the redo step");
    // The inverse moves back, attaching its own inverse into the redo step.
    let reply =
        undos.step(json!([attach("toTop", Some(filling)), {"kind": "finished", "manager": "w"}]));
    assert!(!kinds(&reply["effects"]).contains(&"registered"), "the fill registered a second step");
    assert_eq!(reply["stacks"]["w"]["canRedo"], true);
    let reply = undos.step(json!([{"kind": "redo", "manager": "w"}]));
    assert_eq!(inverses(&reply)[0]["inverse"], "toTop");
    assert!(reply["state"]["steps"].as_array().unwrap().iter().all(|s| s["toast"].is_null()));
}

#[test]
fn a_pending_step_without_a_toast_is_filled_by_the_reply() {
    let mut undos = Machine::new("toast.undoStep");
    let reply = undos.step(json!([{"kind": "pending", "title": "Move", "manager": "w"}]));
    assert_eq!(reply["state"]["steps"][0]["toast"], Value::Null);
    let reply = undos.step(json!([
        {"kind": "fillPending", "step": 1, "title": "Move", "inverse": "u"},
        {"kind": "undo", "manager": "w"},
    ]));
    assert_eq!(inverses(&reply)[0]["inverse"], "u");
}

#[test]
fn an_undo_asked_before_the_reply_runs_when_the_reply_comes() {
    // ToastUndoStep.swift runBeforeReply / drain: the toast's Undo on a pending step queues it;
    // the fill runs it; a second press does nothing.
    let mut undos = Machine::new("toast.undoStep");
    undos.step(json!([{"kind": "pending", "title": "Move", "manager": "w", "toast": true}]));
    let reply =
        undos.step(json!([{"kind": "toastAction", "step": 1}, {"kind": "toastAction", "step": 1}]));
    assert_eq!(kinds(&reply["effects"]), ["dismissToast", "removeActions"]);
    assert_eq!(reply["state"]["queue"], json!([1]));
    let reply =
        undos.step(json!([{"kind": "fillPending", "step": 1, "title": "Move", "inverse": "u"}]));
    assert_eq!(
        reply["effects"],
        json!([{"kind": "runInverse", "step": 1, "inverse": "u", "filling": null, "finishes": null}])
    );
    let reply = undos.step(json!([{"kind": "isTop", "step": 1, "manager": "w"}]));
    assert_eq!(reply["effects"], json!([{"kind": "top", "step": 1, "isTop": false}]));
}

// MARK: GroupHoverCardSummaryTests (CmuxNextDesignTests/GroupHoverCardSummaryTests.swift)

const NOW: f64 = 1_800_000_000.0;

fn members() -> Value {
    json!([
        {"title": "api", "activity": "working", "unread": 2, "lastActivity": NOW - 600.0,
         "branch": "main", "ports": ":3000, :5173"},
        {"title": "web", "activity": "waiting", "lastActivity": NOW - 120.0, "branch": "feat-ui",
         "ports": ":3000"},
        {"title": "docs", "unread": 1, "branch": "main"},
    ])
}

fn card(title: &str, kind: &str, members: Value, options: Value) -> Value {
    op(
        "hover.groupSummary",
        json!({"title": title, "kind": kind, "members": members, "options": options, "now": NOW}),
    )
}

fn sections(card: &Value) -> Vec<&str> {
    card["blocks"].as_array().unwrap().iter().map(|b| b["section"].as_str().unwrap()).collect()
}

#[test]
fn the_default_card_summarizes_status_members_activity_branches_and_ports() {
    let card = card("Agents", "workspaceGroup", members(), json!({}));
    assert_eq!(card["title"], "Agents");
    assert_eq!(sections(&card), ["status", "members", "activity", "git", "ports"]);
    let blocks = &card["blocks"];
    assert_eq!(blocks[0]["lines"], json!(["Working: 1 \u{00B7} Waiting: 1 \u{00B7} Unread: 3"]));
    assert_eq!(blocks[0]["tone"], "attention");
    assert_eq!(
        blocks[1]["lines"],
        json!(["Workspaces: 3", "\u{2022} api", "\u{2022} web", "\u{2022} docs"])
    );
    assert_eq!(blocks[2]["lines"], json!(["Latest: web \u{00B7} 2m"]));
    assert_eq!(blocks[3]["lines"], json!(["Branches: main, feat-ui"]));
    assert_eq!(blocks[4]["lines"], json!(["Ports: :3000, :5173"]));
    // theViewShowsTheSummaryLines: `lines` is the title, then every block's lines.
    let mut lines = vec![json!("Agents")];
    for block in blocks.as_array().unwrap() {
        lines.extend(block["lines"].as_array().unwrap().iter().cloned());
    }
    assert_eq!(card["lines"], Value::Array(lines));
}

#[test]
fn a_member_with_no_title_lists_no_empty_line() {
    let card =
        card("Agents", "workspaceGroup", json!([{"title": "api"}, {"title": " "}]), json!({}));
    let block =
        card["blocks"].as_array().unwrap().iter().find(|b| b["section"] == "members").unwrap();
    assert_eq!(block["lines"], json!(["Workspaces: 2", "\u{2022} api"]));
}

#[test]
fn the_order_setting_picks_the_leading_part() {
    for (order, lead) in [("members", "members"), ("activity", "activity"), ("status", "status")] {
        let card = card("g", "workspaceGroup", members(), json!({"order": order}));
        let sections = sections(&card);
        assert_eq!(sections[0], lead);
        assert_eq!(sections.iter().collect::<std::collections::HashSet<_>>().len(), 5);
    }
}

#[test]
fn turned_off_parts_are_left_out() {
    let card = card("g", "workspaceGroup", members(), json!({"shown": ["members", "ports"]}));
    assert_eq!(sections(&card), ["members", "ports"]);
}

#[test]
fn a_long_group_lists_max_members_then_the_rest_as_more() {
    let many: Vec<Value> = (1..=12).map(|i| json!({"title": format!("ws-{i}")})).collect();
    let card = card("big", "tabGroup", json!(many), json!({"shown": ["members"], "maxMembers": 3}));
    assert_eq!(
        card["blocks"][0]["lines"],
        json!(["Tabs: 12", "\u{2022} ws-1", "\u{2022} ws-2", "\u{2022} ws-3", "+9 more"])
    );
}

#[test]
fn an_idle_group_says_all_idle_and_skips_empty_parts() {
    let card = card("quiet", "workspaceGroup", json!([{"title": "a"}, {"title": "b"}]), json!({}));
    assert_eq!(sections(&card), ["status", "members"]);
    assert_eq!(card["blocks"][0]["lines"], json!(["All idle"]));
    assert_eq!(card["blocks"][0]["tone"], "secondary");
}

#[test]
fn a_failed_member_turns_the_status_red() {
    let members =
        json!([{"title": "a", "activity": "failed"}, {"title": "b", "activity": "working"}]);
    let card = card("g", "workspaceGroup", members, json!({"shown": ["status"]}));
    assert_eq!(card["blocks"][0]["lines"], json!(["Working: 1 \u{00B7} Failed: 1"]));
    assert_eq!(card["blocks"][0]["tone"], "danger");
}

#[test]
fn status_indicator_states_map_to_the_cards_counts() {
    for (state, activity) in [
        ("idle", "idle"),
        ("success", "idle"),
        ("busy", "working"),
        ("working", "working"),
        ("waiting", "waiting"),
        ("error", "failed"),
    ] {
        assert_eq!(op("hover.groupActivity", json!({"state": state})), activity, "{state}");
    }
}

#[test]
fn ages_read_just_now_then_the_largest_whole_unit() {
    // GroupHoverCardSummary.swift:112 age(since:now:).
    let age = |seconds: f64| op("hover.groupAge", json!({"since": NOW - seconds, "now": NOW}));
    assert_eq!(age(59.9), "Just now");
    assert_eq!(age(-5.0), "Just now", "a date ahead of now");
    assert_eq!(age(60.0), "1m");
    assert_eq!(age(119.0), "1m");
    assert_eq!(age(3_600.0 * 5.0 + 59.0), "5h");
    assert_eq!(age(86_400.0 * 3.0), "3d");
    assert_eq!(age(604_800.0 * 2.0 + 1.0), "2w");
    let options = op("hover.groupOptions", json!({}));
    assert_eq!(options["options"]["maxMembers"], 8);
    assert_eq!(options["options"]["order"], "status");
    assert_eq!(options["maxMembersRange"], json!([1, 50]));
    assert_eq!(options["maxListed"], 4);
}

// MARK: Dialog answer and strings (golden: CmuxNextDesign/Dialog/CmuxDialogAnswer.swift:26-29,
// CmuxDialogStrings.swift:7-20)

#[test]
fn a_dismissed_dialog_answers_its_cancel_button() {
    let spec = Spec::with_buttons(vec![
        Button::new("keep", Role::Cancel),
        Button::new("go", Role::Default),
    ]);
    let values = json!({"name": {"text": "x"}});
    let answer = op("dialog.dismissed", json!({"spec": spec, "values": values}));
    assert_eq!(
        answer,
        json!({"button": "keep", "role": "cancel", "values": values, "isDismissal": true})
    );
    // A lone button is the cancel button (CmuxDialogSpec.swift:80-82).
    let spec = Spec::with_buttons(vec![Button::new("go", Role::Default)]);
    let answer = op("dialog.dismissed", json!({"spec": spec}));
    assert_eq!(
        answer,
        json!({"button": "go", "role": "default", "values": {}, "isDismissal": true})
    );
    // No cancel button: a synthetic "cancel".
    let spec = Spec::with_buttons(vec![
        Button::new("go", Role::Default),
        Button::new("more", Role::Normal),
    ]);
    let answer = op("dialog.dismissed", json!({"spec": spec}));
    assert_eq!(
        answer,
        json!({"button": "cancel", "role": "cancel", "values": {}, "isDismissal": true})
    );
}

#[test]
fn an_answer_reads_its_fields() {
    let answer = json!({
        "button": "go", "role": "default",
        "values": {"name": {"text": "x"}, "remember": {"bool": true}, "off": {"bool": false}},
    });
    let read = op(
        "dialog.answer",
        json!({"answer": answer, "fields": ["name", "remember", "off", "missing"]}),
    );
    assert_eq!(read["isCancel"], false);
    assert_eq!(read["isDismissal"], false);
    assert_eq!(read["text"], json!({"name": "x", "remember": null, "off": null, "missing": null}));
    assert_eq!(
        read["isOn"],
        json!({"name": false, "remember": true, "off": false, "missing": false})
    );
}

#[test]
fn the_dialog_strings_are_the_english_defaults() {
    let strings = op("dialog.strings", json!({"letter": "D", "origin": "example.com"}));
    assert_eq!(
        strings,
        json!({
            "ok": "OK", "cancel": "Cancel", "keyReturn": "Return", "keyEscape": "Escape",
            "keyCommand": "Command-D", "from": "From example.com",
        })
    );
    assert_eq!(op("dialog.strings", json!({}))["keyCommand"], Value::Null);
}
