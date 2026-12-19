use super::*;

/// A Cloud chat on the caller's own VM starts as a new chat on the caller's app does: the
/// person's bypass (`fullAccess`) or `standard` gives no `ask` policy, so it neither starts in
/// Manual nor refuses a mode the person picks later. Another host, an `ask` setting and an app
/// from before the param keep `ask`; the person's phone never gets a forced `ask`.
#[test]
fn an_owner_cloud_start_takes_the_persons_permission_mode() {
    assert_eq!(start_policy(true, false, Some("fullAccess"), false), None);
    assert_eq!(start_policy(true, false, Some("standard"), false), None);
    assert_eq!(start_policy(true, false, Some("ask"), false), Some("ask"));
    assert_eq!(start_policy(true, false, None, false), Some("ask"));
    // The person's phone starts as the person's app does: their default on their own VM, else
    // acpmux's start level (no forced `ask`).
    assert_eq!(start_policy(true, true, Some("fullAccess"), false), None);
    assert_eq!(start_policy(false, true, Some("fullAccess"), false), None);
    assert_eq!(start_policy(false, true, None, false), None);
    assert_eq!(start_policy(false, false, Some("fullAccess"), false), Some("ask"));
    assert_eq!(start_policy(false, false, Some("fullAccess"), true), None);
    assert_eq!(start_policy(false, false, Some("standard"), true), None);
    assert_eq!(start_policy(false, false, Some("ask"), true), Some("ask"));
    assert_eq!(start_policy(false, false, None, true), Some("ask"));
    let parsed = |mode: &str| {
        serde_json::from_value::<StartParams>(
            json!({"surface": 1, "cwd": "/w", "permission_mode": mode}),
        )
        .map(|params| params.valid())
    };
    assert_eq!(parsed("fullAccess").ok(), Some(true));
    assert_eq!(parsed("bypassPermissions").ok(), Some(false));
}

/// A keyed SSH start keeps the mode acpmux selected at `session/new`; only an unkeyed remote
/// start needs the asking-mode settle that protects Mac and SSH starts.
#[test]
fn a_keyed_ssh_start_keeps_its_start_mode() {
    assert!(keeps_start_mode(false, false, true));
    assert!(keeps_start_mode(false, true, false));
    assert!(keeps_start_mode(true, false, false));
    assert!(!keeps_start_mode(false, false, false));
}

/// Keyed SSH standard follows the owner Cloud settlement path, while Full access keeps the
/// machine's configured mode and an unkeyed start cannot request either behavior.
#[test]
fn a_keyed_ssh_standard_start_settles_away_from_full_access() {
    assert!(uses_standard_mode_settlement(false, true, Some("standard")));
    assert!(uses_standard_mode_settlement(true, false, Some("standard")));
    assert!(!uses_standard_mode_settlement(false, true, Some("fullAccess")));
    assert!(!uses_standard_mode_settlement(false, false, Some("standard")));
}

/// cmux#66059: a start that names Auto at `session/new` sends no `session/set_mode` (its 5 s wait was the
/// whole `settle` of a new machine's start); one acpmux refuses is sent again with no mode.
#[test]
fn a_named_auto_start_is_sent_again_without_its_mode() {
    let new = json!({"cwd": "/w", "mcpServers": [], "_meta": {"acpmux": {"mode": "auto", "harness": "claude"}}});
    assert!(named_auto_mode(&new));
    let plain = without_named_mode(new);
    assert!(!named_auto_mode(&plain));
    assert_eq!(plain.pointer("/_meta/acpmux/harness"), Some(&json!("claude")));
    assert_eq!(plain.pointer("/_meta/acpmux/mode"), None);
    assert!(!named_auto_mode(&json!({"_meta": {"acpmux": {"mode": "bypassPermissions"}}})));
}

/// 2026-12-02: "for the cloud chats, give all permissions please". A Claude chat on the
/// person's own Cloud VM stays in Bypass permissions; nothing moves it to Auto.
#[test]
fn an_owner_cloud_claude_start_stays_in_bypass_permissions() {
    for family in ["claude", "claude-sr2", "codex"] {
        for level in [Some("fullAccess"), Some("standard"), Some("ask"), None] {
            assert_eq!(cloud_default_mode(None, level, family), None);
        }
    }
    assert_eq!(cloud_default_mode(Some("default"), Some("fullAccess"), "claude"), None);
}

/// A call on a Cloud VM (a start, a chat move in, folder trust) runs only
/// on the caller's `vm_kind: "owner"`; the VM's own `owner` record never
/// allows it. On a team VM that word (the creator's, from the Cloud API)
/// lets the call in too; without it a team VM still says so.
#[test]
fn a_call_on_a_cloud_vm_needs_the_callers_owner_word() {
    use AgentStartHost::{Allowed, OwnerCloud, TeamVm, UnknownCloud};
    let starts = AgentSessionStarts::default();
    assert_eq!(starts.host_gate(true), Err(Refusal::HostUnverified));
    let unverified = Err(Refusal::HostUnverified);
    let team = Err(Refusal::TeamVmBlocked);
    let cases = [
        (Allowed, Ok(()), Ok(())),
        (OwnerCloud, Ok(()), unverified),
        (UnknownCloud, Ok(()), unverified),
        (TeamVm, Ok(()), team),
    ];
    for (host, owner_word, no_word) in cases {
        starts.set_host(Arc::new(move || host));
        assert_eq!(starts.host_gate(true), owner_word, "{host:?}");
        assert_eq!(starts.host_gate(false), no_word, "{host:?}");
    }
}

