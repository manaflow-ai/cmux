use super::*;

fn failure(code: &str, retryable: bool, reruns: u32, elapsed_ms: u64) -> PaneFailure {
    PaneFailure { code: code.to_owned(), message: String::new(), retryable, reruns, elapsed_ms }
}

/// Every class has a row, and its name matches its variant (the CLI's fault injection reads it).
#[test]
fn every_class_has_a_row_and_a_name() {
    assert_eq!(Class::ALL.len(), Class::NAMES.len());
    for (class, name) in Class::ALL.iter().zip(Class::NAMES) {
        assert_eq!(format!("{class:?}"), *name);
        let _ = recovery(*class);
    }
}

#[test]
fn classify_reads_codes() {
    assert_eq!(classify(STUCK_CODE, "", false), Some(Class::MachineStuck));
    assert_eq!(classify("cloud.start_pending", "", false), Some(Class::StartPending));
    assert_eq!(classify("cloud.start_pending", "", true), None);
    assert_eq!(
        classify("unavailable", "No Cloud connection serves claude yet", false),
        Some(Class::NoConnection)
    );
    assert_eq!(classify("unavailable", "something else", false), None);
    assert_eq!(classify("auth.expired", "", false), Some(Class::AgentSignIn));
    assert_eq!(classify("auth.required", "", false), None);
    assert_eq!(classify("agent_session.untrusted", "", false), Some(Class::AgentRefused));
    assert_eq!(classify("cloud_start_failed", "", false), None);
}

/// The pane reruns a class whose action is a rerun, and a start that failed on its way whose card offers Retry.
#[test]
fn pane_reruns_what_the_table_and_retry_allow() {
    assert_eq!(
        pane_step(&failure("cloud.list_unread", false, 0, 0)),
        PaneStep::Rerun { pause_ms: 5_000, class: Some("ListUnread".to_owned()) }
    );
    assert_eq!(
        pane_step(&failure("cloud.start_pending", false, 1, 10_000)),
        PaneStep::Rerun { pause_ms: 10_000, class: Some("StartPending".to_owned()) }
    );
    assert_eq!(
        pane_step(&failure("", true, 0, 0)),
        PaneStep::Rerun { pause_ms: 5_000, class: None }
    );
    assert_eq!(
        pane_step(&failure("cloud_start_failed", true, 0, 0)),
        PaneStep::Rerun { pause_ms: 5_000, class: None }
    );
}

/// A person's class, a definitive refusal, an unknown code, a failure with no Retry, and a used-up or late
/// recovery all show the card.
#[test]
fn pane_surfaces_the_rest() {
    for code in [
        "cloud.signed_out",
        "cloud.spend_cap",
        "agent.limit_reached",
        "cloud.name_taken",
        "auth.expired",
    ] {
        assert_eq!(pane_step(&failure(code, true, 0, 0)), PaneStep::Surface, "{code}");
    }
    // The pane's cap card asks before freeing a machine; its fresh machine is not run from here.
    assert_eq!(pane_step(&failure("cloud.machine_cap", true, 0, 0)), PaneStep::Surface);
    assert_eq!(pane_step(&failure(STUCK_CODE, true, 0, 0)), PaneStep::Surface);
    // A specific code no class names (a disk refusal, an upload failure) is not rerun blind.
    assert_eq!(pane_step(&failure("upload_failed", true, 0, 0)), PaneStep::Surface);
    assert_eq!(pane_step(&failure("", false, 0, 0)), PaneStep::Surface);
    assert_eq!(pane_step(&failure("", true, PANE_RERUNS, 0)), PaneStep::Surface);
    let late = u64::try_from(PANE_BUDGET.as_millis()).unwrap() - 4_000;
    assert_eq!(pane_step(&failure("", true, 0, late)), PaneStep::Surface);
}

/// Every class, injected as the pane's failure, reruns exactly when the table's action is a rerun.
#[test]
fn pane_follows_the_table_for_every_class() {
    let code = |class: Class| match class {
        Class::MachineStuck => STUCK_CODE,
        Class::StartPending => "cloud.start_pending",
        Class::ListUnread => "cloud.list_unread",
        Class::MachineCap => "cloud.machine_cap",
        Class::SpendCap => "cloud.spend_cap",
        Class::SignedOut => "cloud.signed_out",
        Class::AccountChanged => "cloud.account_changed",
        Class::AppNotConnected => "cloud.app_not_connected",
        Class::NoConnection => "unavailable",
        Class::AgentSignIn => "auth.expired",
        Class::AgentLimit => "agent.limit_reached",
        Class::AgentRefused => "agent_session.refused",
        Class::StartFailed => "cloud.start_failed",
        Class::NameTaken => "cloud.name_taken",
        Class::MakeRoomFailed => "cloud.make_room_failed",
        Class::TurnFailed => "chat.turn_failed",
        Class::TurnTimeout => "chat.wait_timeout",
        Class::ChatUnreachable => "chat.lost",
        Class::SendFailed => "chat.send_failed",
        Class::PermissionWaiting => "chat.permission_waiting",
    };
    for class in Class::ALL {
        let mut sent = failure(code(*class), true, 0, 0);
        if *class == Class::NoConnection {
            sent.message = "No Cloud connection serves claude yet".to_owned();
        }
        assert_eq!(classify(&sent.code, &sent.message, false), Some(*class), "{class:?}");
        let reruns = matches!(recovery(*class), Some(Action::Rerun | Action::RerunOnMachine));
        assert_eq!(matches!(pane_step(&sent), PaneStep::Rerun { .. }), reruns, "{class:?}");
    }
}

