use super::*;

/// The `chat.on` setting decides where the chat runs, so a live app that is only slow is waited
/// for: one that answers after 2 s (20 read windows) is still the setting. With the old 1.5 s hard
/// deadline the read was no setting, and a person's Cloud setting started the chat here.
#[test]
fn a_slow_live_app_still_names_the_chat_target() {
    let value = json!({ "ok": true, "result": { "value": "vm:new" } });
    let (socket, app, _dir) = slow_app(vec![(Duration::from_millis(2_000), value)]);
    let read =
        read_setting(&mut connected(&socket), Duration::from_millis(100), Duration::from_secs(30));
    let seen = finish(app);
    assert_eq!(read, Ok(Some("vm:new".to_owned())));
    assert_eq!(seen.len(), 1, "one ask, never resent while the app answered pings: {seen:?}");
    // The read catches up with the daemon first, so a value `cmux config set on` just wrote is read.
    assert_eq!(seen[0]["params"], json!({ "path": "chat.on", "after": "sync" }), "{seen:?}");
}

/// The app's own request deadline passing on a loaded host (`timeout`, `busy`) is asked again
/// while the app lives, until it answers.
#[test]
fn an_app_that_refuses_while_busy_is_asked_again() {
    let busy = json!({ "ok": false, "error": { "code": "timeout", "message": "no reply within 2.0 seconds" } });
    let value = json!({ "ok": true, "result": { "value": "cloud" } });
    let answers = vec![
        (Duration::ZERO, busy.clone()),
        (Duration::ZERO, busy.clone()),
        (Duration::ZERO, json!({ "ok": false, "error": { "code": "busy", "message": "busy" } })),
        (Duration::ZERO, busy),
        (Duration::ZERO, value),
    ];
    let (socket, app, _dir) = slow_app(answers);
    let read =
        read_setting(&mut connected(&socket), Duration::from_millis(50), Duration::from_secs(30));
    finish(app);
    assert_eq!(read, Ok(Some("cloud".to_owned())));
}

/// An app that keeps refusing past the whole wait starts nothing: the answer is a retryable
/// error, not a chat started here when the person's setting may name a Cloud VM. The read window
/// (how long before the app's liveness ping) is 250 ms: with 50 ms, a refusal or a `PONG` a loaded
/// host held past it read as an app that is gone (no setting), 1 run in 5 at 32 test threads.
#[test]
fn an_app_that_never_answers_starts_nothing() {
    let busy = json!({ "ok": false, "error": { "code": "timeout", "message": "no reply" } });
    let answers = (0..200).map(|_| (Duration::from_millis(10), busy.clone())).collect();
    let (socket, app, _dir) = slow_app(answers);
    let read = read_setting(
        &mut connected(&socket),
        Duration::from_millis(250),
        Duration::from_millis(600),
    );
    finish(app);
    let error = read.unwrap_err();
    assert_eq!(error["code"], "app.setting_unanswered", "{error}");
    assert_eq!(error["retryable"], true, "{error}");
}

/// An app that answers its liveness ping but never this ask is held to the whole wait: the read
/// gives up at `total` with `app.setting_unanswered`, not when (or if) the app replies. Before, a
/// pending ask waited as long as pings were answered, so `cmux chat` could hang forever.
///
/// The app answers at 3 s; the read must end before that answer, which is the event this checks
/// (`returned` is set before the app writes). Its windows are 250 ms within a 1 s wait (three
/// pings): with 50 ms, a `PONG` a loaded host held past one window read as an app that is gone (no
/// setting), 2 runs in 5 at 32 test threads; and a 2 s bound on the read's time is gone.
#[test]
fn an_app_that_answers_pings_but_not_the_ask_is_held_to_the_wait() {
    let value = json!({ "ok": true, "result": { "value": "cloud" } });
    let (socket, app, _dir) = slow_app(vec![(Duration::from_secs(3), value)]);
    let read =
        read_setting(&mut connected(&socket), Duration::from_millis(250), Duration::from_secs(1));
    let answered_meanwhile = app.answered.load(std::sync::atomic::Ordering::SeqCst);
    finish(app);
    let error = read.unwrap_err();
    assert_eq!(error["code"], "app.setting_unanswered", "{error}");
    assert_eq!(error["retryable"], true, "{error}");
    assert!(!answered_meanwhile, "the read waited for the app's answer, not the 1 s wait");
}

/// A refusal that will not pass (an app with no `settings.get`) and an unset key are no setting.
#[test]
fn a_refused_or_unset_setting_is_no_setting() {
    let unknown = json!({ "ok": false, "error": { "code": "method_not_found", "message": "no" } });
    let (socket, app, _dir) = slow_app(vec![(Duration::ZERO, unknown)]);
    assert_eq!(
        read_setting(&mut connected(&socket), Duration::from_millis(50), Duration::from_secs(30)),
        Ok(None)
    );
    finish(app);
    let unset = json!({ "ok": true, "result": { "value": null } });
    let (socket, app, _dir) = slow_app(vec![(Duration::ZERO, unset)]);
    assert_eq!(
        read_setting(&mut connected(&socket), Duration::from_millis(50), Duration::from_secs(30)),
        Ok(None)
    );
    finish(app);
}

