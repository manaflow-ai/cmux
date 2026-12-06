use super::*;

fn begin(cargo: Cargo) -> Flow {
    let (flow, next) = reduce(
        None,
        Event::Begin {
            session: "s1".into(),
            direction: Direction::ToCloud,
            trigger: Trigger::Person,
            from: "This Mac".into(),
            to: String::new(),
            cargo,
            at_ms: 1_000,
        },
    );
    assert_eq!(next, Next::Go);
    flow.expect("a begin makes a flow")
}

fn step(flow: Flow, step: Step, at_ms: u64) -> (Flow, Next) {
    let (flow, next) = reduce(Some(flow), Event::Step { step, at_ms });
    (flow.expect("flow"), next)
}

#[test]
fn steps_run_forward_and_time_each() {
    let flow = begin(Cargo::default());
    let (flow, _) = step(flow, Step::Machine, 1_200);
    let (flow, _) = step(flow, Step::Sync, 2_000);
    // A step back or a repeat is ignored.
    let (flow, next) = step(flow, Step::Machine, 2_100);
    assert_eq!(next, Next::Ignore);
    assert_eq!(flow.step, Step::Sync);
    let (flow, _) = step(flow, Step::Commit, 3_000);
    let (flow, _) = reduce(Some(flow), Event::Live { at_ms: 4_500 });
    let flow = flow.expect("flow");
    let shown = view(&flow, 99_999);
    assert_eq!(shown.state, "live");
    assert_eq!(shown.elapsed_ms, 3_500);
    assert!(!shown.over_budget);
    assert_eq!(shown.runs_at, At::Cloud);
    let times: Vec<_> = shown.steps.iter().map(|s| (s.step, s.ms)).collect();
    assert_eq!(
        times,
        vec![
            (Step::Preflight, 200),
            (Step::Machine, 800),
            (Step::Sync, 1_000),
            (Step::Commit, 1_500)
        ]
    );
}

#[test]
fn cancel_before_freeze_stops_and_leaves_the_chat() {
    let flow = begin(Cargo::default());
    let (flow, _) = step(flow, Step::Sync, 1_500);
    assert!(view(&flow, 1_600).can_cancel);
    let (flow, next) = reduce(Some(flow), Event::Cancel { at_ms: 1_700 });
    assert_eq!(next, Next::Stop);
    let flow = flow.expect("flow");
    let shown = view(&flow, 5_000);
    assert_eq!(shown.state, "cancelled");
    assert_eq!(shown.runs_at, At::Local);
    assert_eq!(shown.elapsed_ms, 700);
}

#[test]
fn cancel_after_freeze_runs_out_and_says_finishing() {
    let flow = begin(Cargo::default());
    let (flow, _) = step(flow, Step::Freeze, 1_500);
    assert!(!view(&flow, 1_600).can_cancel);
    let (flow, next) = reduce(Some(flow), Event::Cancel { at_ms: 1_700 });
    assert_eq!(next, Next::Go);
    let flow = flow.expect("flow");
    let shown = view(&flow, 1_800);
    assert!(shown.finishing);
    assert!(!shown.can_cancel);
    let (flow, next) = step(flow, Step::Commit, 2_000);
    assert_eq!(next, Next::Go);
    assert!(flow.outcome.is_none());
}

#[test]
fn failure_before_landing_keeps_the_old_place_and_offers_retry() {
    let flow = begin(Cargo::default());
    let (flow, _) = step(flow, Step::Carry, 2_000);
    let (flow, _) =
        reduce(Some(flow), Event::Failed { reason: "link dropped".into(), at_ms: 2_500 });
    let flow = flow.expect("flow");
    let shown = view(&flow, 9_000);
    assert_eq!(shown.state, "failed");
    assert_eq!(shown.step, Step::Carry);
    assert_eq!(shown.runs_at, At::Local);
    assert!(shown.can_retry);
    assert_eq!(shown.reason.as_deref(), Some("link dropped"));
    // An ended move takes no more events but a new begin.
    let (flow, next) = reduce(Some(flow), Event::Step { step: Step::Commit, at_ms: 3_000 });
    assert_eq!(next, Next::Ignore);
    assert!(matches!(flow.expect("flow").outcome, Some(Outcome::Failed { .. })));
}