/// The answer's `timings_ms` names each phase the start reached, in ms,
/// and whether it started acpmux; a phase it never reached is left out.
#[test]
fn timings_name_each_phase_reached() {
    let none = StartTimings::default().wire();
    assert_eq!(none, json!({"acpmux_started": false}));
    let all = StartTimings {
        keyed_gate: Some(1),
        acpmux_connect: Some(2),
        acpmux_started: true,
        checks: Some(3),
        session_new: Some(1800),
        settle: Some(4),
        bind: Some(5),
        total: Some(1815),
        agent_home: Some(240),
        session_new_warm: Some(false),
        session_new_unshaped: Some("not_person".to_owned()),
        session_new_cold: Some("no_entry".to_owned()),
        step: Some("bind"),
    };
    assert_eq!(
        all.wire(),
        json!({"keyed_gate": 1, "acpmux_connect": 2, "acpmux_started": true, "checks": 3,
               "session_new": 1800, "settle": 4, "bind": 5, "total": 1815, "agent_home": 240,
               "session_new_warm": false, "session_new_unshaped": "not_person",
               "session_new_cold": "no_entry"})
    );
    let gated = StartTimings { keyed_gate: Some(7), total: Some(7), ..Default::default() };
    assert_eq!(gated.wire(), json!({"keyed_gate": 7, "total": 7, "acpmux_started": false}));
}

/// A pick that asks keeps policy `ask` on the owner's VM; Bypass permissions and Codex full
/// access do not ask, so the start names no policy for them (module docs).
#[test]
fn a_pick_asks_only_when_the_table_or_the_bridge_says_so() {
    let table = json!({"families": {"claude": ["default", "plan"]}});
    assert!(mode_asks(&table, "claude", "default"));
    assert!(mode_asks(&table, "claude", "plan"));
    assert!(!mode_asks(&table, "claude", "bypassPermissions"));
    assert!(!mode_asks(&table, "claude", "acceptEdits"));
    assert!(mode_asks(&table, "codex", "ask"));
    assert!(mode_asks(&table, "codex", "read-only"));
    assert!(!mode_asks(&table, "codex", "agent-full-access"));
    assert!(!mode_asks(&table, "codex", "agent"));
    assert!(!mode_asks(&table, "opencode", "ask"));
}

/// `mode` is a plain mode id: anything else makes the whole start a bad request.
#[test]
fn a_start_mode_is_a_plain_mode_id() {
    let params = |mode: &str| -> StartParams {
        serde_json::from_value(json!({"surface": 1, "cwd": "/home/u/work", "mode": mode}))
            .expect("params parse")
    };
    assert!(params("bypassPermissions").valid());
    assert!(params("agent-full-access").valid());
    assert!(!params("").valid());
    assert!(!params("bypass permissions").valid());
    assert!(!params(&"x".repeat(65)).valid());
}

/// Only a Cloud VM with no team evidence, and only on the caller's owner
/// word, lifts the asking-mode rule; a Mac or SSH host and a team VM never.
#[test]
fn only_the_callers_own_cloud_vm_starts_any_agent() {
    use AgentStartHost::{Allowed, OwnerCloud, TeamVm, UnknownCloud};
    let starts = AgentSessionStarts::default();
    assert!(!starts.owner_cloud(true));
    for (host, any_agent) in
        [(Allowed, false), (OwnerCloud, true), (UnknownCloud, true), (TeamVm, false)]
    {
        starts.set_host(Arc::new(move || host));
        assert_eq!(starts.owner_cloud(true), any_agent, "{host:?}");
        assert!(!starts.owner_cloud(false), "{host:?}");
    }
}

/// An agent that answered `session/new` it is not signed in (acpmux typed it
/// `agent.sign_in_required`) refuses the start as `sign_in_required` naming the harness,
/// never the bare `refused`; only acpmux's typed facts pass, never its message or a harness
/// name that is not one (hq#11225). Any other acpmux error stays `refused`.
#[test]
fn a_start_whose_agent_is_signed_out_names_the_harness() {
    let typed = LinkError::Rpc(
        "Authentication required".into(),
        json!({
            "reason": "agent.sign_in_required",
            "errorKind": "auth.signed_out",
            "recovery": "cursor is not signed in on this machine.",
            "details": {"harness": "cursor"},
        }),
    );
    let StartRefused(refusal, data) = StartRefused::of_session_new(typed);
    assert_eq!(refusal, Refusal::SignInRequired);
    assert_eq!(refusal.code(), "agent_session.sign_in_required");
    assert_eq!(
        data,
        Some(json!({
            "reason": "agent.sign_in_required",
            "harness": "cursor",
            "errorKind": "auth.signed_out",
        }))
    );
    let odd = LinkError::Rpc(
        "x".into(),
        json!({
            "reason": "agent.sign_in_required",
            "errorKind": "anything",
            "details": {"harness": "not a harness!"},
        }),
    );
    let StartRefused(refusal, data) = StartRefused::of_session_new(odd);
    assert_eq!(refusal, Refusal::SignInRequired);
    assert_eq!(data, Some(json!({"reason": "agent.sign_in_required"})));
    assert_eq!(
        StartRefused::of_session_new(LinkError::Rpc("Authentication required".into(), Value::Null)),
        StartRefused(Refusal::Refused, None)
    );
    assert_eq!(
        StartRefused::of_session_new(LinkError::Timeout),
        StartRefused(Refusal::Timeout, None)
    );
}

