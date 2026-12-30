//! The decisions' cases (CloudCLITargetTests, CloudNewWorkspaceTests, CloudWorkspaceSetupLifecycleTests,
//! CloudCapRefusalRunTests, CloudTrackedResultsTests, CloudBrowserActionTests, CloudGitHubSetupTests).

use super::*;

fn lookup(value: Value) -> Lookup {
    serde_json::from_value(value).unwrap()
}

#[test]
fn a_named_machine_is_found_or_not_found() {
    assert_eq!(machine(&lookup(json!({"named": "vm-1", "namedFound": true}))), Ok(Pick::Named));
    let missing = machine(&lookup(json!({"named": "vm-9", "byUser": true, "activeFound": true})))
        .unwrap_err();
    assert_eq!(missing, Said::with("unknownMachine", ["vm-9"]).not_found());
}

#[test]
fn only_a_person_may_mean_the_machine_in_view() {
    assert_eq!(
        machine(&lookup(json!({"activeFound": true, "cloudCount": 1}))),
        Err(Said::key("noMachine"))
    );
    assert_eq!(
        machine(&lookup(json!({"byUser": true, "activeFound": true, "cloudCount": 3}))),
        Ok(Pick::Active)
    );
    assert_eq!(machine(&lookup(json!({"byUser": true, "cloudCount": 1}))), Ok(Pick::Only));
    assert_eq!(
        machine(&lookup(json!({"byUser": true, "cloudCount": 2}))),
        Err(Said::key("noMachine"))
    );
}

#[test]
fn new_cloud_workspace_routes() {
    assert_eq!(new_workspace(true, true, false, false), NewWorkspace::Workspace);
    assert_eq!(new_workspace(true, false, true, true), NewWorkspace::Connecting);
    assert_eq!(new_workspace(false, false, true, true), NewWorkspace::Setup);
    assert_eq!(new_workspace(false, false, true, false), NewWorkspace::NewMachine);
    assert_eq!(
        new_workspace(false, false, false, true),
        NewWorkspace::NewMachine,
        "a CLI with no target gets a new machine"
    );
}

#[test]
fn new_cloud_machine_starts() {
    assert_eq!(new_machine_start(true, true, true), NewMachineStart::Setup);
    assert_eq!(new_machine_start(true, false, true), NewMachineStart::Default);
    assert_eq!(new_machine_start(true, true, false), NewMachineStart::Default);
    assert_eq!(new_machine_start(false, true, true), NewMachineStart::Requested);
}

#[test]
fn setup_readiness_ends_on_teardown_even_after_a_workspace() {
    assert_eq!(setup_readiness(true, true, true), Readiness::Ended);
    assert_eq!(setup_readiness(false, true, false), Readiness::Ready);
    assert_eq!(setup_readiness(false, false, true), Readiness::Waiting);
    assert_eq!(setup_readiness(false, false, false), Readiness::Ended);
}

#[test]
fn a_creation_settles() {
    // A failed creation that already left the list (a windowless create ends as it fails)
    // still answers its failure.
    assert_eq!(creation(false, false, true), Creation::Failed);
    assert_eq!(creation(false, false, false), Creation::Gone);
    assert_eq!(creation(false, true, false), Creation::Created);
    assert_eq!(creation(true, true, true), Creation::Created);
    assert_eq!(creation(true, false, true), Creation::Failed);
    assert_eq!(creation(true, false, false), Creation::Pending);
}

fn run(value: Value) -> Result<Fields, Failure> {
    settled(&serde_json::from_value(value).unwrap())
}

#[test]
fn a_create_answers_its_machine_or_pending() {
    let made = run(json!({"state": "created", "creationId": "c-1",
        "machine": {"id": "vm-1", "title": "box", "status": "running"}, "workspaceId": "ws-1"}))
    .unwrap();
    assert_eq!(
        Value::Object(made),
        json!({"machine_id": "vm-1", "title": "box", "status": "running", "target": "machine:vm-1", "workspace_id": "ws-1"})
    );
    let waited = run(json!({"creationId": "c-1"})).unwrap();
    assert_eq!(
        Value::Object(waited),
        json!({"pending": true, "status": "creating", "creation_id": "c-1"})
    );
}