/// The app reads the step as JSON (op `cloud_start_pane_recovery`).
#[test]
fn pane_step_json() {
    let step = serde_json::to_value(pane_step(&failure("cloud.list_unread", false, 0, 0))).unwrap();
    assert_eq!(step, serde_json::json!({"next": "rerun", "pauseMs": 5000, "class": "ListUnread"}));
    let step = serde_json::to_value(pane_step(&failure("cloud.signed_out", false, 0, 0))).unwrap();
    assert_eq!(step, serde_json::json!({"next": "surface"}));
    let read: PaneFailure =
        serde_json::from_value(serde_json::json!({"retryable": true, "reruns": 0, "elapsedMs": 0}))
            .unwrap();
    assert_eq!(read, failure("", true, 0, 0));
}

/// Leo, 2026-11-29: "a user with no model login should get a clear error and a sign-in path, not a 1 s silent
/// failure." The app's no-connection words, a local login's reason first or not, read into the harness, the
/// connect link, the team gateway and the retry; the CLI's own code reads as the same class.
#[test]
fn no_connection_reads_the_app_words() {
    let local = "Your Claude Code login on this Mac works only on this Mac; Cloud needs a Claude setup token (or an \
                 API key). No Cloud connection serves claude yet. Add one in Settings > Cloud (ChatGPT, Claude or an \
                 API key), then run `cmux cloud start-session --name dev --agent claude` again. `cmux link open --url \
                 cmux-nightly://settings/cloud/claude` opens it there. Inference gateway of team team_7: not_serving.";
    assert_eq!(classify("unavailable", local, false), Some(Class::NoConnection));
    assert_eq!(classify(NO_CONNECTION_CODE, "", false), Some(Class::NoConnection));
    let found = no_connection(local).expect("read");
    assert_eq!(
        found,
        NoConnection {
            agent: "claude".into(),
            harness: "Claude Code".into(),
            connect_url: Some("cmux-nightly://settings/cloud/claude".into()),
            gateway_team: Some("team_7".into()),
            gateway_code: Some("not_serving".into()),
            local_login: true,
            again: Some("cmux cloud start-session --name dev --agent claude".into()),
        }
    );
    assert_eq!(
        found.message(),
        "Cloud can't start Claude Code: no Cloud connection serves it yet, so no machine was started. Your Claude \
         Code login on this Mac works only on this Mac. Team team_7's inference gateway serves none \
         (not_serving). Connect a Claude setup token or an API key: `cmux link open --url \
         cmux-nightly://settings/cloud/claude` opens Settings > Cloud > Claude Code in the cmux app. Then run `cmux \
         cloud start-session --name dev --agent claude` again."
    );

    // An older app: no link, no gateway, words cut short. Still the harness and where to connect one.
    let bare = no_connection(
        "No Cloud connection serves codex yet. Add one in Settings > Cloud, then run `cmux a",
    )
    .expect("read");
    assert_eq!(
        (bare.harness.as_str(), bare.connect_command(), bare.again.as_deref()),
        ("Codex", None, None)
    );
    assert_eq!(
        bare.message(),
        "Cloud can't start Codex: no Cloud connection serves it yet, so no machine was started. Connect a ChatGPT \
         login or an API key in the cmux app's Settings > Cloud."
    );
    // A gateway the app read with no team says so with no team.
    let teamless = no_connection(
        "No Cloud connection serves claude yet. Inference gateway of team -: gateway_off.",
    )
    .expect("read");
    assert_eq!(
        (teamless.gateway_team, teamless.gateway_code.as_deref()),
        (None, Some("gateway_off"))
    );
    assert_eq!(no_connection("something else"), None);
    assert_eq!(no_connection("No Cloud connection serves "), None);
}

#[test]
fn no_connection_reads_words_at_every_boundary_without_a_panic() {
    // Multi-byte text right before and after each phrase, and phrases cut at the end of the message.
    let found = no_connection(
        "é→No Cloud connection serves claude… then run `ü` again. Inference gateway of team ☃: x→.",
    )
    .expect("read");
    assert_eq!(
        (found.again.as_deref(), found.gateway_team.as_deref(), found.gateway_code.as_deref()),
        (Some("ü"), Some("☃"), Some("x→"))
    );
    assert_eq!(found.agent, "claude");
    let cut = no_connection("é No Cloud connection serves claude then run `").expect("read");
    assert_eq!((cut.again, cut.connect_url), (None, None));
    assert_eq!(no_connection("No Cloud connection serves é").map(|n| n.agent), None);
}