/// The carrier drill (cmuxterm-hq run 43973035740): acpmux refused `session/new` because the
/// remote start's `ask` cannot hold on an ACP agent with no asking mode
/// (`policy_unenforceable`), and the machine answered a bare `agent_session.refused` that
/// named no cause. It is `not_asking` naming the harness; any other acpmux refusal keeps its
/// reason code (never its message text, nor a reason that is no short code).
#[test]
fn a_start_acpmux_refused_says_why() {
    let unenforceable = LinkError::Rpc(
        "permission policy ask cannot be enforced on harness carrier-drill: ...".into(),
        json!({
            "reason": "policy_unenforceable",
            "policy": "ask",
            "harness": "carrier-drill",
            "why": "this agent has no mode that asks before each change",
        }),
    );
    let StartRefused(refusal, data) = StartRefused::of_session_new(unenforceable);
    assert_eq!(refusal.code(), "agent_session.not_asking");
    assert_eq!(data, Some(json!({"reason": "policy_unenforceable", "harness": "carrier-drill"})));
    let other = LinkError::Rpc("x".into(), json!({"reason": "remote.local_claude_session"}));
    assert_eq!(
        StartRefused::of_session_new(other),
        StartRefused(Refusal::Refused, Some(json!({"reason": "remote.local_claude_session"})))
    );
    let prose = LinkError::Rpc("x".into(), json!({"reason": "not a code: secret text"}));
    assert_eq!(StartRefused::of_session_new(prose), StartRefused(Refusal::Refused, None));
    assert_eq!(
        super::super::refusal_text(Refusal::Refused, &json!({"reason": "permission.denied"})),
        "acpmux refused the request (permission.denied)"
    );
    assert_eq!(
        super::super::refusal_text(Refusal::NotAsking, &json!({"reason": "x"})),
        Refusal::NotAsking.message()
    );
}

/// A bare `refused` names the phase acpmux refused in (`data.step`, and its text "at STEP"), so a
/// refusal with no reason code still says which call it was (the 2026-11-27T20:12Z
/// notify-banner-click row read only "acpmux refused the request"); other refusals stay as they are.
#[test]
fn a_bare_start_refusal_names_its_step() {
    let mut timings = StartTimings::default();
    assert_eq!(timings.refusal_data(Refusal::Refused, None), None);
    timings.at("session_new");
    let bare = timings.refusal_data(Refusal::Refused, None).expect("a step");
    assert_eq!(bare, json!({"step": "session_new"}));
    assert_eq!(
        super::super::refusal_text(Refusal::Refused, &bare),
        "acpmux refused the request at session_new"
    );
    let coded = timings
        .refusal_data(Refusal::Refused, Some(json!({"reason": "permission.denied"})))
        .expect("data");
    assert_eq!(
        super::super::refusal_text(Refusal::Refused, &coded),
        "acpmux refused the request (permission.denied) at session_new"
    );
    assert_eq!(timings.refusal_data(Refusal::UntrustedFolder, None), None);
    let keyed = json!({"reason": "needs_keyed_start"});
    assert_eq!(timings.refusal_data(Refusal::NeedsKeyedStart, Some(keyed.clone())), Some(keyed));
}

/// A start that lost acpmux (`unavailable`: the link closed, or acpmux was not back within the
/// reconnect wait) or waited it out (`timeout`) names the phase as `data.step` and as a reason
/// code the app prints beside the refusal's code, so the 2026-11-28T11:45Z production row, which
/// read only "refused to start the agent chat (agent_session.unavailable)", says where.
#[test]
fn a_start_that_lost_acpmux_names_its_step() {
    let mut timings = StartTimings::default();
    assert_eq!(timings.refusal_data(Refusal::Unavailable, None), None);
    timings.at("catalog");
    assert_eq!(
        timings.refusal_data(Refusal::Unavailable, None),
        Some(json!({"step": "catalog", "reason": "acpmux_closed.catalog"}))
    );
    timings.at("session_new");
    assert_eq!(
        timings.refusal_data(Refusal::Timeout, None),
        Some(json!({"step": "session_new", "reason": "acpmux_timeout.session_new"}))
    );
    let own = json!({"reason": "route.unavailable"});
    assert_eq!(
        timings.refusal_data(Refusal::Unavailable, Some(own)),
        Some(json!({"step": "session_new", "reason": "route.unavailable"}))
    );
    let lost = timings.refusal_data(Refusal::Timeout, None).unwrap();
    assert_eq!(
        super::super::refusal_text(Refusal::Timeout, &lost),
        "acpmux did not answer in time at session_new"
    );
}