#[test]
fn a_machine_made_before_the_request_is_answered_as_reused() {
    // 2026-11-25: `cmux vm new --json` answered vm_57a7e6bc0337b978d609, made 7 minutes before
    // the call, as a new machine. 1_764_000_000 is the request; the server's clock may lead or
    // lag by seconds.
    let asked = 1_764_000_000.0;
    let answer = |created: f64| {
        run(json!({"state": "created", "creationId": "c-1", "askedAt": asked,
            "machine": {"id": "vm-1", "title": "box", "status": "running", "createdAt": created}}))
        .unwrap()
    };
    let spare = answer(asked - 7.0 * 60.0);
    assert_eq!(spare["reused"], json!(true));
    assert_eq!(spare["created_at"], json!(crate::time::iso8601(asked - 420.0)));
    for own in [asked + 25.0, asked - 5.0, asked - fields::REUSE_SLACK_SECONDS + 1.0] {
        assert_eq!(answer(own)["reused"], json!(false), "{own}");
    }
    assert_eq!(answer(asked - fields::REUSE_SLACK_SECONDS - 1.0)["reused"], json!(true));
    // No request time (an older app): the machine's age alone, no claim either way.
    let unknown = run(json!({"state": "created", "creationId": "c-1",
        "machine": {"id": "vm-1", "title": "box", "status": "running", "createdAt": asked}}))
    .unwrap();
    assert!(!unknown.contains_key("reused"));
    assert!(unknown.contains_key("created_at"));
}

#[test]
fn a_failed_create_that_left_the_list_answers_its_failure() {
    let failed = run(json!({"state": "failed", "reason": "cloud.machine.create answered cloud.machine.not_found"}))
        .unwrap_err();
    assert!(!failed.refusal);
    assert_eq!(
        failed.reason,
        Said::text("new Cloud machine: cloud.machine.create answered cloud.machine.not_found")
    );
}

#[test]
fn a_plan_refusal_names_the_plan_and_its_code() {
    let refused = run(json!({"state": "failed", "reason": "Pro allows 3 machines", "plan": "pro"}))
        .unwrap_err();
    assert_eq!(refused.code, Some(PLAN_REQUIRED_CODE));
    assert_eq!(refused.reason, Said::text("new Cloud machine: Pro allows 3 machines (plan: pro)"));
    let failed = run(json!({"state": "failed", "reason": "HTTP 503"})).unwrap_err();
    assert_eq!((failed.code, failed.reason), (None, Said::text("new Cloud machine: HTTP 503")));
    let declined = run(json!({"state": "gone"})).unwrap_err();
    assert_eq!((declined.reason, declined.refusal), (Said::key("createDeclined"), true));
}

#[test]
fn a_returned_machine_wins_over_a_failed_or_gone_phase() {
    for state in ["failed", "gone"] {
        let made = run(json!({"state": state, "reason": "late", "creationId": "c-1",
            "machine": {"id": "vm-1", "title": "box", "status": "running"}}))
        .unwrap();
        assert_eq!(made["machine_id"], json!("vm-1"), "{state}");
    }
}

#[test]
fn the_diagnostics_summary_names_the_first_thing_to_fix() {
    let machines: Vec<Diagnosed> = serde_json::from_value(json!([
        {"title": "ok"}, {"title": "old", "compatibility": "update cmux-tui"}, {"title": "down", "failure": "no route"}])).unwrap();
    assert_eq!(
        diagnostics_summary(Some("Cloud is off"), true, &machines, "me"),
        Said::text("Cloud is off")
    );
    assert_eq!(diagnostics_summary(None, false, &machines, "me"), Said::key("signInFirst"));
    assert_eq!(
        diagnostics_summary(None, true, &machines, "me"),
        Said::text("old: update cmux-tui")
    );
    assert_eq!(
        diagnostics_summary(None, true, &machines[..1], "me@x (Team)"),
        Said::with("diagnosticsAllWell", ["me@x (Team)"])
    );
}

#[test]
fn a_team_switch_takes_an_id_or_a_name() {
    let teams: Vec<Team> =
        serde_json::from_value(json!([{"id": "t1", "name": "Mine"}, {"id": "t2", "name": "Ours"}]))
            .unwrap();
    assert_eq!(team(&teams, Some("t1"), Some("Ours")), Ok(Some("t2".into())));
    assert_eq!(team(&teams, Some("t1"), Some("t2")), Ok(Some("t2".into())));
    assert_eq!(team(&teams, Some("t1"), Some("t1")), Ok(None), "the active team is a no-op");
    assert_eq!(
        team(&teams, None, Some("nope")),
        Err(Said::with("noSuchTeam", ["nope"]).invalid_target())
    );
    assert_eq!(team(&teams, None, None), Err(Said::with("noSuchTeam", [""]).invalid_target()));
    assert_eq!(team(&[], None, Some("t1")), Err(Said::key("noTeams")));
}