/// `cmux chat --on studio` used to refuse every machine but this Mac and a Cloud VM
/// (`chat_target.no_route`, "the CLI cannot start one there yet"), though New Agent Chat starts
/// chats on the machines it lists. Now a name the catalog does not route is the acpmux peer of
/// that exact name, as the composer's Environment picker starts one.
#[test]
fn a_machine_new_agent_chat_lists_is_a_peer_route() {
    // Not in the catalog: the peer.
    assert_eq!(at("studio", true), Ok(Route::Peer("studio".into())));
    assert_eq!(at("old", true), Ok(Route::Peer("old".into())), "no state: connected decides");
    // In the catalog with no route of its own, and a peer by that name: the peer.
    assert_eq!(at("box", true), Ok(Route::Peer("box".into())));
    // Named by its catalog id, which no peer has: still no route, and the message says why.
    let by_id = at("machine_box", true).unwrap_err();
    assert_eq!(by_id["code"], "chat_target.no_route");
    assert!(by_id["message"].as_str().unwrap().contains("New Agent Chat lists"), "{by_id}");
    // A peer not connected now: refused with its state, to retry.
    let napping = at("napping", true).unwrap_err();
    assert_eq!(
        (napping["code"].as_str(), napping["retryable"].as_bool()),
        (Some("chat_target.unavailable"), Some(true))
    );
    assert!(napping["message"].as_str().unwrap().contains("reconnecting"), "{napping}");
    // A machine only the hub reaches is no peer a chat starts on.
    assert_eq!(code(at("far", true)), "chat_target.no_route");
    // This Mac, a Cloud VM and a device's own refusal never become a peer.
    assert_eq!(at("local", true), Ok(Route::Here));
    assert_eq!(at("dev", true), Ok(Route::Cloud(Machine::Target("vm-dev".into()))));
    assert_eq!(code(at("machine_term", true)), "chat_target.not_permitted");
    assert_eq!(code(at("twin", true)), "chat_target.ambiguous_device");
    // Neither a device nor a peer.
    assert_eq!(code(at("nowhere", true)), "chat_target.unknown_device");
    // The peers cannot be read: the catalog's refusal, saying so.
    let unread = route(
        Some("studio"),
        Reads {
            catalog: || Ok(catalog()),
            signed_in: || Ok(true),
            cloud_machines: || Ok(listed()),
            peers: || Err("no acpmux".to_owned()),
        },
    )
    .unwrap_err();
    assert_eq!(unread["code"], "chat_target.unknown_device");
    assert_eq!(unread["details"]["peers_unread"], "no acpmux");
}

/// A chat on a peer is `agents chat new --peer PEER` with the start's settings; what it cannot
/// take is refused, never dropped.
#[test]
fn a_peer_chat_is_agents_chat_new_with_the_peer() {
    let go = start(&["--on", "studio", "--agent", "codex", "--cwd", "/srv/app", "go"]);
    assert_eq!(
        peer_words(&words(&["--json"]), &go, "studio").unwrap(),
        words(&[
            "--json",
            "agents",
            "chat",
            "new",
            "--peer",
            "studio",
            "--harness",
            "codex",
            "--cwd",
            "/srv/app",
            "--",
            "go"
        ])
    );
    for refused in [
        &["--on", "studio", "--wait", "go"][..],
        &["--on", "studio", "--from-folder", ".", "go"],
        &["--on", "studio", "--repo", "manaflow-ai/cmux", "go"],
        &["--on", "studio", "--cwd", "relative", "go"],
    ] {
        assert!(peer_words(&[], &start(refused), "studio").is_err(), "{refused:?}");
    }
    let environment = start(&["--on", "studio", "--environment", "env_1", "go"]);
    assert!(in_environment(&environment, Route::Peer("studio".into())).is_err());
}

/// #38355 review F2: the account's list decides before the hub's. A machine revoked on the
/// account that the hub still lists (revocation reaches the hub later) is refused, never
/// started on; so is it by its id.
#[test]
fn a_revoked_machine_the_hub_still_lists_is_refused() {
    let stale_hub = || {
        vec![
            json!({"name": "old", "connected": true, "state": "connected", "via": "hub"}),
            json!({"name": "studio", "connected": true, "state": "connected", "via": "hub"}),
        ]
    };
    for on in ["old", "OLD", "joined:m_old"] {
        let refused = route_or_joined(
            Some(on),
            || {
                route(
                    Some(on),
                    Reads {
                        catalog: || Ok(catalog()),
                        signed_in: || Ok(true),
                        cloud_machines: || Ok(listed()),
                        peers: no_peers,
                    },
                )
            },
            Sources { hub: stale_hub, rows: || Ok(joined_rows()) },
        );
        assert_eq!(code(refused), "chat_target.revoked", "--on {on}");
    }
}

/// #38355 review F3: a name matches without regard to case, and the start names the machine
/// as the account (and the hub) spell it: `--on STUDIO` sends `--machine studio`.
#[test]
fn a_joined_machine_named_in_another_case_starts_under_its_own_name() {
    let found = on_joined("STUDIO", Some(joined_rows()));
    assert_eq!(found, joined_at(Some("m_studio"), "studio", "studio"));
    let Ok(Route::Joined(machine)) = found else { unreachable!() };
    let sent = joined::start_words(&start(&["--on", "STUDIO", "go"]), &machine, "n").unwrap();
    assert_eq!(sent, words(&["session", "start", "n", "--machine", "studio", "--json"]));
    // A label in another case: the account's label and the hub's host name.
    assert_eq!(
        on_joined("desk mac", Some(joined_rows())),
        joined_at(Some("m_desk"), "Desk Mac", "desk-2")
    );
}