/// An agent the machine's acpmux catalog does not have (pi on a Cloud machine, whose image
/// ships `pi` but not the `pi-acp` adapter acpmux runs it through) is refused as
/// `harness_missing` naming it, never `not_asking`, which said the agent cannot ask first
/// (hq#11225). A harness the catalog has resolves to its family as before.
#[test]
fn a_start_of_an_agent_the_machine_lacks_names_it() {
    let catalog = json!({
        "harnesses": {"claude": {"family": "claude"}, "cmux": {"family": "claude"}},
        "families": {"claude": ["claude", "cmux"]},
        "defaultHarness": "claude",
    });
    assert_eq!(start_family(&catalog, Some("cmux")), Ok("claude".to_owned()));
    assert_eq!(start_family(&catalog, None), Ok("claude".to_owned()));
    let StartRefused(refusal, data) = start_family(&catalog, Some("pi")).unwrap_err();
    assert_eq!(refusal.code(), "agent_session.harness_missing");
    assert_eq!(data, Some(json!({"reason": "agent.not_installed", "harness": "pi"})));
    // A name that is no harness id is never echoed back.
    let StartRefused(refusal, data) = start_family(&catalog, Some("no such!")).unwrap_err();
    assert_eq!(refusal, Refusal::HarnessMissing);
    assert_eq!(data, Some(json!({"reason": "agent.not_installed"})));
    // No harness named and no default: still the missing agent, not a mode refusal.
    let bare = json!({"harnesses": {}, "families": {}});
    assert_eq!(start_family(&bare, None).unwrap_err().0, Refusal::HarnessMissing);
}

/// A start whose agent's model route cannot serve it on the machine (acpmux `route.*`: the
/// cmux router harness on a Cloud machine, which runs no signed-in local router) is refused
/// as `route_unavailable` naming the route's reason and the harness asked for, never the
/// bare `refused` (hq#11225). acpmux's message never passes.
#[test]
fn a_start_whose_route_cannot_serve_it_names_the_route() {
    for reason in ["route.unavailable", "route.not_found", "route.invalid"] {
        let down = LinkError::Rpc(
            "the local CodeRouter is not running (No such file or directory)".into(),
            json!({"reason": reason}),
        );
        let StartRefused(refusal, data) = StartRefused::of_session_new(down).naming(Some("cmux"));
        assert_eq!(refusal.code(), "agent_session.route_unavailable", "{reason}");
        assert_eq!(data, Some(json!({"reason": reason, "harness": "cmux"})), "{reason}");
    }
    // The gate that refused rides along as a code; anything but a code is dropped.
    let gated = LinkError::Rpc(
        "x".into(),
        json!({"reason": "route.unavailable", "gate": "claude.team.no_origin"}),
    );
    let StartRefused(_, data) = StartRefused::of_session_new(gated).naming(None);
    assert_eq!(data, Some(json!({"reason": "route.unavailable", "gate": "claude.team.no_origin"})));
    let prose = LinkError::Rpc(
        "x".into(),
        json!({"reason": "route.unavailable", "gate": "Some Text: /home/x"}),
    );
    let StartRefused(_, data) = StartRefused::of_session_new(prose).naming(None);
    assert_eq!(data, Some(json!({"reason": "route.unavailable"})));
    let down = LinkError::Rpc("x".into(), json!({"reason": "route.unavailable"}));
    let StartRefused(refusal, data) = StartRefused::of_session_new(down).naming(None);
    assert_eq!(refusal, Refusal::RouteUnavailable);
    assert_eq!(data, Some(json!({"reason": "route.unavailable"})));
    // Naming leaves every other refusal as it was, and a sign-in's own harness stays.
    assert_eq!(
        StartRefused::from(Refusal::Refused).naming(Some("cmux")),
        StartRefused(Refusal::Refused, None)
    );
    let signed_out = LinkError::Rpc(
        "Authentication required".into(),
        json!({"reason": "agent.sign_in_required", "details": {"harness": "cursor"}}),
    );
    let StartRefused(_, data) = StartRefused::of_session_new(signed_out).naming(Some("grok"));
    assert_eq!(data.unwrap()["harness"], "cursor");
}

/// Step 5 of hq `plans/cloud/agent-memory-follows-user.md`: a fresh chat on the caller's own
/// Cloud VM pulls the person's agent home before its harness spawns. Never on a Mac, an SSH
/// host or a team VM, and never for a caller that is not the VM's owner.
#[test]
fn only_the_callers_own_solo_cloud_vm_pulls_the_agent_home() {
    use AgentStartHost::{Allowed, OwnerCloud, TeamVm, UnknownCloud};
    let starts = AgentSessionStarts::default();
    assert!(!starts.pulls_agent_home(true));
    for (host, owner, other) in [
        (OwnerCloud, true, false),
        (UnknownCloud, true, false),
        (TeamVm, false, false),
        (Allowed, false, false),
    ] {
        starts.set_host(Arc::new(move || host));
        assert_eq!(starts.pulls_agent_home(true), owner, "{host:?}");
        assert_eq!(starts.pulls_agent_home(false), other, "{host:?}");
    }
}