#[test]
fn set_up_github_says_the_app_or_the_fallback_and_why() {
    let named = Said::with("gitHubAppConfirmBody", ["Ada", "—"]);
    assert_eq!(github_confirm(Some("Ada"), None, GitHubApp::Ready), vec![named]);
    assert_eq!(
        github_confirm(None, None, GitHubApp::Ready),
        vec![Said::key("gitHubAppConfirmNoIdentity")]
    );
    assert_eq!(
        github_confirm(Some("Ada"), Some("ada@x.dev"), GitHubApp::NotConnected),
        vec![
            Said::key("gitHubFallbackNotConnected"),
            Said::with("gitHubConfirmBody", ["Ada", "ada@x.dev"])
        ]
    );
    assert_eq!(
        github_confirm(None, None, GitHubApp::NotConfigured),
        vec![Said::key("gitHubFallbackNotConfigured"), Said::key("gitHubConfirmNoIdentity")]
    );
    assert_eq!(
        github_confirm(None, Some("ada@x.dev"), GitHubApp::Unknown),
        vec![
            Said::key("gitHubFallbackUnknown"),
            Said::with("gitHubConfirmBody", ["—", "ada@x.dev"])
        ]
    );
}

#[test]
fn a_port_failure_names_the_limit_or_the_detail() {
    let names = PortNames { name: "dev box".into(), id: "vm-1".into(), port: Some(3000) };
    assert_eq!(
        port_failure(Some("cmux.cloud.port_limit"), "x", &names),
        Said::with("portLimit", ["dev box", "vm-1", "3000"])
    );
    assert_eq!(
        port_failure(Some("other"), " The link is down... \n", &names),
        Said::with("portFailed", ["dev box", "vm-1", "3000", "The link is down"])
    );
    assert_eq!(detail("no route."), "no route");
}

#[test]
fn palette_desktop_targets_prioritize_capable_machines_and_inline_fixes() {
    let machines: Vec<PaletteMachine> = serde_json::from_value(json!([
        {"id": "no-desktop", "title": "Shell", "status": "running", "desktop": false},
        {"id": "paused", "title": "Paused", "status": "paused", "desktop": true},
        {"id": "ready", "title": "Ready", "status": "running", "desktop": true},
        {"id": "starting", "title": "Booting", "status": "starting", "desktop": true}
    ]))
    .unwrap();
    assert_eq!(
        palette_targets(true, &machines),
        vec![
            PaletteTargetRow {
                id: "ready".into(),
                title: "Ready".into(),
                state: PaletteTargetState::Ready,
                intent: Some(PaletteTargetIntent::Choose)
            },
            PaletteTargetRow {
                id: "paused".into(),
                title: "Paused".into(),
                state: PaletteTargetState::Resume,
                intent: Some(PaletteTargetIntent::Choose)
            },
            PaletteTargetRow {
                id: "starting".into(),
                title: "Booting".into(),
                state: PaletteTargetState::Starting,
                intent: None
            },
            PaletteTargetRow {
                id: "no-desktop".into(),
                title: "Shell".into(),
                state: PaletteTargetState::DesktopUnavailable,
                intent: Some(PaletteTargetIntent::StartDesktop)
            },
        ]
    );
}

#[test]
fn palette_desktop_setup_preserves_each_running_machine_target() {
    for status in ["running", "ready", "connected", "active", " Running "] {
        let machines = vec![PaletteMachine {
            id: "existing-machine".into(),
            title: "My machine".into(),
            status: status.into(),
            desktop: false,
        }];
        let rows = serde_json::to_value(palette_targets(true, &machines)).unwrap();
        assert_eq!(rows[0]["id"], "existing-machine", "{status}");
        assert_eq!(rows[0]["intent"], "startDesktop", "{status}");
        assert_eq!(rows[0]["state"], "desktopUnavailable", "{status}");
        assert_eq!(palette_targets(false, &machines)[0].intent, Some(PaletteTargetIntent::Choose));
    }
}