/// #38355 review F1: `cmux acp` starts with no cmux credential in its environment (the list
/// every `cmux` child is started without), whatever this process has; other variables pass.
#[test]
fn cmux_acp_starts_without_the_cmux_credentials() {
    for name in [
        "CMUX_JOIN",
        "CMUX_CLOUD_ACCESS_TOKEN",
        "CMUX_WORKFLOW_RUNNER_TOKEN",
        "CMUX_PROVIDER_WORKSPACE_AUTHORITY",
        "CMUX_RELAY_HMAC_SECRET",
        "CMUX_PANE_APP_CREDENTIAL",
        "WEFT_ADMIN_TOKEN",
        "WEFT_TICKET_SEED",
        "CLOUDSDK_AUTH_ACCESS_TOKEN",
        "GOOGLE_OAUTH_ACCESS_TOKEN",
        "FREESTYLE_API_KEY",
        "CMUX_MACHINE_CREDENTIAL",
        "CMUX_PRO_KEY",
        "MODELS_CATALOG_TOKEN",
    ] {
        assert!(crate::host::CREDENTIAL_ENV.contains(&name), "missing {name}");
    }
    let mut shell = cmux_process::Command::new("/bin/sh");
    shell
        .args([
            "-c",
            r#"printf '{"join":"%s","token":"%s","google":"%s","weft":"%s","machine":"%s","runner":"%s","keep":"%s","argv":"%s"}' "${CMUX_JOIN-unset}" "${CMUX_CLOUD_ACCESS_TOKEN-unset}" "${GOOGLE_OAUTH_ACCESS_TOKEN-unset}" "${WEFT_ADMIN_TOKEN-unset}" "${CMUX_MACHINE_CREDENTIAL-unset}" "${CMUX_WORKFLOW_RUNNER_TOKEN-unset}" "${KEEP_ME-unset}" "$0 $1 $2""#,
        ])
        .env("CMUX_JOIN", "cmj_secret")
        .env("CMUX_CLOUD_ACCESS_TOKEN", "bearer_secret")
        .env("GOOGLE_OAUTH_ACCESS_TOKEN", "google_secret")
        .env("WEFT_ADMIN_TOKEN", "weft_secret")
        .env("CMUX_MACHINE_CREDENTIAL", "machine_secret")
        .env("CMUX_WORKFLOW_RUNNER_TOKEN", "runner_secret")
        .env("KEEP_ME", "kept");
    let command = joined::acp_command(shell, &["host", "ls"], None);
    let seen = joined::run_acp(command, &["host", "ls"], None, Duration::from_secs(60)).unwrap();
    assert_eq!(seen["join"], "unset", "{seen}");
    assert_eq!(seen["token"], "unset", "{seen}");
    assert_eq!(seen["google"], "unset", "{seen}");
    assert_eq!(seen["weft"], "unset", "{seen}");
    assert_eq!(seen["machine"], "unset", "{seen}");
    assert_eq!(seen["runner"], "unset", "{seen}");
    assert_eq!(seen["keep"], "kept", "{seen}");
    assert_eq!(seen["argv"], "acp host ls", "{seen}");
}

/// Chat-move readback 46240282204: `cmux chat move` under a HOME that is not the app's (a CI
/// step's) derived another acpmux home, and `session place` there failed with `Permission
/// denied`. The socket a chat verb names (the app's own) reaches `cmux acp`; none keeps this
/// process's own.
#[test]
fn cmux_acp_reaches_the_socket_the_chat_verb_names() {
    let read = |socket: Option<&std::path::Path>| {
        let mut shell = cmux_process::Command::new("/bin/sh");
        shell
            .args(["-c", r#"printf '{"socket":"%s"}' "${ACPMUX_SOCKET-unset}""#])
            .env("ACPMUX_SOCKET", "/tmp/own.sock");
        let command = joined::acp_command(shell, &["session", "place"], socket);
        joined::run_acp(command, &["session", "place"], None, Duration::from_secs(60)).unwrap()
    };
    let app = std::path::Path::new("/tmp/acpmux-501/app.sock");
    assert_eq!(read(Some(app))["socket"], "/tmp/acpmux-501/app.sock");
    assert_eq!(read(None)["socket"], "/tmp/own.sock");
}

/// The SHIP review's follow-up: a `cmux acp` that never answers is ended at the limit and the
/// answer is `acpmux.timeout`, not a wait with no end.
#[test]
fn a_cmux_acp_that_hangs_ends_with_a_timeout_error() {
    let mut hang = cmux_process::Command::new("/bin/sh");
    hang.args(["-c", "exec sleep 600"]);
    let began = std::time::Instant::now();
    let answer =
        joined::run_acp(hang, &["send", "h/n", "-"], Some("hi"), Duration::from_millis(300));
    let error = answer.unwrap_err();
    assert_eq!(error["code"], "acpmux.timeout", "{error}");
    assert_eq!(error["retryable"], true);
    assert!(began.elapsed() < Duration::from_secs(20), "{:?}", began.elapsed());
}

/// #38355 review 2a: without the account's list nothing says a machine the hub lists is still
/// the person's (the hub may list a revoked one), so it is refused as unverified, never started
/// on with no id.
#[test]
fn a_machine_only_the_hub_lists_is_refused_when_the_account_cannot_be_read() {
    for name in ["desk-2", "Desk-2", "studio"] {
        let refused = on_joined(name, None).unwrap_err();
        assert_eq!(refused["code"], "chat_target.unverified", "{name}: {refused}");
        assert_eq!(refused["retryable"], false);
        let message = refused["message"].as_str().unwrap();
        assert!(message.contains("could not be verified against your account"), "{message}");
        assert!(message.contains("not signed in"), "{message}");
        assert!(refused["details"]["next"].as_str().unwrap().contains("cmux login"), "{refused}");
    }
    // A name neither list names keeps the catalog's own refusal.
    assert_eq!(code(on_joined("nowhere", None)), "chat_target.unknown_device");
}

/// #38355 review 1: the prompt was written before the bound started, so a prompt larger than a
/// pipe to a `cmux acp` that never reads its stdin hung for as long as it ran. It is written
/// inside the bound now: the answer is `acpmux.timeout` at the limit.
#[test]
fn a_large_prompt_to_a_cmux_acp_that_never_reads_ends_with_a_timeout() {
    let mut deaf = cmux_process::Command::new("/bin/sh");
    // Never reads its stdin; ends on its own after 8 s, so the unbounded write ends too.
    deaf.args(["-c", "exec sleep 8"]);
    let prompt = "x".repeat(1 << 20);
    let began = std::time::Instant::now();
    let answer =
        joined::run_acp(deaf, &["send", "h/n", "-"], Some(&prompt), Duration::from_millis(300));
    let elapsed = began.elapsed();
    let error = answer.unwrap_err();
    assert_eq!(error["code"], "acpmux.timeout", "{error}");
    assert!(elapsed < Duration::from_secs(4), "{elapsed:?}");
}

/// A fake `cmux acp`: each call takes `slow` (or its whole limit, when that is shorter, and then
/// times out as [`joined::run_acp`] does); records each call's words and limit.
fn slow_acp<'a>(
    slow: Duration,
    answer: impl Fn(&[&str]) -> Value + 'a,
    calls: &'a std::cell::RefCell<Vec<(String, Duration)>>,
) -> impl FnMut(&[&str], Option<&str>, Duration) -> Result<Value, Value> + 'a {
    move |words, _stdin, limit| {
        calls.borrow_mut().push((words.join(" "), limit));
        if limit < slow {
            std::thread::sleep(limit);
            return Err(json!({"code": "acpmux.timeout", "retryable": true}));
        }
        std::thread::sleep(slow);
        Ok(answer(words))
    }
}