/// The harness spawns only after the pull answered: what the pull wrote is in the home when
/// the agent first reads it.
#[test]
fn the_agent_home_pull_comes_before_the_spawn() {
    use super::super::agent_session_home_pull::{HomePull, then_spawn};
    let order = Arc::new(Mutex::new(Vec::new()));
    let seen = order.clone();
    let pull = HomePull::begin(Arc::new(move || {
        std::thread::sleep(Duration::from_millis(80));
        seen.lock().unwrap().push("pull");
        json!({"ok": true, "exit": 0, "ms": 80})
    }));
    let mut noted = None;
    let spawned = then_spawn(pull, &mut noted, || {
        order.lock().unwrap().push("spawn");
        Ok::<_, (Refusal, Option<Value>)>(())
    });
    assert!(spawned.is_ok());
    assert_eq!(*order.lock().unwrap(), ["pull", "spawn"]);
    let noted = noted.expect("the pull is noted");
    assert!(noted.ms >= 80, "{noted:?}");
    assert_eq!(noted.note, json!({"ok": true, "exit": 0, "ms": 80}));
}

/// Only a pull that left revoked files in place (cmux-host's `refuse`, the pull's exit 1)
/// refuses the start; any other failure starts the chat with the home it has.
#[test]
fn only_uncleared_revoked_files_refuse_the_start() {
    use super::super::agent_session_home_pull::{HomePull, then_spawn};
    let answer = |reply: Value| HomePull::begin(Arc::new(move || reply.clone()));
    let revoked = json!({"ok": false, "exit": 1, "refuse": true, "code": "agent_home.not_cleared",
                         "message": "...", "ms": 3});
    let mut noted = None;
    let mut ran = false;
    let refused = then_spawn(answer(revoked), &mut noted, || {
        ran = true;
        Ok::<_, (Refusal, Option<Value>)>(())
    });
    assert!(!ran, "no harness starts with revoked files in its home");
    let (refusal, data) = refused.unwrap_err();
    assert_eq!(refusal, Refusal::AgentHomeNotCleared);
    assert_eq!(refusal.code(), "agent_session.agent_home_not_cleared");
    assert_eq!(data.unwrap()["agent_home"]["code"], json!("agent_home.not_cleared"));
    for failed in [
        json!({"ok": false, "refuse": false, "code": "agent_home.timeout", "ms": 5000}),
        json!({"ok": false, "refuse": false, "exit": 2, "code": "agent_home.pull_failed"}),
        json!({"ok": false, "code": "agent_home.unreachable"}),
        json!({"ok": false, "code": "vm.unbound", "retryable": true}),
    ] {
        let mut noted = None;
        let started =
            then_spawn(answer(failed.clone()), &mut noted, || Ok::<_, (Refusal, Option<Value>)>(7));
        assert_eq!(started.ok(), Some(7), "{failed}");
        assert_eq!(noted.unwrap().note["code"], failed["code"]);
    }
    // No pull (not the owner's Cloud VM): the spawn alone.
    let mut noted = None;
    assert_eq!(then_spawn(None, &mut noted, || Ok::<_, (Refusal, Option<Value>)>(1)).ok(), Some(1));
    assert!(noted.is_none());
}

/// The pull's note keeps the machine agent's queue wait and bearer mint beside its `ms`, so
/// the start's `agent_home` names where a slow pull spent its time; nothing else is copied.
#[test]
fn the_pull_note_keeps_its_queue_wait_and_mint() {
    use super::super::agent_session_home_pull::HomePull;
    let reply = json!({"ok": true, "exit": 0, "ms": 859, "queued_ms": 1100, "mint_ms": 40,
                       "message": "not copied"});
    let pull = HomePull::begin(Arc::new(move || reply.clone())).unwrap();
    let pulled = pull.finish(Duration::from_secs(5));
    assert_eq!(
        pulled.note,
        json!({"ok": true, "exit": 0, "ms": 859, "queued_ms": 1100, "mint_ms": 40})
    );
}

/// A pull that does not answer holds the start no longer than its wait.
#[test]
fn a_slow_agent_home_pull_does_not_hold_the_start() {
    use super::super::agent_session_home_pull::HomePull;
    let pull = HomePull::begin(Arc::new(|| {
        std::thread::sleep(Duration::from_secs(3));
        json!({"ok": true})
    }))
    .unwrap();
    let began = Instant::now();
    let pulled = pull.finish(Duration::from_millis(100));
    assert!(began.elapsed() < Duration::from_secs(2));
    assert_eq!(pulled.note, json!({"ok": false, "code": "agent_home.timeout"}));
    assert!(!pulled.refuse);
}

/// The ask on the machine agent's socket is the one line cmux-host reads, with no fields.
#[test]
fn the_agent_home_ask_is_one_line_with_no_fields() {
    use super::super::agent_session_home_pull::ask_socket;
    use std::io::{BufRead, BufReader, Write};
    let dir = std::env::temp_dir().join(format!("ahp-{}-{:?}", std::process::id(), Instant::now()));
    let dir = PathBuf::from(format!("{}", dir.display()).replace([' ', '{', '}', ':', ','], ""));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("agent.sock");
    let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
    let served = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut line = String::new();
        BufReader::new(stream.try_clone().unwrap()).read_line(&mut line).unwrap();
        let mut stream = stream;
        writeln!(stream, "{}", json!({"ok": true, "exit": 0, "ms": 41})).unwrap();
        line
    });
    let reply = ask_socket(&path, Duration::from_secs(2));
    assert_eq!(served.join().unwrap(), "{\"agent_home_pull\":{}}\n");
    assert_eq!(reply, json!({"ok": true, "exit": 0, "ms": 41}));
    let gone = ask_socket(&dir.join("none.sock"), Duration::from_secs(1));
    assert_eq!(gone["code"], json!("agent_home.unreachable"));
    let _ = std::fs::remove_file(&path);
    let _ = std::fs::remove_dir(&dir);
}