#[test]
fn palette_desktop_starting_state_wins_over_missing_capability() {
    let machines: Vec<PaletteMachine> = serde_json::from_value(json!([
        {"id": "booting", "title": "", "status": "provisioning", "desktop": false}
    ]))
    .unwrap();
    let row = &palette_targets(true, &machines)[0];
    assert_eq!(row.state, PaletteTargetState::Starting);
    assert_eq!(row.intent, None);
    assert!(row.title.is_empty(), "native code supplies the localized fallback title");
}

#[test]
fn palette_desktop_paused_machine_resumes_and_sets_up_the_same_target() {
    for status in ["paused", "suspended", " Paused "] {
        for desktop in [false, true] {
            let machines = vec![PaletteMachine {
                id: "paused-machine".into(),
                title: "Paused".into(),
                status: status.into(),
                desktop,
            }];
            let row = &palette_targets(true, &machines)[0];
            assert_eq!(row.id, "paused-machine");
            assert_eq!(row.state, PaletteTargetState::Resume);
            assert_eq!(
                row.intent,
                Some(if desktop {
                    PaletteTargetIntent::Choose
                } else {
                    PaletteTargetIntent::StartDesktop
                })
            );
        }
    }
}

#[test]
fn palette_desktop_transition_states_do_not_offer_recovery() {
    for status in ["pausing", " Pausing "] {
        let machines = vec![PaletteMachine {
            id: "pausing-machine".into(),
            title: "Pausing".into(),
            status: status.into(),
            desktop: false,
        }];
        let row = &palette_targets(true, &machines)[0];
        assert_eq!(row.id, "pausing-machine");
        assert_eq!(row.state, PaletteTargetState::Resume);
        assert_eq!(row.intent, None);
    }
    let machines = vec![PaletteMachine {
        id: "deleting-machine".into(),
        title: "Deleting".into(),
        status: "deleting".into(),
        desktop: false,
    }];
    let row = &palette_targets(true, &machines)[0];
    assert_eq!(row.state, PaletteTargetState::Unavailable);
    assert_eq!(row.intent, None);
    assert_eq!(palette_targets(false, &machines)[0].intent, Some(PaletteTargetIntent::Choose));
}

#[test]
fn unavailable_desktopless_machine_offers_desktop_recovery() {
    let machines: Vec<PaletteMachine> = serde_json::from_value(json!([
        {"id": "offline", "title": "Offline", "status": "offline", "desktop": false}
    ]))
    .unwrap();
    let row = &palette_targets(true, &machines)[0];
    assert_eq!(row.state, PaletteTargetState::Unavailable);
    assert_eq!(row.intent, Some(PaletteTargetIntent::CreateDesktop));
}

#[test]
fn palette_targets_keep_generic_machine_rows_actionable_and_offer_create_when_empty() {
    let machines: Vec<PaletteMachine> = serde_json::from_value(json!([
        {"id": "unknown", "title": "", "status": "offline", "desktop": false},
        {"id": "paused", "title": "Paused", "status": "paused", "desktop": false},
        {"id": "ready", "title": "Ready", "status": "running", "desktop": false}
    ]))
    .unwrap();
    assert_eq!(palette_targets(false, &machines)[0].id, "ready");
    assert_eq!(palette_targets(false, &machines)[0].intent, Some(PaletteTargetIntent::Choose));
    assert_eq!(palette_targets(false, &machines)[1].intent, Some(PaletteTargetIntent::Choose));
    assert_eq!(
        palette_targets(true, &[]),
        vec![PaletteTargetRow {
            id: "create-desktop".into(),
            title: String::new(),
            state: PaletteTargetState::Empty,
            intent: Some(PaletteTargetIntent::CreateDesktop)
        }]
    );
}

fn prewarm_facts(value: Value) -> Prewarm {
    prewarm(&serde_json::from_value(value).unwrap())
}