#[test]
fn failure_after_commit_is_at_the_new_place() {
    let flow = begin(Cargo::default());
    let (flow, _) = step(flow, Step::Attach, 2_000);
    let (flow, _) = reduce(Some(flow), Event::Failed { reason: "tab".into(), at_ms: 2_100 });
    assert_eq!(runs_at(&flow.expect("flow")), At::Cloud);
}

#[test]
fn chip_state_follows_steps_and_outcome() {
    let flow = begin(Cargo::default());
    assert_eq!(view(&flow, 1_100).chip_state, Some(ChipState::SettingUp));
    let (flow, _) = step(flow, Step::Machine, 1_200);
    assert_eq!(view(&flow, 1_300).chip_state, Some(ChipState::SettingUp));
    let (flow, _) = step(flow, Step::Sync, 1_400);
    assert_eq!(view(&flow, 1_500).chip_state, Some(ChipState::Copying));
    let (flow, _) = step(flow, Step::Freeze, 1_600);
    assert_eq!(view(&flow, 1_700).chip_state, Some(ChipState::Switching));
    let (failed_after_sync, _) =
        reduce(Some(flow.clone()), Event::Failed { reason: "drop".into(), at_ms: 1_800 });
    assert_eq!(view(&failed_after_sync.unwrap(), 1_900).chip_state, Some(ChipState::Partial));
    let (live, _) = reduce(Some(flow), Event::Live { at_ms: 1_900 });
    assert_eq!(view(&live.unwrap(), 2_000).chip_state, None);

    // Failure before Sync is plain Failed, not Partial.
    let (early_fail, _) =
        reduce(Some(begin(Cargo::default())), Event::Failed { reason: "vm".into(), at_ms: 1_100 });
    assert_eq!(view(&early_fail.unwrap(), 1_200).chip_state, Some(ChipState::Failed));

    // Moving back to this Mac: Capturing until Commit, then Restoring.
    let (back, _) = reduce(
        None,
        Event::Begin {
            session: "s2".into(),
            direction: Direction::ToLocal,
            trigger: Trigger::Person,
            from: "atlas".into(),
            to: "Studio".into(),
            cargo: Cargo::default(),
            at_ms: 1_000,
        },
    );
    let back = back.unwrap();
    let (back, _) = step(back, Step::Carry, 1_200);
    assert_eq!(view(&back, 1_300).chip_state, Some(ChipState::Capturing));
    let (back, _) = step(back, Step::Commit, 1_400);
    assert_eq!(view(&back, 1_500).chip_state, Some(ChipState::Restoring));
}

#[test]
fn over_budget_is_flagged_while_moving() {
    let flow = begin(Cargo::default());
    assert!(!view(&flow, 1_000 + BUDGET_MS).over_budget);
    assert!(view(&flow, 1_001 + BUDGET_MS).over_budget);
}

#[test]
fn carries_say_what_moves_truthfully() {
    let cargo = Cargo {
        turn_running: true,
        continues_turn: true,
        queued: 2,
        has_draft: true,
        branch: Some("lane/x".into()),
        dirty_files: 3,
    };
    let kinds: Vec<_> = carries(&cargo).iter().map(|c| (c.kind, c.how)).collect();
    assert_eq!(
        kinds,
        vec![
            ("history", How::Carried),
            ("turn", How::Continues),
            ("queue", How::Carried),
            ("draft", How::Carried),
            ("branch", How::Carried),
            ("changes", How::Carried),
        ]
    );
    let old = Cargo { turn_running: true, continues_turn: false, ..Cargo::default() };
    let flow = begin(old);
    assert!(view(&flow, 1_000).interrupts_turn);
    // Nothing to say beyond history for an idle clean chat.
    assert_eq!(carries(&Cargo::default()).len(), 1);
}

#[test]
fn step_names_are_the_wire_names() {
    for step in Step::ALL {
        let wire = serde_json::to_value(step).expect("serialize");
        assert_eq!(wire, serde_json::Value::String(step.name().into()));
    }
    assert!(Step::Sync.cancellable() && !Step::Freeze.cancellable());
}