/// #38355 review 3: each `cmux acp` call of a start had its own 120 s and the receipt loop
/// checked the deadline only between reads, so a start could take 360 s under an error that
/// said 120 s. One deadline bounds them all now: two calls of 0.9 s under a 1 s deadline end
/// at the deadline, the second given only what was left.
#[test]
fn two_slow_calls_end_at_the_one_start_deadline() {
    let calls = std::cell::RefCell::new(Vec::new());
    let pending = |words: &[&str]| {
        if words.first() == Some(&"session") && words.get(1) == Some(&"start") {
            json!({"messageId": "m1", "state": "queued"})
        } else {
            json!({"state": "queued"})
        }
    };
    let steps = joined::Steps {
        words: &["session", "start", "n", "--machine", "studio", "--json"],
        target: "studio/n",
        prompt: Some("go"),
        receipt: true,
    };
    let limit = Duration::from_secs(1);
    let began = std::time::Instant::now();
    let answer = joined::start_chat(
        &steps,
        limit,
        Duration::from_millis(10),
        slow_acp(Duration::from_millis(900), pending, &calls),
    );
    let elapsed = began.elapsed();
    let error = answer.unwrap_err();
    assert_eq!(error["code"], "chat_target.unavailable", "{error}");
    assert!(error["message"].as_str().unwrap().contains("after 1s"), "{error}");
    assert!(elapsed < limit + Duration::from_millis(300), "{elapsed:?} for a {limit:?} deadline");
    let calls = calls.into_inner();
    assert!(calls.len() >= 2, "{calls:?}");
    assert!(calls.iter().skip(1).all(|(_, left)| *left < Duration::from_millis(200)), "{calls:?}");
}

/// #38355 review 4: a first prompt whose send timed out answered `retryable: true`, but it may
/// have been delivered, so a retry sent it twice. It is not retryable now, and says which
/// prompt id to look for. The send waits only for acceptance (`--no-wait`): a peer link's
/// `--wait` waits for the whole turn.
#[test]
fn a_first_prompt_not_confirmed_in_time_is_not_retryable() {
    let calls = std::cell::RefCell::new(Vec::new());
    let started = |words: &[&str]| {
        if words.first() == Some(&"send") {
            json!({"deliveryId": "mesh:1", "status": "queued"})
        } else {
            json!({"messageId": "m1", "state": "delivered", "detail": "s1"})
        }
    };
    let steps = joined::Steps {
        words: &["session", "start", "n", "--machine", "studio", "--json"],
        target: "studio/n",
        prompt: Some("go"),
        receipt: true,
    };
    // The start answers at once; the send takes longer than the deadline.
    let mut acp = slow_acp(Duration::ZERO, started, &calls);
    let mut slow_send = |words: &[&str], stdin: Option<&str>, limit: Duration| {
        if words.first() == Some(&"send") {
            std::thread::sleep(limit);
            return Err(json!({"code": "acpmux.timeout", "retryable": true}));
        }
        acp(words, stdin, limit)
    };
    let answer = joined::start_chat(
        &steps,
        Duration::from_millis(500),
        Duration::from_millis(10),
        &mut slow_send,
    );
    let error = answer.unwrap_err();
    assert_eq!(error["code"], "acpmux.timeout", "{error}");
    assert_eq!(error["retryable"], false, "{error}");
    assert!(error["message"].as_str().unwrap().contains("do not send it again"), "{error}");
    assert!(
        error["details"]["prompt_id"].as_str().is_some_and(|id| id.starts_with("cmux-chat-")),
        "{error}"
    );
    // Accepted once queued, never after the turn; queued behind a running turn.
    let words = joined::send_words("studio/n", "cmux-chat-0001");
    assert!(words.iter().any(|word| word == "--no-wait"), "{words:?}");
    assert!(words.iter().any(|word| word == "--no-steer"), "{words:?}");
    assert!(!words.iter().any(|word| word == "--wait"), "{words:?}");
    let id = words.iter().position(|word| word == "--prompt-id").unwrap();
    assert_eq!(words[id + 1], "cmux-chat-0001");
    // Started, then sent: both answers.
    let calls = std::cell::RefCell::new(Vec::new());
    let (receipt, sent) = joined::start_chat(
        &steps,
        Duration::from_secs(5),
        Duration::from_millis(10),
        slow_acp(Duration::ZERO, started, &calls),
    )
    .unwrap();
    assert_eq!(receipt["detail"], "s1");
    assert_eq!(sent.unwrap()["status"], "queued");
}

/// acpmux's peers as `acp host ls` lists them on a person's laptop: ssh peers added with
/// `acpmux machine add` (no `via`), one down, and a machine only the hub reaches.
fn laptop_peers() -> Vec<Value> {
    vec![
        json!({"name": "test-peer-3", "carrier": "ssh", "connected": true,
               "state": "connected"}),
        json!({"name": "test-down-host", "carrier": "ssh", "connected": false, "state": "down",
               "error": "ssh: connect to host test-down-host port 22: Operation timed out"}),
        json!({"name": "test-peer-6", "connected": true, "state": "connected",
               "via": "hub"}),
    ]
}

/// `route_or_joined` on the laptop: no catalog device has these names, and the account's list
/// must not be needed for a machine acpmux reaches itself.
fn on_laptop(on: &str, rows: impl FnOnce() -> Result<Vec<Value>, String>) -> Result<Route, Value> {
    route_or_joined(
        Some(on),
        || {
            route(
                Some(on),
                Reads {
                    catalog: || Ok(catalog()),
                    signed_in: || Ok(true),
                    cloud_machines: || Ok(listed()),
                    peers: no_peers,
                },
            )
        },
        Sources { hub: laptop_peers, rows },
    )
}