/// `session_new_warm` reads acpmux's `startPool`: warm or cold, and nothing for any other answer.
#[test]
fn session_new_warm_reads_the_pool_answer() {
    let of = |pool: Value| {
        session_new_warm(&json!({"sessionId": "s", "_meta": {"acpmux": {"startPool": pool}}}))
    };
    assert_eq!(of(json!("warm")), Some(true));
    assert_eq!(of(json!("cold")), Some(false));
    assert_eq!(of(json!("unshaped")), None);
    assert_eq!(session_new_warm(&json!({"sessionId": "s"})), None);
}

/// `session_new_unshaped` names the pool rules an `unshaped` start failed, `unknown` when acpmux
/// does not say or says something malformed, and nothing for a warm or cold start.
#[test]
fn session_new_unshaped_names_the_failed_pool_rule() {
    let of = |acpmux: Value| {
        session_new_unshaped(&json!({"sessionId": "s", "_meta": {"acpmux": acpmux}}))
    };
    let unshaped = |why: Value| of(json!({"startPool": "unshaped", "startPoolWhy": why}));
    assert_eq!(unshaped(json!("not_person")).as_deref(), Some("not_person"));
    let both = unshaped(json!("not_person,session_env"));
    assert_eq!(both.as_deref(), Some("not_person,session_env"));
    assert_eq!(unshaped(json!("Not Person!")).as_deref(), Some("unknown"));
    assert_eq!(unshaped(json!(7)).as_deref(), Some("unknown"));
    assert_eq!(of(json!({"startPool": "unshaped"})).as_deref(), Some("unknown"));
    assert_eq!(of(json!({"startPool": "warm"})), None);
    assert_eq!(of(json!({"startPool": "cold"})), None);
    assert_eq!(session_new_unshaped(&json!({"sessionId": "s"})), None);
}

/// `session_new_cold` names which way a `cold` start's pool claim missed, and nothing for a warm
/// or unshaped start, a malformed reason, or an older acpmux that does not say.
#[test]
fn session_new_cold_names_the_claim_miss() {
    let of =
        |acpmux: Value| session_new_cold(&json!({"sessionId": "s", "_meta": {"acpmux": acpmux}}));
    let cold = |why: Value| of(json!({"startPool": "cold", "startPoolWhy": why}));
    assert_eq!(cold(json!("no_entry")).as_deref(), Some("no_entry"));
    let key = cold(json!("key_changed,machine,tool_servers"));
    assert_eq!(key.as_deref(), Some("key_changed,machine,tool_servers"));
    assert_eq!(cold(json!("Key Changed!")), None);
    assert_eq!(of(json!({"startPool": "cold"})), None);
    assert_eq!(of(json!({"startPool": "unshaped", "startPoolWhy": "not_person"})), None);
    assert_eq!(of(json!({"startPool": "warm"})), None);
}

/// cloud-chat-replies-production, 2026-11-28 02:49Z: a chat started on a Cloud VM ran
/// `background` (this daemon's unix socket proves no person to acpmux) and the gateway refused its
/// turns from the interactive reserve with a 429. Every start on a Cloud machine, and a phone's,
/// asks acpmux for `interactive`; a Mac's start leaves the class to acpmux's own person proof.
#[test]
fn a_cloud_start_asks_for_the_interactive_class() {
    let tags = json!({"priority": "interactive"});
    assert_eq!(person_priority_tags(true, false), Some(tags.clone()));
    assert_eq!(person_priority_tags(false, true), Some(tags.clone()));
    assert_eq!(person_priority_tags(true, true), Some(tags));
    assert_eq!(person_priority_tags(false, false), None);
}

/// Each request a fake acpmux saw: its method and its createKey.
type SeenCalls = Arc<Mutex<Vec<(String, Option<String>)>>>;

/// A fake acpmux on a unix socket: `initialize` lists `features`; the first `closes` calls of a
/// method in `close_on` end their connection with no reply (a restart under them); every other
/// call answers `{"sessionId": "s1"}` (or `{}`). Each request's method and createKey is noted.
fn restarting_acpmux(
    features: Value,
    close_on: &'static str,
    closes: usize,
) -> (PathBuf, SeenCalls) {
    acpmux_restarting(features, close_on, closes, false)
}