fn busy() -> ChatState {
    ChatState { turn_running: true, turn_ms: 1_000, ..ChatState::default() }
}

#[test]
fn auto_moves_busy_chats_under_pressure_only() {
    let sleep = Signals { sleeping: true, ..Signals::default() };
    assert_eq!(
        auto(Mode::Auto, &busy(), &sleep),
        AutoDecision::ToCloud { reason: AutoReason::Sleep }
    );
    // An idle chat never moves, and Local or Cloud mode never asks.
    assert_eq!(auto(Mode::Auto, &ChatState::default(), &sleep), AutoDecision::Stay);
    assert_eq!(auto(Mode::Local, &busy(), &sleep), AutoDecision::Stay);
    let low = Signals { on_battery: true, battery_percent: Some(10), ..Signals::default() };
    assert_eq!(
        auto(Mode::Auto, &busy(), &low),
        AutoDecision::ToCloud { reason: AutoReason::LowBattery }
    );
    let charging = Signals { on_battery: false, battery_percent: Some(5), ..Signals::default() };
    assert_eq!(auto(Mode::Auto, &busy(), &charging), AutoDecision::Stay);
    let mem = Signals { memory: Pressure::Critical, ..Signals::default() };
    assert_eq!(
        auto(Mode::Auto, &busy(), &mem),
        AutoDecision::ToCloud { reason: AutoReason::Memory }
    );
    let disk = Signals { disk_free_bytes: Some(1 << 30), ..Signals::default() };
    assert_eq!(
        auto(Mode::Auto, &busy(), &disk),
        AutoDecision::ToCloud { reason: AutoReason::Disk }
    );
    let away = Signals { idle_ms: Some(rule::AWAY_MS), ..Signals::default() };
    assert_eq!(
        auto(Mode::Auto, &busy(), &away),
        AutoDecision::ToCloud { reason: AutoReason::Away }
    );
    let long = ChatState { turn_ms: rule::LONG_TURN_MS, ..busy() };
    assert_eq!(
        auto(Mode::Auto, &long, &Signals::default()),
        AutoDecision::ToCloud { reason: AutoReason::LongTurn }
    );
    let queued = ChatState { queued: 1, ..ChatState::default() };
    assert_eq!(
        auto(Mode::Auto, &queued, &sleep),
        AutoDecision::ToCloud { reason: AutoReason::Sleep }
    );
    let moving = ChatState { moving: true, ..busy() };
    assert_eq!(auto(Mode::Auto, &moving, &sleep), AutoDecision::Stay);
}

#[test]
fn auto_brings_back_only_its_own_moves_when_all_is_well() {
    let here = Signals { idle_ms: Some(5_000), ..Signals::default() };
    let parked = ChatState {
        at: At::Cloud,
        moved_by_auto: true,
        idle_ms: rule::BACK_IDLE_MS,
        ..ChatState::default()
    };
    assert_eq!(auto(Mode::Auto, &parked, &here), AutoDecision::Back);
    // The person put it there: it stays.
    let theirs = ChatState { moved_by_auto: false, ..parked };
    assert_eq!(auto(Mode::Auto, &theirs, &here), AutoDecision::Stay);
    // Busy, away, low or just idle a moment: it stays.
    assert_eq!(
        auto(Mode::Auto, &ChatState { turn_running: true, ..parked }, &here),
        AutoDecision::Stay
    );
    assert_eq!(
        auto(Mode::Auto, &parked, &Signals { idle_ms: Some(rule::PRESENT_MS), ..here }),
        AutoDecision::Stay
    );
    assert_eq!(auto(Mode::Auto, &parked, &Signals { idle_ms: None, ..here }), AutoDecision::Stay);
    let low =
        Signals { on_battery: true, battery_percent: Some(rule::BACK_BATTERY_PERCENT), ..here };
    assert_eq!(auto(Mode::Auto, &parked, &low), AutoDecision::Stay);
    assert_eq!(
        auto(Mode::Auto, &ChatState { idle_ms: 1_000, ..parked }, &here),
        AutoDecision::Stay
    );
    assert_eq!(
        auto(Mode::Auto, &parked, &Signals { memory: Pressure::Warn, ..here }),
        AutoDecision::Stay
    );
}