/// `acpmux machine add test-peer-3` made it `connected` in `acpmux machine
/// ls`, with sessions listed as test-peer-3/NAME, but `cmux chat --on test-peer-3`
/// answered `chat_target.unknown_device` ("no connected device has the id test-peer-3"):
/// only a machine joined through the hub was a target. Every machine acpmux reaches is one
/// now, by its acpmux name in any case, with no sign-in.
#[test]
fn a_machine_acpmux_reaches_itself_is_a_chat_target() {
    let unread = || -> Result<Vec<Value>, String> { panic!("read the account's list") };
    assert_eq!(on_laptop("test-peer-3", unread), peer_at("test-peer-3"));
    assert_eq!(on_laptop("Test-Peer-3", unread), peer_at("test-peer-3"));
    // Signed out, it still starts: nothing about it is the account's.
    let signed_out = || Err("not signed in".to_owned());
    assert_eq!(on_laptop("test-peer-3", signed_out), peer_at("test-peer-3"));
    // A peer acpmux cannot reach now is refused as retryable, saying why and what to run.
    let down = on_laptop("test-down-host", unread).unwrap_err();
    assert_eq!(down["code"], "chat_target.unavailable", "{down}");
    assert_eq!(down["retryable"], true);
    let message = down["message"].as_str().unwrap();
    assert!(message.contains("acpmux cannot reach test-down-host now"), "{message}");
    assert!(message.contains("Operation timed out"), "{message}");
    assert!(down["details"]["next"].as_str().unwrap().contains("machine status test-down-host"));
    // A machine only the hub lists still takes the account's check (unverified signed out).
    assert_eq!(code(on_laptop("test-peer-6", signed_out)), "chat_target.unverified");
    // `joined:ID` never names a peer, and a name nothing lists keeps the catalog's refusal.
    assert_eq!(code(on_laptop("joined:test-peer-3", signed_out)), "chat_target.unknown_device");
    assert_eq!(code(on_laptop("nowhere", || Ok(Vec::new()))), "chat_target.unknown_device");
    // The fixtures' `box` is an ssh peer and a catalog device with no CLI route: acpmux starts it.
    let found = route_or_joined(
        Some("box"),
        || {
            route(
                Some("box"),
                Reads {
                    catalog: || Ok(catalog()),
                    signed_in: || Ok(true),
                    cloud_machines: || Ok(listed()),
                    peers: no_peers,
                },
            )
        },
        Sources { hub, rows: || Ok(joined_rows()) },
    );
    assert!(matches!(found, Ok(Route::Joined(JoinedMachine { carrier: Carrier::Peer, .. }))));
}

/// The start on a peer is acpmux's own `new --machine HOST`, detached, with the harness and
/// folder; it answers once the session runs, so no receipt is read.
#[test]
fn a_peer_start_is_acpmuxs_new_on_that_machine() {
    let Ok(Route::Joined(machine)) = peer_at("test-peer-3") else { unreachable!() };
    assert_eq!(machine.placement(), "peer:test-peer-3");
    let full = start(&["--on", "x", "--agent", "codex", "--model", "gpt-6", "--cwd", "/w", "go"]);
    assert_eq!(
        joined::start_words(&full, &machine, "n").unwrap(),
        words(&[
            "new",
            "--machine",
            "test-peer-3",
            "-n",
            "n",
            "-d",
            "-m",
            "codex/gpt-6",
            "--cwd",
            "/w",
            "--json"
        ])
    );
    let calls = std::cell::RefCell::new(Vec::new());
    let answers = |words: &[&str]| match words.first() {
        Some(&"new") => json!({"sessionId": "s-1", "name": "n", "state": "ready"}),
        Some(&"send") => json!({"status": "delivered"}),
        other => panic!("{other:?} called"),
    };
    let steps = joined::Steps {
        words: &["new", "--machine", "test-peer-3", "-n", "n", "-d", "--json"],
        target: "test-peer-3/n",
        prompt: Some("go"),
        receipt: false,
    };
    let (started, sent) = joined::start_chat(
        &steps,
        Duration::from_secs(5),
        Duration::from_millis(10),
        slow_acp(Duration::ZERO, answers, &calls),
    )
    .unwrap();
    let said: Vec<String> = calls.into_inner().into_iter().map(|(words, _)| words).collect();
    assert_eq!(said.len(), 2, "{said:?}");
    assert!(said[1].starts_with("send test-peer-3/n - --no-wait"), "{said:?}");
    // The answer keeps the record's id and name, not its whole 27 KB.
    let answer = joined::start_answer(&machine, "test-peer-3/n", started, sent);
    assert_eq!(answer["placement"], "peer:test-peer-3");
    assert_eq!(answer["remote_session_id"], "s-1");
    assert_eq!(answer["start"], json!({"sessionId": "s-1", "name": "n"}));
    assert_eq!(answer["next"]["wait"], "cmux chat wait test-peer-3/n");
}

/// A fake `cmux acp` for a wait: `acp wait` answers `waits` in turn, `session info` `infos`.
fn wait_acp<'a>(
    waits: &'a std::cell::RefCell<Vec<Result<Value, Value>>>,
    infos: &'a std::cell::RefCell<Vec<Value>>,
    said: &'a std::cell::RefCell<Vec<String>>,
) -> impl FnMut(&[&str], Option<&str>, Duration) -> Result<Value, Value> + 'a {
    move |words, _stdin, _limit| {
        said.borrow_mut().push(words.join(" "));
        match words.first() {
            Some(&"wait") => waits.borrow_mut().remove(0),
            Some(&"session") => Ok(infos.borrow_mut().remove(0)),
            other => panic!("{other:?} called"),
        }
    }
}

fn waited(status: &str, reply: &str) -> Value {
    json!({"sessions": [{"name": "h/n", "status": status, "reply": reply, "error": null,
                         "pendingPermissions": 0}], "timedOut": false})
}