/// [`restarting_acpmux`]; `typed`: each cut call is first answered with acpmux's stop refusal
/// (`daemon.restarting`, retryable), as acpmux's own stop does (acpmux `shutdown_drain.rs`).
fn acpmux_restarting(
    features: Value,
    close_on: &'static str,
    closes: usize,
    typed: bool,
) -> (PathBuf, SeenCalls) {
    use std::io::{BufRead, BufReader, Write};
    let dir = std::env::temp_dir().join(format!(
        "ras-{}-{}",
        std::process::id(),
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("acpmux.sock");
    let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
    let seen: SeenCalls = Arc::default();
    let noted = seen.clone();
    let closed = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { return };
            let (features, noted, closed) = (features.clone(), noted.clone(), closed.clone());
            std::thread::spawn(move || {
                let mut writer = stream.try_clone().unwrap();
                for line in BufReader::new(stream).lines() {
                    let Ok(line) = line else { return };
                    let request: Value = serde_json::from_str(&line).unwrap();
                    let method = request["method"].as_str().unwrap_or_default().to_owned();
                    let key = request
                        .pointer("/params/_meta/acpmux/createKey")
                        .and_then(Value::as_str)
                        .map(str::to_owned);
                    noted.lock().unwrap().push((method.clone(), key));
                    if method == close_on
                        && closed.fetch_add(1, std::sync::atomic::Ordering::SeqCst) < closes
                    {
                        if typed {
                            // acpmux's stop answers the call it cut, then hangs up.
                            let cut = json!({"jsonrpc": "2.0", "id": request["id"], "error": {
                                "code": -32000, "message": "acpmux is restarting",
                                "data": {"reason": "daemon.restarting",
                                    "errorKind": "daemon.restarting", "retryable": true}}});
                            let _ = writeln!(writer, "{cut}");
                        }
                        let _ = writer.shutdown(std::net::Shutdown::Both);
                        return;
                    }
                    let result = match method.as_str() {
                        "initialize" => json!({"_meta": {"acpmux": {"features": features}}}),
                        "session/new" => json!({"sessionId": "s1"}),
                        _ => json!({"ok": true}),
                    };
                    let reply = json!({"jsonrpc": "2.0", "id": request["id"], "result": result});
                    if writeln!(writer, "{reply}").is_err() {
                        return;
                    }
                }
            });
        }
    });
    (path, seen)
}

/// The daemon's own link to `socket`.
fn own(socket: &std::path::Path) -> AcpmuxSocket {
    AcpmuxSocket::local(socket.to_path_buf())
}

fn creates(seen: &Mutex<Vec<(String, Option<String>)>>) -> Vec<Option<String>> {
    seen.lock()
        .unwrap()
        .iter()
        .filter(|(m, _)| m == "session/new")
        .map(|(_, k)| k.clone())
        .collect()
}

/// cmux run 46175571694 (a Cloud spare's claude start, 2026-11-28 18:17Z): acpmux closed the
/// start's link after the catalog read and the start refused `agent_session.unavailable` ("this
/// daemon has no acpmux to attach to") at once. A `session/new` acpmux closed under is sent
/// again on a new link with the same create key, so the acpmux that comes back answers with the
/// one session (acpmux `hub/create_key.rs`).
#[test]
fn a_create_acpmux_closed_under_is_sent_again_with_its_key() {
    let (socket, seen) = restarting_acpmux(json!(["createKey"]), "session/new", 1);
    let mut link = AcpmuxLink::connect(&socket, |_| {}).unwrap();
    let new = json!({"cwd": "/w", "mcpServers": [], "_meta": {"acpmux": {}}});
    let until = Instant::now() + Duration::from_secs(30);
    let created = create_session(&own(&socket), &mut link, new, until).expect("created");
    assert_eq!(created, json!({"sessionId": "s1"}));
    let keys = creates(&seen);
    assert_eq!(keys.len(), 2, "{keys:?}");
    assert!(keys[0].is_some());
    assert_eq!(keys[0], keys[1], "the resend names the first create's key");
    let _ = std::fs::remove_file(&socket);
}

/// An acpmux that keeps no create keys is never sent a create again (it could make a second
/// agent): the close stays the start's refusal, as before.
#[test]
fn a_create_without_create_keys_is_not_sent_again() {
    let (socket, seen) = restarting_acpmux(json!([]), "session/new", 1);
    let mut link = AcpmuxLink::connect(&socket, |_| {}).unwrap();
    let new = json!({"cwd": "/w", "mcpServers": [], "_meta": {"acpmux": {}}});
    let until = Instant::now() + Duration::from_secs(30);
    let created = create_session(&own(&socket), &mut link, new, until);
    assert_eq!(created, Err(LinkError::Closed));
    assert_eq!(creates(&seen), vec![None]);
    let _ = std::fs::remove_file(&socket);
}

/// The checks before the agent (the mode table, the trust answer) ask again on a new link when
/// acpmux closed under them, as the catalog read already did.
#[test]
fn a_check_acpmux_closed_under_is_asked_again() {
    let (socket, seen) = restarting_acpmux(json!([]), "_acpmux/web_modes", 1);
    let mut link = AcpmuxLink::connect(&socket, |_| {}).unwrap();
    let until = Instant::now() + Duration::from_secs(30);
    let table = ask_again(&own(&socket), &mut link, until, "_acpmux/web_modes", json!({}));
    assert_eq!(table, Ok(json!({"ok": true})));
    let asked = seen.lock().unwrap().iter().filter(|(m, _)| m == "_acpmux/web_modes").count();
    assert_eq!(asked, 2);
    let _ = std::fs::remove_file(&socket);
}