#[test]
fn evacuate_moves_local_started_chats_running_first() {
    let chat = |session: &str, at: At, started: bool, turn_running: bool| EvacuateChat {
        session: session.into(),
        at,
        started,
        turn_running,
        moving: false,
    };
    let chats = vec![
        chat("a", At::Local, true, false),
        chat("b", At::Cloud, true, false),
        chat("c", At::Local, false, false),
        chat("d", At::Local, true, true),
        EvacuateChat { moving: true, ..chat("e", At::Local, true, false) },
    ];
    let plan = evacuate(&chats, None);
    assert_eq!(plan.moves, vec!["d".to_string(), "a".to_string()]);
    let skipped: Vec<_> = plan.skipped.iter().map(|s| (s.session.as_str(), s.reason)).collect();
    assert_eq!(skipped, vec![("b", "alreadyCloud"), ("c", "notStarted"), ("e", "moving")]);
    assert_eq!(plan.parallel, 2);
    let picked = vec!["a".to_string()];
    let plan = evacuate(&chats, Some(&picked));
    assert_eq!(plan.moves, vec!["a".to_string()]);
    assert!(plan.skipped.is_empty());
}

#[test]
fn own_machine_is_never_shared() {
    let machine = |id: &str, sessions: &[&str], gone: bool| Machine {
        id: id.into(),
        sessions: sessions.iter().map(|s| s.to_string()).collect(),
        gone,
    };
    let machines = vec![
        machine("m1", &["s1"], false),
        machine("m2", &["s1", "s2"], false),
        machine("m3", &[], true),
    ];
    assert_eq!(
        own_machine("s1", Some("m1"), &machines),
        OwnMachine::Reuse { machine: "m1".into() }
    );
    assert_eq!(own_machine("s1", Some("m2"), &machines), OwnMachine::Create);
    assert_eq!(own_machine("s1", Some("m3"), &machines), OwnMachine::Create);
    assert_eq!(own_machine("s1", Some("m9"), &machines), OwnMachine::Create);
    assert_eq!(own_machine("s1", None, &machines), OwnMachine::Create);
    let empty = vec![machine("m4", &[], false)];
    assert_eq!(own_machine("s1", Some("m4"), &empty), OwnMachine::Reuse { machine: "m4".into() });
}

#[test]
fn evacuate_toward_local_moves_cloud_chats_whether_or_not_started() {
    let chat = |session: &str, at: At, started: bool| EvacuateChat {
        session: session.into(),
        at,
        started,
        turn_running: false,
        moving: false,
    };
    let chats = vec![
        chat("a", At::Cloud, false),
        chat("b", At::Local, true),
        chat("c", At::Cloud, true),
        EvacuateChat { moving: true, ..chat("d", At::Cloud, true) },
    ];
    let plan = evacuate_toward(&chats, None, Direction::ToLocal);
    assert_eq!(plan.moves, vec!["a".to_string(), "c".to_string()]);
    let skipped: Vec<_> = plan.skipped.iter().map(|s| (s.session.as_str(), s.reason)).collect();
    assert_eq!(skipped, vec![("b", "alreadyLocal"), ("d", "moving")]);
    // The same list toward Cloud keeps the old plan.
    assert_eq!(evacuate(&chats, None).moves, vec!["b".to_string()]);
}

#[test]
fn a_vm_that_could_not_start_names_its_cause() {
    let cause = |error: VmError| vm_failure_cause(&error);
    assert_eq!(cause(VmError { signed_out: true, ..VmError::default() }), Some("signIn"));
    assert_eq!(cause(VmError { plan_required: true, ..VmError::default() }), Some("planLimit"));
    assert_eq!(cause(VmError { status: Some(402), ..VmError::default() }), Some("planLimit"));
    assert_eq!(cause(VmError { status: Some(429), ..VmError::default() }), Some("capacity"));
    assert_eq!(
        cause(VmError { code: Some("no_capacity".into()), ..VmError::default() }),
        Some("capacity")
    );
    assert_eq!(
        cause(VmError { code: Some("offline".into()), ..VmError::default() }),
        Some("offline")
    );
    assert_eq!(cause(VmError { status: Some(500), ..VmError::default() }), None);
}