/// `cmux chat --on MACHINE --wait` was refused ("--wait and --timeout wait for
/// a chat here or in Cloud"). It waits through `acpmux wait` now, and a wait that came back
/// before the prompt's turn began (the chat still idle from the turn before) waits again.
#[test]
fn a_wait_on_another_machine_is_for_the_prompts_turn() {
    let said = std::cell::RefCell::new(Vec::new());
    // The first wait sees the turn before (the count is still 1); the second, the new turn.
    let waits = std::cell::RefCell::new(vec![
        Ok(waited("ready", "the old reply")),
        Ok(waited("ready", "ok")),
    ]);
    let infos = std::cell::RefCell::new(vec![
        json!({"turnCount": 1, "status": "ready"}),
        json!({"turnCount": 2, "status": "ready"}),
    ]);
    let outcome =
        joined::wait_turn("h/n", Some(1), Duration::from_secs(30), wait_acp(&waits, &infos, &said));
    let Outcome::Done(answer) = outcome else { panic!("{outcome:?}") };
    assert_eq!(answer["reply"], "ok");
    assert_eq!(answer["session_id"], "h/n");
    assert_eq!(answer["follow_up"]["wait"], "cmux chat wait h/n");
    let said = said.into_inner();
    assert_eq!(said.iter().filter(|words| words.starts_with("wait h/n --timeout ")).count(), 2);
    // `chat wait` (no baseline) takes the first answer and reads no info.
    let said = std::cell::RefCell::new(Vec::new());
    let waits = std::cell::RefCell::new(vec![Ok(waited("ready", "last reply"))]);
    let infos = std::cell::RefCell::new(Vec::new());
    let outcome =
        joined::wait_turn("h/n", None, Duration::from_secs(30), wait_acp(&waits, &infos, &said));
    assert!(matches!(&outcome, Outcome::Done(answer) if answer["reply"] == "last reply"));
    assert_eq!(said.into_inner().len(), 1);
    // An info acpmux cannot answer leaves the wait's word: never a wait with no end.
    let said = std::cell::RefCell::new(Vec::new());
    let waits = std::cell::RefCell::new(vec![Ok(waited("ready", "ok"))]);
    let infos = std::cell::RefCell::new(vec![json!({"error": {"code": "no_session"}})]);
    let outcome =
        joined::wait_turn("h/n", Some(0), Duration::from_secs(30), wait_acp(&waits, &infos, &said));
    assert!(matches!(&outcome, Outcome::Done(answer) if answer["reply"] == "ok"));
}

/// acpmux's wait exits 3 at its timeout and 2 on a permission, its answer on stdout: they are
/// `chat.wait_timeout` (exit 3) and `chat.permission_waiting` (exit 2), as for a chat here.
#[test]
fn a_wait_on_another_machine_times_out_and_stops_at_a_permission_as_here() {
    let failed =
        |answer: Value| Err(json!({"code": "acpmux.failed", "details": {"answer": answer}}));
    let run = |first: Result<Value, Value>| {
        let said = std::cell::RefCell::new(Vec::new());
        let waits = std::cell::RefCell::new(vec![first]);
        let infos = std::cell::RefCell::new(Vec::new());
        joined::wait_turn("h/n", None, Duration::from_secs(30), wait_acp(&waits, &infos, &said))
    };
    let Outcome::Failed { error, exit } = run(failed(json!({"sessions": [], "timedOut": true})))
    else {
        panic!("done")
    };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.wait_timeout"), 3), "{error}");
    assert_eq!(error["details"]["answer"]["timed_out"], true);
    let mut blocked = waited("permission", "");
    blocked["sessions"][0]["pendingPermissions"] = json!(1);
    let Outcome::Failed { error, exit } = run(failed(blocked)) else { panic!("done") };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.permission_waiting"), 2), "{error}");
    // A failure with no answer is the chat lost (exit 1), not a hang.
    let Outcome::Failed { error, exit } = run(Err(json!({"code": "acpmux.unreachable"}))) else {
        panic!("done")
    };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.lost"), 1), "{error}");
    // The start's ids stay in the answer `--wait` prints.
    let done = joined::with_answer(
        Outcome::Done(json!({"reply": "ok"})),
        json!({"session_id": "h/n", "placement": "peer:h", "reply": "not this"}),
    );
    let Outcome::Done(answer) = done else { unreachable!() };
    assert_eq!(
        (answer["reply"].as_str(), answer["placement"].as_str()),
        (Some("ok"), Some("peer:h"))
    );
}

/// `acp wait` prints its answer pretty and exits 2 or 3: the whole answer is kept with the
/// failure (it was lost: only a single JSON line was parsed on a failing exit).
#[test]
fn a_failing_cmux_acp_keeps_its_pretty_answer() {
    let mut shell = cmux_process::Command::new("/bin/sh");
    shell.args(["-c", "printf '{\\n  \"timedOut\": true,\\n  \"sessions\": []\\n}\\n'; exit 3"]);
    let error =
        joined::run_acp(shell, &["wait", "h/n"], None, Duration::from_secs(60)).unwrap_err();
    assert_eq!(error["code"], "acpmux.failed", "{error}");
    assert_eq!(error["details"]["answer"]["timedOut"], true, "{error}");
}

/// A refusal acpmux says may be asked again stays retryable (chat-move readback pass 5, run
/// 46331554035: `auto.unreachable` with `retryable: true` read back as `retryable: false`); one
/// that says nothing is not.
#[test]
fn a_failing_cmux_acp_keeps_whether_it_may_be_asked_again() {
    let run = |script: &str| {
        let mut shell = cmux_process::Command::new("/bin/sh");
        shell.args(["-c", script]);
        joined::run_acp(shell, &["session", "place"], None, Duration::from_secs(60)).unwrap_err()
    };
    let again = run(
        r#"printf '%s' '{"error":{"code":"runtime","data":{"reason":"auto.unreachable","retryable":true},"retryable":true}}' >&2; exit 1"#,
    );
    assert_eq!(
        (again["code"].as_str(), &again["retryable"]),
        (Some("acpmux.failed"), &json!(true)),
        "{again}"
    );
    let final_ = run(
        r#"printf '%s' '{"error":{"code":"runtime","data":{"reason":"auto.off","retryable":false}}}' >&2; exit 1"#,
    );
    assert_eq!(final_["retryable"], json!(false), "{final_}");
    let plain = run("echo boom >&2; exit 1");
    assert_eq!(plain["retryable"], json!(false), "{plain}");
}