/// The staging Cloud chat proof (cmux run 46167191461, 2026-11-28): acpmux's stop answered the
/// start's `session/new` `daemon.restarting` (retryable) before it hung up, and the start
/// refused. The typed answer is a restart like a close: sent again with the same create key.
#[test]
fn a_create_acpmux_stop_answered_restarting_is_sent_again_with_its_key() {
    let (socket, seen) = acpmux_restarting(json!(["createKey"]), "session/new", 1, true);
    let mut link = AcpmuxLink::connect(&socket, |_| {}).unwrap();
    let new = json!({"cwd": "/w", "mcpServers": [], "_meta": {"acpmux": {}}});
    let until = Instant::now() + Duration::from_secs(30);
    let created = create_session(&own(&socket), &mut link, new, until).expect("created");
    assert_eq!(created, json!({"sessionId": "s1"}));
    let keys = creates(&seen);
    assert_eq!(keys.len(), 2, "{keys:?}");
    assert!(keys[0].is_some());
    assert_eq!(keys[0], keys[1], "the resend names the first create's key");
    let _ = std::fs::remove_file(&socket);
}

/// Without create keys the typed restart answer stays the refusal: a resend could make two.
#[test]
fn a_create_stop_answered_restarting_without_keys_is_not_sent_again() {
    let (socket, seen) = acpmux_restarting(json!([]), "session/new", 1, true);
    let mut link = AcpmuxLink::connect(&socket, |_| {}).unwrap();
    let new = json!({"cwd": "/w", "mcpServers": [], "_meta": {"acpmux": {}}});
    let until = Instant::now() + Duration::from_secs(30);
    let created = create_session(&own(&socket), &mut link, new, until);
    assert!(matches!(created, Err(LinkError::Rpc(..))), "{created:?}");
    assert_eq!(creates(&seen), vec![None]);
    let _ = std::fs::remove_file(&socket);
}

/// A check acpmux's stop answered `daemon.restarting` is asked again on a new link too.
#[test]
fn a_check_stop_answered_restarting_is_asked_again() {
    let (socket, seen) = acpmux_restarting(json!([]), "_acpmux/web_modes", 1, true);
    let mut link = AcpmuxLink::connect(&socket, |_| {}).unwrap();
    let until = Instant::now() + Duration::from_secs(30);
    let table = ask_again(&own(&socket), &mut link, until, "_acpmux/web_modes", json!({}));
    assert_eq!(table, Ok(json!({"ok": true})));
    let asked = seen.lock().unwrap().iter().filter(|(m, _)| m == "_acpmux/web_modes").count();
    assert_eq!(asked, 2);
    let _ = std::fs::remove_file(&socket);
}

/// A start acpmux went away in names its phase, so the next such refusal says where.
#[test]
fn an_unavailable_start_names_its_step() {
    let mut timings = StartTimings::default();
    timings.at("trust");
    let data = timings.refusal_data(Refusal::Unavailable, None).expect("a step");
    assert_eq!(data, json!({"step": "trust", "reason": "acpmux_closed.trust"}));
    assert_eq!(
        super::super::refusal_text(Refusal::Unavailable, &data),
        "this daemon has no acpmux to attach to at trust"
    );
}

/// `hosted_mcp_servers` is a list of plain ids, at most 64: anything else makes the whole start a bad request.
#[test]
fn a_hosted_mcp_pick_is_a_list_of_plain_ids() {
    let params = |servers: Value| -> StartParams {
        serde_json::from_value(
            json!({"surface": 1, "cwd": "/home/u/work", "hosted_mcp_servers": servers}),
        )
        .expect("params parse")
    };
    assert!(params(json!([])).valid());
    assert!(params(json!(["cmux-hosted", "mcps_linear0000000000"])).valid());
    for bad in [json!(["has space"]), json!(["a,b"]), json!([""])] {
        assert_eq!(params(bad.clone()).invalid_field(), Some("hosted_mcp_servers"), "{bad}");
    }
    let many: Vec<String> = (0..65).map(|i| format!("mcps_{i}")).collect();
    assert_eq!(params(json!(many)).invalid_field(), Some("hosted_mcp_servers"));
}

/// The pick reaches acpmux as the session's env only on the caller's own Cloud VM (the app's or the phone's):
/// elsewhere the chat keeps every server. An empty pick is sent as empty (no `cmux-hosted`), not dropped.
#[test]
fn a_hosted_mcp_pick_becomes_session_env_only_on_the_callers_own_cloud_vm() {
    let picked = vec!["cmux-hosted".to_owned(), "mcps_linear".to_owned()];
    assert_eq!(
        hosted_mcp_env(Some(&picked), true),
        Some(json!({"CMUX_HOSTED_MCP_SERVERS": "cmux-hosted,mcps_linear"}))
    );
    assert_eq!(hosted_mcp_env(Some(&[]), true), Some(json!({"CMUX_HOSTED_MCP_SERVERS": ""})));
    assert_eq!(hosted_mcp_env(None, true), None);
    assert_eq!(hosted_mcp_env(Some(&picked), false), None);
}