/// Leo, 2026-12-03: "use the tech". The app's status lags the platform's, so a prewarm
/// that started only a machine the app saw `paused` almost never ran (census 2026-12-04).
#[test]
fn a_typing_prewarm_starts_the_machine_whatever_status_the_app_last_saw() {
    for status in ["paused", "running", "pausing", "starting", "unknown"] {
        let facts = json!({"allowed": true, "loaded": true, "status": status});
        assert_eq!(prewarm_facts(facts), Prewarm::Resume, "{status}");
    }
    // A list not loaded yet knows nothing: the start still goes, the platform checks the owner.
    assert_eq!(prewarm_facts(json!({"allowed": true, "loaded": false})), Prewarm::Resume);
    for status in ["deleting", "destroyed", "deleted", "failed"] {
        let facts = json!({"allowed": true, "loaded": true, "status": status});
        assert_eq!(prewarm_facts(facts), Prewarm::Skip("gone"), "{status}");
    }
    assert_eq!(prewarm_facts(json!({"allowed": true, "loaded": true})), Prewarm::Skip("notListed"));
    assert!(prewarm_wakes(Some("paused")));
    assert!(!prewarm_wakes(Some("running")));
    assert!(!prewarm_wakes(None));
    assert_eq!(
        prewarm_facts(json!({"allowed": false, "loaded": true, "status": "paused"})),
        Prewarm::Skip("notAllowed")
    );
}

#[test]
fn a_typing_prewarm_asks_once_per_repeat_window_while_the_person_types() {
    let after = |ms: u64| {
        prewarm_facts(
            json!({"allowed": true, "loaded": true, "status": "running", "sinceAttemptMs": ms}),
        )
    };
    assert_eq!(after(2_000), Prewarm::Skip("recent"));
    assert_eq!(after(PREWARM_REPEAT_AFTER_MS - 1), Prewarm::Skip("recent"));
    assert_eq!(after(PREWARM_REPEAT_AFTER_MS), Prewarm::Resume);
}

#[test]
fn a_failed_prewarm_resume_is_not_asked_again_on_every_keystroke() {
    let after = |ms: u64| {
        prewarm_facts(
            json!({"allowed": true, "loaded": true, "status": "paused", "sinceFailureMs": ms}),
        )
    };
    assert_eq!(after(0), Prewarm::Skip("coolingDown"));
    assert_eq!(after(PREWARM_RETRY_AFTER_MS - 1), Prewarm::Skip("coolingDown"));
    assert_eq!(after(PREWARM_RETRY_AFTER_MS), Prewarm::Resume);
}

/// An agent's or a script's machine change interrupts the person only when it needs them: a
/// create, fork, restore or delete asks first; a resize, snapshot or template of their own
/// machine runs at once, and no change that ran toasts (Leo, 2026-11-27, on an agent's lane
/// resize toast: "also why are we showing this").
#[test]
fn a_routine_change_never_interrupts_and_only_a_new_or_deleted_thing_asks() {
    for action in UNASKED_CHANGES {
        assert_eq!(change_gate(action), ChangeGate { asks: false, toast: false }, "{action}");
    }
    for action in ["palette.cloud.fork", "palette.cloud.restore", "palette.cloud.deleteSnapshot"] {
        assert_eq!(change_gate(action), ChangeGate { asks: true, toast: false }, "{action}");
    }
    // A machine action no rule lists asks: a new op an agent can call is gated until it is listed.
    assert_eq!(change_gate("cloudSomethingNew"), ChangeGate { asks: true, toast: false });
}

#[test]
fn palette_status_case_insensitive_all_known_states() {
    let cases = [
        ("READY", PaletteTargetState::Ready),
        ("Active", PaletteTargetState::Ready),
        ("Running", PaletteTargetState::Ready),
        ("Connected", PaletteTargetState::Ready),
        ("PAUSED", PaletteTargetState::Resume),
        ("Suspended", PaletteTargetState::Resume),
        ("Pausing", PaletteTargetState::Resume),
        ("Booting", PaletteTargetState::Starting),
        ("Starting", PaletteTargetState::Starting),
        ("Creating", PaletteTargetState::Starting),
        ("Resuming", PaletteTargetState::Starting),
        ("Provisioning", PaletteTargetState::Starting),
        ("Deleting", PaletteTargetState::Unavailable),
        ("unknown", PaletteTargetState::Unavailable),
    ];
    let machines: Vec<PaletteMachine> = cases
        .iter()
        .enumerate()
        .map(|(i, (status, _))| PaletteMachine {
            id: format!("m-{i}"),
            title: format!("M {i}"),
            status: format!("  {status}  "),
            desktop: true,
        })
        .collect();
    let rows = palette_targets(true, &machines);
    for (i, (_, expected)) in cases.iter().enumerate() {
        let id = format!("m-{i}");
        let row = rows.iter().find(|r| r.id == id).unwrap();
        assert_eq!(row.state, *expected, "case {i}");
    }
}