/// Door A timing run (doora-timing, 2026-11-16): `cmux device add` printed
/// `cmux chat --on doora-vm-1 --prompt '…'`, and on a Mac with no cmux session running that
/// line failed in 0 s with "cannot connect to cmux session": the catalog read had no app to
/// ask, and that refusal was final. With no session, the joined machine is still found through
/// acpmux and the account, which need no app.
#[test]
fn the_line_device_add_prints_finds_the_machine_with_no_cmux_session() {
    let no_session = || {
        Err(json!({"code": "daemon.unreachable", "message": "cannot connect to cmux session",
                   "details": {}, "retryable": true}))
    };
    let on = |on: &'static str| {
        route_or_joined(
            Some(on),
            || {
                route(
                    Some(on),
                    Reads {
                        catalog: no_session,
                        signed_in: || Ok(true),
                        cloud_machines: || Ok(listed()),
                        peers: unread_peers,
                    },
                )
            },
            Sources {
                hub: || vec![json!({"name": "doora-vm-1", "connected": true, "via": "hub"})],
                rows: || {
                    Ok(vec![json!({"kind": "joined", "id": "m_vm1", "name": "doora-vm-1",
                                   "hostname": "doora-vm-1", "state": "online"})])
                },
            },
        )
    };
    assert_eq!(on("doora-vm-1"), joined_at(Some("m_vm1"), "doora-vm-1", "doora-vm-1"));
    // A name no joined machine has keeps the session's own refusal.
    assert_eq!(on("nowhere").unwrap_err()["code"], "daemon.unreachable");
}

/// Door A timing run: two Ubuntu VMs added as doora-vm-1 and doora-vm-2 both have the host
/// name `ubuntu`. A current acpmux heartbeats with the name it joined with, so the hub lists
/// `doora-vm-1`: the chat goes to that host, never to the shared host name.
#[test]
fn a_joined_machine_is_reached_by_the_name_it_joined_with_not_its_host_name() {
    let rows = || {
        Ok(vec![
            json!({"kind": "joined", "id": "m_vm1", "name": "doora-vm-1", "hostname": "ubuntu",
                   "state": "online"}),
            json!({"kind": "joined", "id": "m_vm2", "name": "doora-vm-2", "hostname": "ubuntu",
                   "state": "online"}),
        ])
    };
    let hub = || {
        vec![
            json!({"name": "doora-vm-1", "connected": true, "via": "hub"}),
            json!({"name": "doora-vm-2", "connected": true, "via": "hub"}),
        ]
    };
    for (name, id) in [("doora-vm-1", "m_vm1"), ("doora-vm-2", "m_vm2")] {
        let found = route_or_joined(
            Some(name),
            || {
                route(
                    Some(name),
                    Reads {
                        catalog: || Ok(catalog()),
                        signed_in: || Ok(true),
                        cloud_machines: || Ok(listed()),
                        peers: || Ok(peers()),
                    },
                )
            },
            Sources { hub, rows },
        );
        assert_eq!(found, joined_at(Some(id), name, name));
    }
}

/// own-machine-parity run 45367945285: two tagged builds signed in on one Mac (A and B, one host
/// name), and the hub listing neither yet. A's Machines list shows B joined and connected; the
/// account rows come from that list ([`joined::rows_from_app_list`]), so `--on B` (by its name or
/// its `joined:ID`) starts on B by the name it joined with, never on the host name A shares.
#[test]
fn a_machine_the_apps_list_shows_joined_is_a_chat_target_by_the_name_it_joined_with() {
    let row_of = |id: &str, name: &str, state: &str| {
        json!({"id": format!("joined:{id}"), "kind": "joined", "name": name, "online": true,
               "linkState": "connected",
               "joined": {"id": id, "name": name, "hostname": "workstation-a", "state": state,
                          "platform": "macos"}})
    };
    let app_list = json!({"machines": [
        {"id": "local", "kind": "local", "name": "This Mac", "joined": null},
        {"id": "vm_1", "kind": "cloud", "name": "cmux-vm", "joined": null},
        row_of("m_a", "workstation-a-iospair-90001", "online"),
        row_of("m_b", "workstation-a-iospair-90002", "online"),
        row_of("m_old", "mac-0001-iospair-90002", "offline"),
    ]});
    let rows = joined::rows_from_app_list(&app_list);
    assert_eq!(rows.len(), 3, "only the joined rows, as account rows: {rows:?}");
    assert!(rows.iter().all(|row| row["kind"] == "joined"));
    let on = |on: &str| {
        route_or_joined(
            Some(on),
            || {
                route(
                    Some(on),
                    Reads {
                        catalog: || Ok(catalog()),
                        signed_in: || Ok(true),
                        cloud_machines: || Ok(listed()),
                        peers: no_peers,
                    },
                )
            },
            Sources { hub: Vec::new, rows: || Ok(joined::rows_from_app_list(&app_list)) },
        )
    };
    let b = joined_at(Some("m_b"), "workstation-a-iospair-90002", "workstation-a-iospair-90002");
    assert_eq!(on("workstation-a-iospair-90002"), b);
    assert_eq!(on("joined:m_b"), b);
    // A host name only one live machine has is still what an older acpmux heartbeats with.
    let single = || {
        Ok(vec![json!({"kind": "joined", "id": "m_desk", "name": "Desk Mac",
                       "hostname": "desk-2", "state": "online"})])
    };
    let desk = route_or_joined(
        Some("Desk Mac"),
        || Err(json!({"code": "chat_target.unknown_device"})),
        Sources { hub: Vec::new, rows: single },
    );
    assert_eq!(desk, joined_at(Some("m_desk"), "Desk Mac", "desk-2"));
}