/// The events exactly as `CloudPlaceFlows.swift` sends them (camelCase fields, `atMs`): a
/// field the reducer reads under another name failed `begin` and left the app no flow
/// (review of cmux#51824, F1).
#[test]
fn the_apps_events_parse_as_sent() {
    let event = |text: &str| serde_json::from_str::<Event>(text).expect(text);
    let begin = event(
        r#"{"event":"begin","session":"s1","direction":"toCloud","trigger":{"auto":"lowBattery"},
            "from":"This Mac","to":"","cargo":{"turnRunning":true,"continuesTurn":false,"hasDraft":true,
            "queued":2,"dirtyFiles":3,"branch":"feat"},"atMs":1000}"#,
    );
    let (flow, next) = reduce(None, begin);
    assert_eq!(next, Next::Go);
    let flow = flow.expect("a begin the app sends makes a flow");
    assert_eq!(flow.started_ms, 1_000);
    assert_eq!(flow.trigger, Trigger::Auto(AutoReason::LowBattery));
    assert_eq!(flow.cargo.dirty_files, 3);
    assert_eq!(flow.cargo.queued, 2);
    assert!(flow.cargo.turn_running && flow.cargo.has_draft);
    let (flow, _) = reduce(Some(flow), event(r#"{"event":"target","to":"vm-1"}"#));
    let (flow, _) = reduce(flow, event(r#"{"event":"step","step":"machine","atMs":1500}"#));
    let flow = flow.expect("flow");
    assert_eq!(flow.step, Step::Machine);
    for text in [
        r#"{"event":"live","atMs":2000}"#,
        r#"{"event":"failed","reason":"x","atMs":2000}"#,
        r#"{"event":"cancel","atMs":2000}"#,
    ] {
        let _ = event(text);
    }
    // The flow the reducer returns comes back to it as the app keeps it (JSON round trip).
    let (flow, _) = reduce(Some(flow), event(r#"{"event":"live","atMs":2000}"#));
    let kept = serde_json::to_value(&flow).expect("flow serializes");
    let again: Flow = serde_json::from_value(kept).expect("the kept flow parses");
    assert!(matches!(again.outcome, Some(Outcome::Live { at_ms: 2000 })));
}

/// Auto's return move begins with `{"auto":"back"}` as `CloudPlaceDriver.swift` sends it: a trigger
/// the reducer refused left that move with no flow, so no progress, Cancel or failure state
/// (review of cmux#52230, F4).
#[test]
fn autos_return_move_parses_and_has_a_flow() {
    let begin: Event = serde_json::from_str(
        r#"{"event":"begin","session":"s1","direction":"toLocal","trigger":{"auto":"back"},
            "from":"vm-1","to":"This Mac","atMs":1000}"#,
    )
    .expect("Auto's return trigger parses");
    let (flow, next) = reduce(None, begin);
    assert_eq!(next, Next::Go);
    let flow = flow.expect("Auto's return move has a flow");
    assert_eq!(flow.trigger, Trigger::Auto(AutoReason::Back));
    assert_eq!(view(&flow, 1_000).state, "moving");
    assert_eq!(
        serde_json::to_value(Trigger::Auto(AutoReason::Back)).expect("serializes"),
        serde_json::json!({ "auto": "back" })
    );
}

#[test]
fn a_steps_phases_are_kept_with_it_and_shown_in_the_view() {
    let split = |pairs: &[(&str, u64)]| {
        pairs.iter().map(|(name, ms)| ((*name).to_owned(), *ms)).collect::<BTreeMap<_, _>>()
    };
    let (flow, _) = step(begin(Cargo::default()), Step::Sync, 1_100);
    let (flow, next) = reduce(
        Some(flow),
        Event::Phases { step: Step::Sync, phases: split(&[("pull.read_here", 360)]) },
    );
    assert_eq!(next, Next::Go);
    // A step not reached yet, and an empty split, change nothing.
    let (flow, next) =
        reduce(flow, Event::Phases { step: Step::Carry, phases: split(&[("frozen_sync", 9)]) });
    assert_eq!(next, Next::Ignore);
    let (flow, next) = reduce(flow, Event::Phases { step: Step::Sync, phases: BTreeMap::new() });
    assert_eq!(next, Next::Ignore);
    let (flow, _) = step(flow.unwrap(), Step::Freeze, 2_000);
    let (flow, _) = step(flow, Step::Carry, 2_010);
    let (flow, _) = step(flow, Step::Commit, 8_081);
    // The carry's split arrives after its step ended (the agent move answered): it is still the carry's.
    let carry = split(&[("begin", 40), ("frozen_sync", 900), ("pull.read_here", 350)]);
    let (flow, next) =
        reduce(Some(flow), Event::Phases { step: Step::Carry, phases: carry.clone() });
    assert_eq!(next, Next::Go);
    let view = view(&flow.unwrap(), 9_000);
    let of = |name: Step| view.steps.iter().find(|time| time.step == name).unwrap();
    assert_eq!(of(Step::Sync).phases, Some(split(&[("pull.read_here", 360)])));
    assert_eq!(of(Step::Carry).phases, Some(carry));
    assert_eq!(of(Step::Carry).ms, 6_071);
    assert_eq!(of(Step::Freeze).phases, None);
    let json = serde_json::to_value(&view).unwrap();
    assert_eq!(json["steps"][1]["phases"]["pull.read_here"], 360);
    assert!(
        json["steps"][2].get("phases").is_none(),
        "a step with no split carries no key: {json}"
    );
}

#[test]
fn a_flow_kept_before_phases_existed_still_reads() {
    let mut kept = serde_json::to_value(begin(Cargo::default())).unwrap();
    kept.as_object_mut().unwrap().remove("phases");
    let flow: Flow = serde_json::from_value(kept).unwrap();
    assert!(flow.phases.is_empty());
}

/// Leo's move to Cloud, 2026-12-03 02:31Z: the Cloud machine's acpmux refused the chat's agent
/// profile at `carry`. Nothing moved, so the chip says Not moved (never Partly copied) and offers no
/// Retry, which would be refused the same way.
const HARNESS_REFUSAL: &str = "Couldn't move the chat. acpmux refused the request: transfer.harness: agent \"claude-sr2\" is not configured here: this machine needs a harness profile named \"claude-sr2\" (a `harnesses` entry in its acpmux config) before the chat can move to it";

fn failed_at(stop: Step, reason: &str) -> serde_json::Value {
    let mut flow = begin(Cargo::default());
    for (at, next) in
        [Step::Machine, Step::Sync, Step::Freeze, Step::Carry, Step::Commit].into_iter().enumerate()
    {
        if next > stop {
            break;
        }
        flow = step(flow, next, 1_100 + at as u64 * 100).0;
    }
    let (flow, _) = reduce(Some(flow), Event::Failed { reason: reason.into(), at_ms: 2_000 });
    serde_json::to_value(view(&flow.expect("flow"), 2_100)).expect("view serializes")
}

#[test]
fn refused_agent_profile_is_not_moved_and_offers_no_retry() {
    let shown = failed_at(Step::Carry, HARNESS_REFUSAL);
    assert_eq!(shown["chipState"], "notMoved");
    assert_eq!(shown["canRetry"], false);
    assert_eq!(shown["failure"]["cause"], "agentNotOnTarget");
    assert_eq!(shown["failure"]["agent"], "claude-sr2");
    assert_eq!(shown["failure"]["code"], "transfer.harness");
    assert!(
        shown["failure"].get("said").is_none(),
        "the menu words it; the daemon's text stays out"
    );
    assert_eq!(shown["runsAt"], "local");
}

#[test]
fn other_refusals_are_not_moved_and_keep_retry() {
    let shown = failed_at(
        Step::Carry,
        "Couldn't move the chat. acpmux refused the request: transfer.busy: the chat is mid-turn",
    );
    assert_eq!(shown["chipState"], "notMoved");
    assert_eq!(shown["failure"]["cause"], "refused");
    assert_eq!(shown["failure"]["code"], "transfer.busy");
    assert_eq!(shown["failure"]["said"], "the chat is mid-turn");
    assert_eq!(shown["canRetry"], true);
}

#[test]
fn a_dropped_copy_stays_partly_copied_with_retry() {
    let shown = failed_at(Step::Sync, "The connection to Cloud Machine 5 dropped");
    assert_eq!(shown["chipState"], "partial");
    assert_eq!(shown["failure"]["cause"], "other");
    assert_eq!(shown["canRetry"], true);
    let early = failed_at(
        Step::Machine,
        "exec on Cloud machine failed: /v1/cloud/machines/vm_1/exec timed out",
    );
    assert_eq!(early["chipState"], "failed");
    assert_eq!(early["failure"]["cause"], "timedOut");
    assert_eq!(early["canRetry"], true);
}

fn line(phase: &str, files: Option<(i64, i64)>, bytes: Option<(i64, i64)>) -> seed::Progress {
    seed::Progress {
        phase: phase.into(),
        files_done: files.map(|(done, _)| done),
        files_total: files.map(|(_, total)| total),
        bytes_done: bytes.map(|(done, _)| done),
        bytes_total: bytes.map(|(_, total)| total),
        ..seed::Progress::default()
    }
}

fn bridge(flow: Flow, step: Step, progress: seed::Progress, at_ms: u64) -> (Flow, Next) {
    let (flow, next) = reduce(Some(flow), Event::Bridge { step, progress, at_ms });
    (flow.expect("flow"), next)
}

#[test]
fn the_folder_copy_shows_as_the_syncs_bridging_steps() {
    let flow = begin(Cargo::default());
    let (flow, _) = step(flow, Step::Machine, 1_200);
    // A line before its step runs is dropped.
    let (flow, next) = bridge(flow, Step::Sync, line("upload", None, Some((1, 10))), 1_300);
    assert_eq!(next, Next::Ignore);
    let (flow, _) = step(flow, Step::Sync, 2_000);
    let (flow, _) = bridge(flow, Step::Sync, line("upload", None, Some((0, 4_000_000))), 2_000);
    let (flow, _) =
        bridge(flow, Step::Sync, line("upload", None, Some((2_000_000, 4_000_000))), 3_000);
    let shown = view(&flow, 3_000);
    assert_eq!(shown.bridges.len(), 1, "the same phase replaces its counts");
    let upload = &shown.bridges[0];
    assert_eq!(
        (upload.state, upload.unit, upload.done, upload.total),
        ("running", Some("bytes"), Some(2_000_000), Some(4_000_000))
    );
    assert_eq!(upload.rate, Some(2_000_000));
    // A new phase closes the last one with its time; files are counted before bytes.
    let (flow, _) = bridge(flow, Step::Sync, line("checkout", Some((10, 40)), Some((5, 9))), 3_500);
    let shown = view(&flow, 4_000);
    assert_eq!(shown.bridges.len(), 2);
    assert_eq!((shown.bridges[0].state, shown.bridges[0].ms), ("done", 1_500));
    let checkout = &shown.bridges[1];
    assert_eq!(
        (checkout.state, checkout.ms, checkout.unit, checkout.done, checkout.total),
        ("running", 500, Some("files"), Some(10), Some(40))
    );
    // The next step closes the running bridge; a late line of the step left is dropped.
    let (flow, _) = step(flow, Step::Freeze, 5_000);
    let (flow, next) = bridge(flow, Step::Sync, line("checkout", Some((40, 40)), None), 5_100);
    assert_eq!(next, Next::Ignore);
    let shown = view(&flow, 9_000);
    assert!(shown.bridges.iter().all(|b| b.state == "done" && b.step == Step::Sync));
    assert_eq!(shown.bridges[1].ms, 1_500);
    // The app's wire form parses.
    let event: Event = serde_json::from_str(
        r#"{"event":"bridge","step":"sync","atMs":7,"progress":{"phase":"copy","filesDone":3,"filesTotal":9,"installURL":null}}"#,
    )
    .expect("bridge event");
    assert!(matches!(event, Event::Bridge { step: Step::Sync, at_ms: 7, .. }));
}

#[test]
fn a_flow_kept_before_bridges_still_reads() {
    let flow = begin(Cargo::default());
    let mut kept = serde_json::to_value(&flow).expect("flow");
    kept.as_object_mut().expect("object").remove("bridges");
    let read: Flow = serde_json::from_value(kept).expect("an older flow reads");
    assert!(view(&read, 2_000).bridges.is_empty());
}