/// cmux#46701: `cmux chat --on cloud` takes what the composer's Cloud start picks: harness,
/// model, effort, mode, and a folder (`--cwd`, `--from-folder`) or No folder (`--no-folder`).
/// Each reaches `cloud start-chat`, which checks them again.
#[test]
fn a_cloud_chat_takes_the_composers_effort_mode_and_no_folder() {
    let cloud = start(&[
        "--on",
        "cloud",
        "--harness",
        "codex",
        "--model",
        "gpt-x",
        "--effort",
        "high",
        "--mode",
        "plan",
        "--no-folder",
        "-p",
        "1+1?",
    ]);
    assert!(cloud.no_folder);
    let words_out = cloud_words(&cloud, &Machine::New).unwrap();
    assert_eq!(
        words_out,
        words(&[
            "--prompt",
            "1+1?",
            "--agent",
            "codex",
            "--model",
            "gpt-x",
            "--effort",
            "high",
            "--mode",
            "plan",
            "--no-folder",
        ])
    );
    let crate::cloud_start_chat::Parsed::Run(request) =
        crate::cloud_start_chat::parse(&words_out, || Ok(String::new())).unwrap()
    else {
        panic!("help")
    };
    assert_eq!((request.effort.as_deref(), request.mode.as_deref()), (Some("high"), Some("plan")));
    assert!(TAKES_VALUE.contains(&"--effort") && TAKES_VALUE.contains(&"--mode"));
    assert!(USAGE.get().contains("--effort EFFORT") && USAGE.get().contains("--no-folder"));
}

#[test]
fn no_folder_is_refused_with_a_folder_and_bad_settings_are_refused() {
    for folder in [&["--cwd", "/w"][..], &["--from-folder", "."], &["--repo", "o/n"]] {
        let mut list = vec!["--on", "cloud", "--no-folder", "-p", "go"];
        list.extend_from_slice(folder);
        assert!(parse(&words(&list), None).is_err(), "{list:?}");
    }
    assert!(parse(&words(&["--effort", "a b", "go"]), None).is_err());
    assert!(parse(&words(&["--mode", "-x", "go"]), None).is_err());
}

/// The effort and mode of a chat here go to `agents chat new` (they used to be refused).
#[test]
fn a_chat_here_takes_effort_and_mode_too() {
    let here = start(&["--effort", "low", "--mode", "plan", "hi"]);
    assert_eq!(
        here_words(&[], &here).unwrap(),
        words(&["agents", "chat", "new", "--effort", "low", "--mode", "plan", "--", "hi"])
    );
    here_preflight(&here).unwrap();
}

/// A joined machine's start takes no effort or mode: refused, never dropped.
#[test]
fn a_joined_machine_refuses_effort_and_mode() {
    let machine = JoinedMachine {
        id: None,
        name: "studio".into(),
        host: "studio".into(),
        carrier: Carrier::Hub,
    };
    let error = joined::start_words(&start(&["--effort", "low", "go"]), &machine, "n").unwrap_err();
    assert!(error.0.contains("--effort and --mode"), "{}", error.0);
}

/// What `lane start` passes `cloud start-chat`, by `cmux chat`'s names:
/// a VM made or reused by name, no focus taken, the account and making room.
#[test]
fn a_lane_start_is_one_cmux_chat() {
    assert_eq!(at("vm:new:lane-x", true).unwrap(), Route::Cloud(Machine::Named("lane-x".into())));
    assert_eq!(code(at("vm:new: ", true)), "chat_target.unknown_vm");
    let lane = start(&[
        "--on",
        "vm:new:lane-x",
        "--no-focus",
        "--make-room",
        "--account",
        "team:t1",
        "-p",
        "go",
    ]);
    assert_eq!(
        cloud_words(&lane, &Machine::Named("lane-x".into())).unwrap(),
        words(&[
            "--prompt",
            "go",
            "--name",
            "lane-x",
            "--account",
            "team:t1",
            "--no-focus",
            "--make-room"
        ])
    );
    assert!(parse(&words(&["--account", " ", "go"]), None).is_err());
}

/// `cmux chat ls` (and `acpmux chat ls`, forwarded) started a chat whose prompt was "ls"
/// (ask-cbd4994acf): a lone CLI verb is refused with its command; a sentence or `new WORD` starts.
#[test]
fn a_lone_cli_verb_is_no_prompt() {
    for verb in ["ls", "show", "stop", "info", "last", "status", "history"] {
        let error = verb_not_prompt(&words(&[verb])).expect(verb);
        assert!(error.0.contains("no chat was started"), "{verb}: {}", error.0);
    }
    assert!(verb_not_prompt(&words(&["ls"])).unwrap().0.contains("cmux chats ls"));
    assert!(verb_not_prompt(&words(&["fix the tests"])).is_none());
    assert!(verb_not_prompt(&words(&["ls", "the", "files"])).is_none());
    assert!(verb_not_prompt(&words(&["hello"])).is_none());
    assert!(verb_not_prompt(&[]).is_none());
}

/// `cmux chat ls --json` runs `cmux chats ls --json`; `chat lsx`, `chats ls` and a prompt stay.
#[test]
fn acpmux_list_spellings_run_in_cmux() {
    let mut args = words(&["chat", "ls", "--json"]);
    assert!(list_spellings(&mut args));
    assert_eq!(args, words(&["chats", "ls", "--json"]));
    let mut args = words(&["--json", "chat", "ls"]);
    assert!(list_spellings(&mut args));
    assert_eq!(args, words(&["--json", "chats", "ls"]));
    for (typed, runs) in [
        (&["agents", "ls"][..], &["agent", "ls"][..]),
        (&["agents", "list", "lane"], &["agent", "ls", "lane"]),
    ] {
        let mut args = words(typed);
        assert!(list_spellings(&mut args), "{typed:?}");
        assert_eq!(args, words(runs));
    }
    for kept in [
        &["chat", "lsx"][..],
        &["chats", "ls"],
        &["chat", "ls the files"],
        &["chat"],
        &["session", "ls"],
        &["agents", "snapshot"],
        &["sessions", "lane"],
        &["sessions", "ls"],
        &["sessions"],
        &["--json", "sessions", "--all"],
    ] {
        let mut args = words(kept);
        assert!(!list_spellings(&mut args), "{kept:?}");
        assert_eq!(args, words(kept));
    }
}
