use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;

use super::page::WAIT_MARGIN;
use super::*;

fn args(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

fn call(command: AppCommand) -> (&'static str, Value) {
    match command {
        AppCommand::Call { method, params, .. } => (method, params),
        other => panic!("expected a call, got {other:?}"),
    }
}

/// `cmux window screenshot --out FILE` names a file of the caller's working
/// directory, so the app (which runs elsewhere) gets it absolute; `--out -`
/// (the PNG inline in the reply) and an absolute path go as given.
#[test]
fn screenshot_out_is_made_absolute_except_stdout() {
    let out = |value: &str| {
        let (method, params) =
            call(parse(&args(&["window", "screenshot", "--out", value])).unwrap().unwrap());
        assert_eq!(method, "action.run");
        assert_eq!(params["action"], "window screenshot");
        params["args"]["out"].as_str().unwrap().to_owned()
    };
    let cwd = std::env::current_dir().unwrap();
    assert_eq!(out("shot.png"), cwd.join("shot.png").to_string_lossy());
    assert_eq!(out("-"), "-");
    assert_eq!(out("/tmp/shot.png"), "/tmp/shot.png");
}

#[test]
fn space_mutations_use_the_catalog_actions_and_name_targets() {
    for (words, action, target, action_args) in [
        (&["space", "new", "Work"][..], "space.new", None, json!({"name": "Work"})),
        (&["space", "switch", "Work"][..], "space switch", Some("room:Work"), json!({})),
        (
            &["space", "rename", "Work", "Office"][..],
            "space rename",
            Some("room:Work"),
            json!({"name": "Office"}),
        ),
        (
            &["space", "close", "Work"][..],
            "space delete",
            Some("room:Work"),
            json!({"confirm": true}),
        ),
        (
            &["space", "move", "workspace", "ws_1", "Work"][..],
            "workspace move-to-space",
            Some("workspace:ws_1"),
            json!({"space": "Work"}),
        ),
        (
            &["space", "move", "tab", "tab_1", "Work"][..],
            "tab move-to-space",
            Some("tab:tab_1"),
            json!({"space": "Work"}),
        ),
    ] {
        let Some(command) = parse(&args(words)).unwrap() else { panic!("{words:?}") };
        let (method, params) = call(command);
        assert_eq!(method, "action.run");
        assert_eq!(params["action"], action);
        assert_eq!(params.get("target").and_then(Value::as_str), target);
        // `run_action` leaves `args` out when the action takes none.
        assert_eq!(params.get("args").cloned().unwrap_or_else(|| json!({})), action_args);
    }
}

#[test]
fn space_catalog_actions_keep_their_generic_cli_routes() {
    let (method, params) = call(parse(&args(&["space", "new-window"])).unwrap().unwrap());
    assert_eq!(method, "action.run");
    assert_eq!(params["action"], "space new-window");
    assert_eq!(params["cli"], true);
}

/// A flag is never a positional space name: `space rename --name Office`
/// renames the current space through the catalog action, as it did before the
/// positional forms, instead of targeting a space called `--name`.
#[test]
fn space_flags_are_not_positional_names() {
    for (words, action, target, action_args) in [
        (
            &["space", "rename", "--name", "Office"][..],
            "space rename",
            None,
            json!({"name": "Office"}),
        ),
        (
            &["space", "rename", "--target", "room:Work", "--name", "Office"][..],
            "space rename",
            Some("room:Work"),
            json!({"name": "Office"}),
        ),
        (
            &["space", "delete", "--target", "room:Work", "--confirm"][..],
            "space delete",
            Some("room:Work"),
            json!({"confirm": true}),
        ),
        (
            &["space", "switch", "--target", "room:Work"][..],
            "space switch",
            Some("room:Work"),
            json!({}),
        ),
    ] {
        let Some(command) = parse(&args(words)).unwrap() else { panic!("{words:?}") };
        let (method, params) = call(command);
        assert_eq!(method, "action.run", "{words:?}");
        assert_eq!(params["action"], action, "{words:?}");
        assert_eq!(params.get("target").and_then(Value::as_str), target, "{words:?}");
        assert_eq!(
            params.get("args").cloned().unwrap_or_else(|| json!({})),
            action_args,
            "{words:?}"
        );
    }
}

/// Options after a positional form still reach the action.
#[test]
fn space_positional_forms_keep_trailing_options() {
    let (_, params) =
        call(parse(&args(&["space", "rename", "Work", "Office", "--no-wait"])).unwrap().unwrap());
    assert_eq!(params["action"], "space rename");
    assert_eq!(params["target"], "room:Work");
    assert_eq!(params["args"], json!({"name": "Office"}));
    assert_eq!(params["wait"], false);
}

/// `cmux space set-defaults --cwd DIR` (and every other action's `--cwd`) names
/// a folder of the caller's working directory, so the app gets it absolute:
/// the app runs elsewhere, and a space's default directory must be absolute.
/// `~/…` is left for the app to expand, an empty `--cwd=` still clears, and a
/// bare `--cwd` (true) stays a bool for the app to refuse.
#[test]
fn an_action_cwd_is_made_absolute_except_home_and_empty() {
    let sent = |words: &[&str]| {
        let (method, params) =
            call(run_action("space set-defaults", &args(words), ActionName::Cli).unwrap());
        assert_eq!(method, "action.run");
        params["args"]["cwd"].clone()
    };
    let cwd = std::env::current_dir().unwrap();
    assert_eq!(sent(&["--cwd", "."]), json!(cwd.to_string_lossy()));
    assert_eq!(sent(&["--cwd", "sub"]), json!(cwd.join("sub").to_string_lossy()));
    assert_eq!(sent(&["--cwd=./sub/x"]), json!(cwd.join("sub/x").to_string_lossy()));
    assert_eq!(sent(&["--cwd", "~/x"]), json!("~/x"));
    assert_eq!(sent(&["--cwd", "/srv/app"]), json!("/srv/app"));
    assert_eq!(sent(&["--cwd="]), json!(""));
    assert_eq!(sent(&["--cwd"]), json!(true));
}

/// A remote, cloud or agent action's `--cwd` is a folder on the machine it runs
/// on, so it is sent as typed, never resolved against the caller's directory.
#[test]
fn a_remote_or_cloud_action_cwd_is_sent_as_typed() {
    let sent = |action: &str, name: ActionName| {
        let (_, params) = call(run_action(action, &args(&["--cwd", "."]), name).unwrap());
        params["args"]["cwd"].clone()
    };
    for action in
        ["open-remote", "remote open-terminal-here", "cloud start-session", "agent new-chat"]
    {
        assert_eq!(sent(action, ActionName::Cli), json!("."), "{action}");
    }
    for action in [
        "remote.openRemote",
        "cloudStartSession",
        "palette.newAgentChat",
        "agent.openSessionWorkspace",
    ] {
        assert_eq!(sent(action, ActionName::Any), json!("."), "{action}");
    }
    let cwd = std::env::current_dir().unwrap();
    assert_eq!(sent("tab new", ActionName::Cli), json!(cwd.to_string_lossy()));
}

/// `cmux cloud start-session --from-folder DIR` names a folder of this Mac, and a relative one is
/// of the caller's working directory: the CLI sends it absolute, as `cloud start-chat` makes it
/// (one path, `caller_absolute`); the app checks the folder. `~/…` and an absolute folder go as
/// typed, and its `--cwd` stays a folder on the machine.
#[test]
fn relative_from_folder_of_cloud_start_session_is_made_absolute() {
    let cwd = std::env::current_dir().unwrap();
    for (action, name) in
        [("cloud start-session", ActionName::Cli), ("cloudStartSession", ActionName::Any)]
    {
        let sent = |words: &[&str]| {
            let (method, params) = call(run_action(action, &args(words), name).unwrap());
            assert_eq!(method, "action.run");
            params["args"].clone()
        };
        let sent_folder = |words: &[&str]| sent(words)["fromFolder"].clone();
        assert_eq!(
            sent_folder(&["--from-folder", "src"]),
            json!(cwd.join("src").to_string_lossy())
        );
        assert_eq!(
            sent_folder(&["--from-folder=./app/web"]),
            json!(cwd.join("app/web").to_string_lossy())
        );
        assert_eq!(sent_folder(&["--from-folder", "~/app"]), json!("~/app"));
        assert_eq!(sent_folder(&["--from-folder", "/srv/app"]), json!("/srv/app"));
        assert_eq!(sent(&["--cwd", "."])["cwd"], json!("."), "{action}");
    }
}

/// `cmux cloud new-machine --bootstrap-script FILE` uploads a file of the
/// caller's working directory, so the app gets it absolute; `--persistent`
/// alone is a true flag and `--size` keeps its value.
#[test]
fn new_machine_bootstrap_script_is_made_absolute() {
    let (method, params) = call(
        run_action(
            "cloud new-machine",
            &args(&[
                "--persistent",
                "--size",
                "medium",
                "--bootstrap",
                "lane",
                "--bootstrap-script",
                "boot.sh",
            ]),
            ActionName::Cli,
        )
        .unwrap(),
    );
    assert_eq!(method, "action.run");
    let cwd = std::env::current_dir().unwrap();
    assert_eq!(params["args"]["bootstrapScript"], json!(cwd.join("boot.sh").to_string_lossy()));
    assert_eq!(params["args"]["persistent"], json!(true));
    assert_eq!(params["args"]["size"], json!("medium"));
    assert_eq!(params["args"]["bootstrap"], json!("lane"));
}

/// `cmux cloud apply-machine-config --machine-config FILE` names a file of the
/// caller's working directory too.
#[test]
fn machine_config_is_made_absolute() {
    let (_, params) = call(
        run_action(
            "cloud apply-machine-config",
            &args(&["--target", "machine:vm-1", "--machine-config", ".cmux/machine.toml"]),
            ActionName::Cli,
        )
        .unwrap(),
    );
    let cwd = std::env::current_dir().unwrap();
    assert_eq!(
        params["args"]["machineConfig"],
        json!(cwd.join(".cmux/machine.toml").to_string_lossy())
    );
}

#[test]
fn non_app_scopes_are_left_to_the_resource_grammar() {
    assert_eq!(parse(&args(&["workspace", "list"])).unwrap(), None);
    assert_eq!(parse(&args(&[])).unwrap(), None);
}

#[test]
fn focus_asks_the_app_to_move_the_view() {
    let (_, params) = call(
        parse(&args(&["tab", "move-to-new-workspace", "--target", "tab_1", "--focus"]))
            .unwrap()
            .unwrap_or_else(|| {
                run_action(
                    "tab move-to-new-workspace",
                    &args(&["--target", "tab_1", "--focus"]),
                    ActionName::Cli,
                )
                .unwrap()
            }),
    );
    assert_eq!(params["focus"], true);
    assert_eq!(params["origin"], "script");
    assert!(params.get("args").is_none());
}

#[test]
fn action_flags_name_camel_case_arguments_and_bare_flags_are_true() {
    let (_, params) = call(parse(&args(&["app", "quit", "--keep-sessions"])).unwrap().unwrap());
    assert_eq!(params["action"], "app quit");
    assert_eq!(params["args"], json!({ "keepSessions": true }));
    assert!(parse(&args(&["action", "run", "quit", "--target"])).is_err());
    // A flag the action does not take is refused, never sent (cmux-power-mode FEEDBACK.md 2).
    assert!(parse(&args(&["app", "quit", "--browser-profile", "work"])).is_err());
}

#[test]
fn app_settings_forwards_section_and_setting_arguments() {
    let (method, params) = call(
        parse(&args(&[
            "app",
            "settings",
            "--section",
            "accounts",
            "--setting",
            "accounts.provider",
        ]))
        .unwrap()
        .unwrap(),
    );
    assert_eq!(method, "action.run");
    assert_eq!(params["action"], "app settings");
    assert_eq!(params["cli"], true);
    assert_eq!(params["args"], json!({ "section": "accounts", "setting": "accounts.provider" }));
}

#[test]
fn unknown_words_run_the_action_with_that_cli_name() {
    let (method, params) = call(parse(&args(&["app", "new-window"])).unwrap().unwrap());
    assert_eq!(method, "action.run");
    assert_eq!(
        params,
        json!({ "action": "app new-window", "cli": true, "wait": true, "origin": "script" })
    );
}

/// `cmux app remote-views` reads the app's release remote view state, all tabs
/// or one; it is a read, never an `action.run`, and takes no other word.
#[test]
fn remote_views_reads_the_release_remote_view_state() {
    let (method, params) = call(parse(&args(&["app", "remote-views"])).unwrap().unwrap());
    assert_eq!(method, "remote_view.state");
    assert_eq!(params, json!({}));
    let (method, params) =
        call(parse(&args(&["app", "remote-views", "--tab", "tab_1"])).unwrap().unwrap());
    assert_eq!(method, REMOTE_VIEWS_METHOD);
    assert_eq!(params, json!({ "tab": "tab_1" }));
    assert!(parse(&args(&["app", "remote-views", "connect"])).is_err());
    assert!(parse(&args(&["app", "remote-views", "--mode", "control"])).is_err());
}

/// `cmux app mac-screens` reads the app's release Mac Screen state, all tabs or
/// one; it is a read, never an `action.run`, and takes no other word.
#[test]
fn mac_screens_reads_the_release_mac_screen_state() {
    let (method, params) = call(parse(&args(&["app", "mac-screens"])).unwrap().unwrap());
    assert_eq!(method, "mac_screen.state");
    assert_eq!(params, json!({}));
    let (method, params) =
        call(parse(&args(&["app", "mac-screens", "--tab", "tab_1"])).unwrap().unwrap());
    assert_eq!(method, MAC_SCREENS_METHOD);
    assert_eq!(params, json!({ "tab": "tab_1" }));
    assert!(parse(&args(&["app", "mac-screens", "connect"])).is_err());
    assert!(parse(&args(&["app", "mac-screens", "--input", "x"])).is_err());
}

/// `cmux app clicks` reads the app's release click trace, all of it or the
/// newest `--limit`; it takes no other word and no zero or negative limit.
#[test]
fn clicks_reads_the_release_click_trace() {
    let (method, params) = call(parse(&args(&["app", "clicks"])).unwrap().unwrap());
    assert_eq!(method, "input.clicks");
    assert_eq!(params, json!({}));
    let (method, params) =
        call(parse(&args(&["app", "clicks", "--limit", "20"])).unwrap().unwrap());
    assert_eq!(method, CLICKS_METHOD);
    assert_eq!(params, json!({ "limit": 20 }));
    assert!(parse(&args(&["app", "clicks", "clear"])).is_err());
    assert!(parse(&args(&["app", "clicks", "--limit", "0"])).is_err());
    assert!(parse(&args(&["app", "clicks", "--limit", "x"])).is_err());
}

/// `cmux app machines` and `cmux app join-line` call the app's every-build
/// `machine.list` and `device.join_line`, never `app call` (debug builds only)
/// and never an `action.run`.
#[test]
fn machines_and_join_line_call_the_every_build_methods() {
    let (method, params) = call(parse(&args(&["app", "machines"])).unwrap().unwrap());
    assert_eq!(method, MACHINES_METHOD);
    assert_eq!(params, json!({}));
    let (_, params) = call(parse(&args(&["app", "machines", "--no-refresh"])).unwrap().unwrap());
    assert_eq!(params, json!({ "refresh": false }));
    let (method, params) = call(parse(&args(&["app", "join-line"])).unwrap().unwrap());
    assert_eq!(method, JOIN_LINE_METHOD);
    assert_eq!(params, json!({}));
    let (_, params) = call(
        parse(&args(&["app", "join-line", "--mint", "--name", "e2e-runner", "--no-open"]))
            .unwrap()
            .unwrap(),
    );
    assert_eq!(params, json!({ "mint": true, "name": "e2e-runner", "open": false }));
    assert!(parse(&args(&["app", "machines", "list"])).is_err());
    assert!(parse(&args(&["app", "join-line", "--token", "x"])).is_err());
}

#[test]
fn action_describe_accepts_an_unquoted_cli_name() {
    let (_, params) =
        call(parse(&args(&["action", "describe", "cloud", "exec"])).unwrap().unwrap());
    assert_eq!(params["action"], "cloud exec");
}

#[test]
fn cloud_is_an_app_scope() {
    assert!(APP_SCOPES.contains(&"cloud"));
}

/// `cmux home invite-to-team --email …` (and its alias `cmux team invite`) runs
/// the app's `home.inviteToTeam`, whose dialog waits for the person's Send, so
/// the CLI (and `cmux mcp`) wait as long as the app's person deadline.
#[test]
fn invite_to_team_runs_the_home_action_and_waits_for_the_person() {
    for words in [
        &["home", "invite-to-team", "--email", "leo@cmux.com"][..],
        &["team", "invite", "--email", "leo@cmux.com"][..],
    ] {
        let sent = match parse(&args(words)) {
            Ok(Some(AppCommand::Call { method, params, timeout, .. })) => {
                Some((method, params, timeout))
            }
            _ => None,
        };
        assert!(sent.is_some(), "{words:?}: expected one action.run call");
        if let Some((method, params, timeout)) = sent {
            assert_eq!(timeout, Some(PERSON_RUN_TIMEOUT), "{words:?}");
            assert_eq!(method, "action.run");
            assert_eq!(params["action"], "home invite-to-team", "{words:?}");
            assert_eq!(params["args"], json!({ "email": "leo@cmux.com" }), "{words:?}");
        }
    }
    assert_eq!(waiting_run_timeout("home.inviteToTeam"), PERSON_RUN_TIMEOUT);
}

/// Every action the app's catalog marks `waitsForPerson` gets the person deadline here too: the
/// CLI must not give up before the app does. Read from the catalog's dump, which the app's and
/// cmux-action-catalog's tests both check against the catalog the app reads.
#[test]
fn every_app_action_that_waits_for_a_person_gets_the_person_timeout() {
    let dump =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../plans/cmux-next/action-catalog.json");
    let Ok(text) = std::fs::read_to_string(&dump) else { return };
    let catalog: Value = serde_json::from_str(&text).expect("the catalog dump is JSON");
    let mut checked = 0;
    for action in catalog["actions"].as_array().into_iter().flatten() {
        if action["waitsForPerson"] != Value::Bool(true) {
            continue;
        }
        for key in ["id", "cliName"] {
            if let Some(name) = action[key].as_str() {
                assert_eq!(
                    waiting_run_timeout(name),
                    PERSON_RUN_TIMEOUT,
                    "{name} waits for a person in the app"
                );
                checked += 1;
            }
        }
    }
    assert!(checked > 0, "no waitsForPerson action found in {}", dump.display());
}

/// `cmux share chat` (and its MCP tool, `agent.share`) waits for the owner's answer in the app
/// when an agent or script asks (#30263), so the CLI waits as long as the app's person deadline:
/// a late Make Link still reaches the caller instead of a link nobody receives.
///
/// `share` is not an app scope ([`parse`] answers None for it): the CLI reaches the action through
/// `run_app_action_fallback` in `cli/app_commands.rs`, which leaves `share chat` to the generic path (only
/// `share revoke|kick` are rewritten, `share_cli::action`) and runs [`run_action`] with the words
/// before the first flag as the CLI name. This test takes that same path.
#[test]
fn share_chat_waits_for_the_owners_answer() {
    let words = args(&["share", "chat", "--surface", "1"]);
    assert!(matches!(parse(&words), Ok(None)), "share is not an app scope");
    assert_eq!(super::super::share_cli::action(&words), None, "share chat goes on as typed");
    let sent = match run_action("share chat", &words[2..], ActionName::Cli) {
        Ok(AppCommand::Call { method, params, timeout, .. }) => Some((method, params, timeout)),
        _ => None,
    };
    assert!(sent.is_some(), "expected one action.run call");
    if let Some((method, params, timeout)) = sent {
        assert_eq!(method, "action.run");
        assert_eq!(params["action"], "share chat");
        assert_eq!(params["args"], json!({ "surface": "1" }), "{params}");
        assert_eq!(timeout, Some(PERSON_RUN_TIMEOUT));
    }
    assert_eq!(waiting_run_timeout("share chat"), PERSON_RUN_TIMEOUT);
    assert_eq!(waiting_run_timeout("agent.share"), PERSON_RUN_TIMEOUT);
    assert_eq!(waiting_run_timeout("share list"), WAITING_RUN_TIMEOUT);
}

/// A bare `cmux team invite` (nothing after the verb) still runs Invite to Team, with no arguments.
#[test]
fn a_bare_team_invite_runs_the_home_action_with_no_arguments() {
    let (method, params) = call(parse(&args(&["team", "invite"])).unwrap().unwrap());
    assert_eq!(method, "action.run");
    assert_eq!(params["action"], "home invite-to-team");
    assert!(params.get("args").is_none_or(|a| a == &json!({})), "{params}");
}

#[test]
fn action_runs_wait_by_default_and_no_wait_opts_out() {
    let (_, params) = call(parse(&args(&["action", "run", "window.new"])).unwrap().unwrap());
    assert_eq!(params, json!({ "action": "window.new", "wait": true, "origin": "script" }));
    let command = parse(&args(&["action", "run", "window.new", "--no-wait"])).unwrap().unwrap();
    let AppCommand::Call { timeout, .. } = &command else { panic!("expected a call") };
    assert_eq!(*timeout, Some(READ_TIMEOUT));
    assert_eq!(
        call(command).1,
        json!({ "action": "window.new", "wait": false, "origin": "script" })
    );
}

#[test]
fn busy_is_retried_only_when_the_app_says_nothing_ran() {
    let not_run = json!({ "code": "busy", "data": { "state": "not_run" } });
    assert!(retry_before_running(&not_run));
    assert!(retry_before_running(&json!({ "code": "busy", "data": { "not_run": true } })));
    assert!(!retry_before_running(&json!({ "code": "busy", "data": { "state": "in_progress" } })));
    assert!(!retry_before_running(&json!({ "code": "busy" })));
    // #32724: a timeout before the work started, and a read barrier on a reconnecting daemon
    // (`state: not_run`), are asked again too; one that may have started is not, and neither is
    // an `unavailable` the app decided (`refusal_tests.rs`).
    assert!(retry_before_running(&json!({ "code": "timeout", "data": { "state": "not_run" } })));
    assert!(retry_before_running(
        &json!({ "code": "unavailable", "data": { "not_run": true, "state": "not_run" } })
    ));
    assert!(!retry_before_running(&json!({ "code": "unavailable", "data": { "not_run": true } })));
    assert!(!retry_before_running(
        &json!({ "code": "timeout", "data": { "state": "in_progress" } })
    ));
    assert!(!retry_before_running(&json!({ "code": "not_found", "data": { "not_run": true } })));
    assert_eq!(busy_retry_delay(&not_run), BUSY_RETRY_DELAY);
    let later = json!({ "code": "busy", "data": { "state": "not_run", "retry_after_ms": 60_000 } });
    assert_eq!(busy_retry_delay(&later), MAX_BUSY_RETRY_DELAY);
}

/// A fake app control socket that answers each request line with the
/// next canned response and records what it received, per connection.
fn fake_app(responses: Vec<Value>) -> (PathBuf, std::thread::JoinHandle<Vec<Vec<Value>>>) {
    fake_app_after(Duration::ZERO, responses)
}

/// `fake_app` that waits `delay` before each answer (a person at a sheet).
fn fake_app_after(
    delay: Duration,
    responses: Vec<Value>,
) -> (PathBuf, std::thread::JoinHandle<Vec<Vec<Value>>>) {
    use std::os::unix::net::UnixListener;
    // The shared helper keeps the socket path under sun_path whatever
    // $TMPDIR is; the guard moves into the server thread.
    let dir = cmux_unix_socket::short_test_dir("cmux-app");
    let socket = dir.path().join("app.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    listener.set_nonblocking(false).unwrap();
    let handle = std::thread::spawn(move || {
        let mut connections = Vec::new();
        let mut responses = responses.into_iter();
        // One connection is expected; a second one would show up here.
        let (stream, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let mut writer = stream;
        let mut received = Vec::new();
        let mut line = String::new();
        while reader.read_line(&mut line).unwrap() > 0 {
            received.push(serde_json::from_str::<Value>(&line).unwrap());
            line.clear();
            let Some(response) = responses.next() else { break };
            std::thread::sleep(delay);
            writeln!(writer, "{response}").unwrap();
        }
        connections.push(received);
        listener.set_nonblocking(true).unwrap();
        if let Ok((stream, _)) = listener.accept() {
            let mut extra = String::new();
            let _ = BufReader::new(stream).read_line(&mut extra);
            connections.push(vec![json!(extra)]);
        }
        drop(dir);
        connections
    });
    (socket, handle)
}

#[test]
fn an_app_socket_of_another_user_is_refused_before_a_request_is_written() {
    let (socket, app) = fake_app(vec![]);
    let own = cmux_tui_core::platform::effective_uid();
    let other = if own == u32::MAX { own - 1 } else { own + 1 };
    let result = connect_for_uid(&socket, other);
    let kind = result.as_ref().err().map(std::io::Error::kind);
    drop(result);

    assert_eq!(kind, Some(std::io::ErrorKind::PermissionDenied));
    assert!(app.join().unwrap()[0].is_empty(), "the client wrote before checking the peer uid");
}

fn global_for(socket: &Path) -> GlobalArgs {
    GlobalArgs {
        app_socket: Some(socket.to_path_buf()),
        output: OutputMode::Quiet,
        ..GlobalArgs::default()
    }
}

#[test]
fn unknown_cli_name_is_one_action_run_and_not_found_means_not_an_action() {
    let not_found =
        json!({ "id": 1, "ok": false, "error": { "code": "not_found", "message": "x" } });
    let (socket, app) = fake_app(vec![not_found]);
    let ran = run_cli_action(&global_for(&socket), "workspace frobnicate", &args(&["--x", "1"]));
    assert_eq!(ran, None);
    let connections = app.join().unwrap();
    assert_eq!(connections.len(), 1, "opened more than one connection: {connections:?}");
    let [request] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(request["method"], "action.run");
    assert_eq!(request["params"]["action"], "workspace frobnicate");
    assert_eq!(request["params"]["cli"], true);
    assert_eq!(request["params"]["wait"], true);
    assert!(request["params"]["idempotency_key"].as_str().is_some_and(|key| !key.is_empty()));
}

#[test]
fn a_busy_run_that_never_started_is_resent_with_the_same_key() {
    let busy = json!({ "id": 1, "ok": false, "error": { "code": "busy", "data": { "state": "not_run", "retry_after_ms": 1 } } });
    let ran = json!({ "id": 1, "ok": true, "result": { "ran": true } });
    let (socket, app) = fake_app(vec![busy, ran]);
    let mut global = global_for(&socket);
    global.idempotency_key = Some("mutation-retry-1".into());
    let command = parse(&args(&["action", "run", "window.new"])).unwrap().unwrap();
    assert_eq!(run(&global, command), 0);
    let connections = app.join().unwrap();
    assert_eq!(connections.len(), 1);
    let keys: Vec<_> =
        connections[0].iter().map(|request| request["params"]["idempotency_key"].clone()).collect();
    assert_eq!(keys, vec![json!("mutation-retry-1"), json!("mutation-retry-1")]);
}

#[test]
fn a_run_that_may_have_started_is_not_retried() {
    let timeout = json!({ "id": 1, "ok": false, "error": { "code": "timeout", "message": "slow", "data": { "state": "in_progress" } } });
    let (socket, app) = fake_app(vec![timeout]);
    let command = parse(&args(&["action", "run", "window.new"])).unwrap().unwrap();
    assert_eq!(run(&global_for(&socket), command), 1);
    let connections = app.join().unwrap();
    assert_eq!(connections[0].len(), 1);
}

#[test]
fn action_run_maps_flags_to_target_and_arguments() {
    let (_, params) = call(
        parse(&args(&[
            "action",
            "run",
            "tab.rename",
            "--target",
            "tab_0123",
            "--title",
            "Build",
            "--arg",
            "keep_case=true",
            "--wait",
        ]))
        .unwrap()
        .unwrap(),
    );
    assert_eq!(
        params,
        json!({
            "action": "tab.rename",
            "target": "tab_0123",
            "wait": true,
            "origin": "script",
            "args": { "title": "Build", "keep_case": "true" },
        })
    );
}

#[test]
fn both_agent_tab_command_forms_forward_the_peer_host() {
    for words in [
        vec!["agent", "open-tab", "session-id", "--target", "pane_0123", "--host", "cmux16"],
        vec![
            "action",
            "run",
            "agent.openSessionTab",
            "--target",
            "pane_0123",
            "--session",
            "session-id",
            "--host",
            "cmux16",
        ],
    ] {
        let (_, params) = call(parse(&args(&words)).unwrap().unwrap());
        assert_eq!(params["target"], "pane_0123");
        assert_eq!(params["args"], json!({"session": "session-id", "host": "cmux16"}));
    }
}

#[test]
fn app_requests_wait_for_the_app_to_catch_up_with_the_daemon() {
    assert_eq!(
        with_read_barrier("action.run", json!({ "action": "x" })),
        json!({ "action": "x", "after": "sync" })
    );
    assert_eq!(with_read_barrier("snapshot.get", json!({ "after": 12 })), json!({ "after": 12 }));
}

#[test]
fn liveness_probes_do_not_wait_for_the_daemon() {
    assert_eq!(with_read_barrier("system.ping", json!({})), json!({}));
    assert_eq!(with_read_barrier("system.capabilities", json!({})), json!({}));
}

/// `system.identify` reads the daemon's state only for a caller (`caller`, `beside`): one with
/// no caller answers from the app alone, so a daemon still starting cannot hold it. The signed
/// canary's `app identify` (no caller) sat 20 s on the barrier while the app's daemon came up
/// (nightly-next-canary, 2026-12-10: 13 of 21 runs).
#[test]
fn identify_waits_for_the_daemon_only_for_a_caller() {
    assert_eq!(with_read_barrier("system.identify", json!({})), json!({}));
    let caller = json!({ "caller": { "terminal_id": "term_1" } });
    assert_eq!(
        with_read_barrier("system.identify", caller),
        json!({ "caller": { "terminal_id": "term_1" }, "after": "sync" })
    );
}

/// The action catalog and the agent dialogs read nothing a `cmux` call writes
/// to the daemon: a busy daemon round trip timed them out on a loaded app.
#[test]
fn catalog_and_dialog_reads_do_not_wait_for_the_daemon() {
    assert_eq!(with_read_barrier("action.list", json!({})), json!({}));
    let describe = json!({ "action": "cloud start-session" });
    assert_eq!(with_read_barrier("action.describe", describe.clone()), describe);
    let dialogs = json!({ "pending_only": false });
    assert_eq!(with_read_barrier("feed.list", dialogs.clone()), dialogs);
    // `cmux agents chat new` asks where the app's acpmux listens before every start (cmux#59876).
    assert_eq!(with_read_barrier("agent.acpmux", json!({})), json!({}));
    // A dialog answer changes the app: it keeps the barrier.
    assert_eq!(with_read_barrier("feed.permission.reply", json!({})), json!({ "after": "sync" }));
}

#[test]
fn only_reads_are_asked_again_after_a_timeout() {
    for read in ["system.ping", "snapshot.get", "workspace.list", "action.describe"] {
        assert!(is_retryable_read(read), "{read}");
    }
    for write in ["action.run", "workspace.create", "browser.open_split", "settings.set"] {
        assert!(!is_retryable_read(write), "{write}");
    }
    assert!(timed_out(&Err(json!({ "code": "timeout", "message": "x" }))));
    assert!(!timed_out(&Err(json!({ "code": "busy", "message": "x" }))));
    assert!(!timed_out(&Ok(json!({}))));
}

#[test]
fn app_browser_tabs_take_page_commands_and_daemon_browsers_stay_with_the_mux() {
    let (method, params) = call(
        parse(&args(&["browser", "tab_01ab", "navigate", "https://cmux.com"])).unwrap().unwrap(),
    );
    assert_eq!(method, "browser.page.navigate");
    assert_eq!(params, json!({ "tab": "tab_01ab", "url": "https://cmux.com" }));
    let (method, params) =
        call(parse(&args(&["browser", "page", "fill", "#q", "hello"])).unwrap().unwrap());
    assert_eq!(method, "browser.page.fill");
    assert_eq!(params, json!({ "selector": "#q", "text": "hello" }));
    let (method, params) = call(
        parse(&args(&["browser", "page", "snapshot", "--interactive", "--max-depth", "4"]))
            .unwrap()
            .unwrap(),
    );
    assert_eq!(method, "browser.page.snapshot");
    assert_eq!(params, json!({ "interactive": true, "max_depth": 4 }));
    assert_eq!(parse(&args(&["browser", "browser_01ab", "navigate", "--url", "x"])).unwrap(), None);
    assert!(parse(&args(&["browser", "page", "fill", "#q"])).is_err());
}

// `cmux browser <tab|page> press|hover|check|uncheck|select|scroll|
// scroll-into-view` reach the app as the browser.page input methods, in the
// old CLI's positional and flag forms; `select` with words is the input verb,
// not the tab verb.
#[test]
fn browser_input_verbs_reach_the_app_in_the_old_cli_forms() {
    let done = json!({ "id": 1, "ok": true, "result": { "tab": "tab_01ab" } });
    for (words, method, params) in [
        (&["press", "Enter"][..], "browser.page.press", json!({ "key": "Enter" })),
        (
            &["press", "--selector", "#q", "--key", "Enter"],
            "browser.page.press",
            json!({ "key": "Enter", "selector": "#q" }),
        ),
        (&["key", "Tab"], "browser.page.press", json!({ "key": "Tab" })),
        (&["hover", "#menu"], "browser.page.hover", json!({ "selector": "#menu" })),
        (&["check", "#a"], "browser.page.check", json!({ "selector": "#a" })),
        (&["uncheck", "#a"], "browser.page.uncheck", json!({ "selector": "#a" })),
        (
            &["select", "#size", "m"],
            "browser.page.select",
            json!({ "selector": "#size", "value": "m" }),
        ),
        (
            &["select", "--selector", "#size", "--value", "m"],
            "browser.page.select",
            json!({ "selector": "#size", "value": "m" }),
        ),
        (&["scroll", "400"], "browser.page.scroll", json!({ "dy": 400.0 })),
        (
            &["scroll", "#list", "--dx=-50"],
            "browser.page.scroll",
            json!({ "selector": "#list", "dx": -50.0 }),
        ),
        (
            &["scrollintoview", "--selector", "#f"],
            "browser.page.scroll_into_view",
            json!({ "selector": "#f" }),
        ),
    ] {
        let (socket, app) = fake_app(vec![done.clone()]);
        let mut all = vec!["browser", "tab_01ab"];
        all.extend_from_slice(words);
        let command = parse(&args(&all)).unwrap().unwrap();
        assert_eq!(run(&global_for(&socket), command), 0, "{words:?}");
        let connections = app.join().unwrap();
        let [request] = connections[0].as_slice() else { panic!("{connections:?}") };
        assert_eq!(request["method"], method, "{words:?}");
        let mut sent = request["params"].clone();
        sent.as_object_mut().unwrap().remove("after");
        let mut expected = params;
        expected["tab"] = json!("tab_01ab");
        assert_eq!(sent, expected, "{words:?}");
    }
    for bad in [
        &["press"][..],
        &["press", "a", "b"],
        &["press", "a", "--dy", "1"],
        &["scroll"],
        &["scroll", "--dy", "inf"],
        &["scroll", "--dy", "far"],
        &["scroll", "#a", "--selector", "#b", "--dy", "1"],
        &["select", "#size"],
        &["check"],
        &["hover", "#a", "--force"],
    ] {
        let mut all = vec!["browser", "tab_01ab"];
        all.extend_from_slice(bad);
        assert!(parse(&args(&all)).is_err(), "{bad:?}");
    }
}

// `cmux browser <tab|page> wait` sends one condition with its timeout, and
// the CLI outwaits the app's own deadline; a second positional is refused.
#[test]
fn page_waits_reach_the_app_with_one_condition_and_the_cli_outwaits_them() {
    let met = json!({ "id": 1, "ok": true, "result": { "tab": "tab_01ab", "met": true } });
    let (socket, app) = fake_app(vec![met]);
    let command = parse(&args(&["browser", "tab_01ab", "wait", "#done", "--timeout-ms", "20000"]))
        .unwrap()
        .unwrap();
    let AppCommand::Call { timeout, .. } = &command else { panic!("expected a call") };
    assert_eq!(*timeout, Some(Duration::from_millis(20_000) + WAIT_MARGIN));
    assert_eq!(run(&global_for(&socket), command), 0);
    let connections = app.join().unwrap();
    let [request] = connections[0].as_slice() else { panic!("{connections:?}") };
    assert_eq!(request["method"], "browser.page.wait");
    let mut sent = request["params"].clone();
    sent.as_object_mut().unwrap().remove("after");
    assert_eq!(sent, json!({ "tab": "tab_01ab", "selector": "#done", "timeout_ms": 20000 }));
    let (_, params) = call(
        parse(&args(&[
            "browser",
            "page",
            "wait",
            "--url-contains",
            "/done",
            "--load-state",
            "complete",
            "--timeout",
            "1.5",
        ]))
        .unwrap()
        .unwrap(),
    );
    assert_eq!(
        params,
        json!({ "url_contains": "/done", "load_state": "complete", "timeout_ms": 1500 })
    );
    assert!(parse(&args(&["browser", "page", "wait", "#a", "#b"])).is_err());
    assert!(parse(&args(&["browser", "page", "wait", "--timeout-ms", "soon"])).is_err());
}

// `cmux browser … screenshot`: the PNG lands at --out whether the app sends it
// inline or only as its own file, --out naming that file leaves it whole, and
// bad image data fails.
#[test]
fn a_screenshot_is_written_to_out_and_bad_image_data_fails() {
    let png = [0x89, b'P', b'N', b'G', 0, 1];
    let response = json!({ "id": 1, "ok": true, "result": {
        "tab": "tab_01ab", "png_base64": BASE64.encode(png), "width": 1, "height": 1 } });
    let (socket, app) = fake_app(vec![response]);
    let dir = std::env::temp_dir()
        .join(format!("cmux-shot-{}", super::super::command::random_prefixed("t").unwrap()));
    let out = dir.join("nested").join("shot.png");
    let command = parse(&args(&[
        "browser",
        "page",
        "screenshot",
        "--selector",
        "#hero",
        "--out",
        out.to_str().unwrap(),
    ]))
    .unwrap()
    .unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    assert_eq!(std::fs::read(&out).unwrap(), png);
    let connections = app.join().unwrap();
    assert_eq!(connections[0][0]["method"], "browser.page.screenshot");
    assert_eq!(connections[0][0]["params"]["selector"], "#hero");

    // A large PNG comes only as the app's file, which --out copies.
    let saved = dir.join("app.png");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(&saved, png).unwrap();
    let response = json!({ "id": 1, "ok": true, "result": {
        "tab": "tab_01ab", "path": saved.to_str().unwrap(), "width": 1, "height": 1 } });
    let (socket, app) = fake_app(vec![response.clone()]);
    let copy = dir.join("copy.png");
    let command =
        AppCommand::Screenshot { params: json!({}), out: Some(copy.to_str().unwrap().to_owned()) };
    assert_eq!(run(&global_for(&socket), command), 0);
    assert_eq!(std::fs::read(&copy).unwrap(), png);
    app.join().unwrap();

    // --out naming the app's own file leaves it whole.
    let (socket, app) = fake_app(vec![response]);
    let command =
        AppCommand::Screenshot { params: json!({}), out: Some(saved.to_str().unwrap().to_owned()) };
    assert_eq!(run(&global_for(&socket), command), 0);
    assert_eq!(std::fs::read(&saved).unwrap(), png);
    app.join().unwrap();
    let _ = std::fs::remove_dir_all(&dir);

    let broken = json!({ "id": 1, "ok": true, "result": { "png_base64": "not base64!" } });
    let (socket, app) = fake_app(vec![broken]);
    let command = AppCommand::Screenshot { params: json!({}), out: Some("-".into()) };
    assert_eq!(run(&global_for(&socket), command), 3);
    app.join().unwrap();
    assert!(
        parse(&args(&["browser", "page", "screenshot", "--selector", "#a", "--full-page"]))
            .is_err()
    );
}

/// `cmux helper shot`: the PNG the app sends lands where `--out` says, byte for byte; an app
/// error (a caller outside cmux, a helper that sent no picture) fails the command with its code
/// and writes nothing.
#[test]
fn a_helper_shot_is_written_to_out_and_a_refusal_writes_nothing() {
    let png = [0x89, b'P', b'N', b'G', 0, 2];
    let response = json!({ "id": 1, "ok": true, "result": {
        "tab": "rl_1", "png_base64": BASE64.encode(png), "width": 2, "height": 1, "size": [1, 0.5] } });
    let (socket, app) = fake_app(vec![response]);
    let dir = std::env::temp_dir()
        .join(format!("cmux-helper-shot-{}", super::super::command::random_prefixed("t").unwrap()));
    let out = dir.join("pane.png");
    let command =
        parse(&args(&["helper", "shot", "rl_1", "--out", out.to_str().unwrap()])).unwrap().unwrap();
    assert_eq!(run(&global_for(&socket), command), 0);
    assert_eq!(std::fs::read(&out).unwrap(), png);
    let connections = app.join().unwrap();
    assert_eq!(connections[0][0]["method"], "remoteLayer.shot");
    assert_eq!(connections[0][0]["params"], json!({ "tab": "rl_1" }));

    let refused = json!({ "id": 1, "ok": false, "error": { "code": "outside_cmux",
        "message": "cmux shows a pane's picture only to programs started inside cmux: run `cmux helper shot` from a cmux terminal" } });
    let (socket, app) = fake_app(vec![refused]);
    let other = dir.join("other.png");
    let command = parse(&args(&["helper", "shot", "rl_1", "--out", other.to_str().unwrap()]))
        .unwrap()
        .unwrap();
    assert_ne!(run(&global_for(&socket), command), 0);
    assert!(!other.exists(), "a refusal writes no file");
    app.join().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}

// `cmux browser <tab|page> cookies|storage` reach the app as the
// browser.page cookie and storage methods, in the old CLI's forms.
#[test]
fn browser_cookies_and_storage_reach_the_app_in_the_old_cli_forms() {
    let done = json!({ "id": 1, "ok": true, "result": { "tab": "tab_01ab" } });
    for (words, method, params) in [
        (&["cookies"][..], "browser.page.cookies.get", json!({})),
        (
            &["cookies", "get", "--name", "sid", "--domain=example"],
            "browser.page.cookies.get",
            json!({ "name": "sid", "domain": "example" }),
        ),
        (
            &[
                "cookies",
                "set",
                "sid",
                "1",
                "--url",
                "https://cmux.com/",
                "--expires",
                "1900000000",
                "--secure",
                "--http-only",
            ],
            "browser.page.cookies.set",
            json!({ "name": "sid", "value": "1", "url": "https://cmux.com/",
                    "expires": 1_900_000_000, "secure": true, "http_only": true }),
        ),
        (
            &["cookies", "set", "--name", "a", "--value", "b"],
            "browser.page.cookies.set",
            json!({ "name": "a", "value": "b" }),
        ),
        (
            &["cookies", "get", "--url", "https://cmux.com/", "--http-only"],
            "browser.page.cookies.get",
            json!({ "url": "https://cmux.com/", "http_only": true }),
        ),
        (
            &[
                "cookies",
                "clear",
                "--name",
                "sid",
                "--value=1",
                "--expires",
                "1900000000",
                "--secure",
            ],
            "browser.page.cookies.clear",
            json!({ "name": "sid", "value": "1", "expires": 1_900_000_000, "secure": true }),
        ),
        (&["cookies", "clear", "--all"], "browser.page.cookies.clear", json!({ "all": true })),
        (&["storage"], "browser.page.storage.get", json!({})),
        (
            &["storage", "session", "get", "theme"],
            "browser.page.storage.get",
            json!({ "type": "session", "key": "theme" }),
        ),
        (
            &["storage", "set", "theme", "dark"],
            "browser.page.storage.set",
            json!({ "key": "theme", "value": "dark" }),
        ),
        (&["storage", "local", "clear"], "browser.page.storage.clear", json!({ "type": "local" })),
    ] {
        let (socket, app) = fake_app(vec![done.clone()]);
        let mut all = vec!["browser", "tab_01ab"];
        all.extend_from_slice(words);
        let command = parse(&args(&all)).unwrap().unwrap();
        assert_eq!(run(&global_for(&socket), command), 0, "{words:?}");
        let connections = app.join().unwrap();
        let [request] = connections[0].as_slice() else { panic!("{connections:?}") };
        assert_eq!(request["method"], method, "{words:?}");
        let mut sent = request["params"].clone();
        sent.as_object_mut().unwrap().remove("after");
        let mut expected = params;
        expected["tab"] = json!("tab_01ab");
        assert_eq!(sent, expected, "{words:?}");
    }
    for bad in [
        &["cookies", "set", "sid"][..],
        &["cookies", "set", "a", "b", "--expires", "soon"],
        &["cookies", "get", "--all"],
        &["cookies", "get", "extra"],
        &["cookies", "eat"],
        &["storage", "local", "set", "k"],
        &["storage", "cookies"],
    ] {
        let mut all = vec!["browser", "tab_01ab"];
        all.extend_from_slice(bad);
        assert!(parse(&args(&all)).is_err(), "{bad:?}");
    }
}

// `cmux browser <tab|page> tabs|new-tab|select|close` reach the app as the
// browser.page tab methods; runs that open, select or close carry an
// idempotency key, so a busy retry is one run, and `--no-wait` asks the app
// not to wait.
#[test]
fn browser_tab_verbs_reach_the_app_and_runs_carry_a_key() {
    let listed = json!({ "id": 1, "ok": true, "result": { "tabs": [] } });
    let opened = json!({ "id": 1, "ok": true, "result": { "ran": true, "created": ["tab_02cd"] } });
    let closed = json!({ "id": 1, "ok": true, "result": { "ran": true } });
    for (words, response, method, params) in [
        (
            vec!["browser", "page", "tabs", "--all"],
            listed,
            "browser.page.tabs",
            json!({ "all": true }),
        ),
        (
            vec!["browser", "tab_01ab", "new-tab", "https://cmux.com"],
            opened,
            "browser.page.new_tab",
            json!({ "tab": "tab_01ab", "url": "https://cmux.com" }),
        ),
        (
            vec!["browser", "tab_01ab", "switch"],
            json!({ "id": 1, "ok": true, "result": { "ran": true } }),
            "browser.page.select_tab",
            json!({ "tab": "tab_01ab" }),
        ),
        (
            vec!["browser", "tab_01ab", "close", "--no-wait"],
            closed,
            "browser.page.close",
            json!({ "tab": "tab_01ab", "wait": false }),
        ),
    ] {
        let (socket, app) = fake_app(vec![response]);
        let command = parse(&args(&words)).unwrap().unwrap();
        assert_eq!(run(&global_for(&socket), command), 0, "{words:?}");
        let connections = app.join().unwrap();
        let [request] = connections[0].as_slice() else { panic!("{connections:?}") };
        assert_eq!(request["method"], method, "{words:?}");
        let mut sent = request["params"].clone();
        let key = sent.as_object_mut().unwrap().remove("idempotency_key");
        sent.as_object_mut().unwrap().remove("after");
        assert_eq!(sent, params, "{words:?}");
        assert_eq!(key.is_some(), method != "browser.page.tabs", "{words:?}");
    }
    assert!(parse(&args(&["browser", "page", "close", "tab_02"])).is_err());
    assert!(parse(&args(&["browser", "tab_01ab", "select", "--all"])).is_err());
}

#[test]
fn settings_set_takes_json_or_a_plain_string() {
    let (_, params) =
        call(parse(&args(&["settings", "set", "layout.panePadding", "4"])).unwrap().unwrap());
    assert_eq!(params, json!({ "path": "layout.panePadding", "value": 4 }));
    let (_, params) =
        call(parse(&args(&["settings", "set", "window.titlebar", "minimal"])).unwrap().unwrap());
    assert_eq!(params, json!({ "path": "window.titlebar", "value": "minimal" }));
}

#[test]
fn responses_split_transport_from_app_errors() {
    assert_eq!(
        parse_response(r#"{"id":"1","ok":true,"result":{"pong":true}}"#),
        Ok(Ok(json!({"pong":true})))
    );
    assert_eq!(
        parse_response(r#"{"id":"1","ok":false,"error":{"code":"not_found"}}"#),
        Ok(Err(json!({"code":"not_found"})))
    );
    assert!(
        parse_response("ERROR: Access denied - only processes started inside cmux can connect")
            .is_err()
    );
    assert!(parse_response("").is_err());
}

#[test]
fn keybinding_reads_call_the_app_read_ops() {
    let (method, params) = call(
        parse(&args(&["keybinding", "list", "--query", "tab", "--source", "user"]))
            .unwrap()
            .unwrap(),
    );
    assert_eq!(method, "keybinding.list");
    assert_eq!(params, json!({ "query": "tab", "source": "user" }));
    let (method, params) = call(
        parse(&args(&["keybinding", "resolve", "ctrl+k s", "--window", "win_a"])).unwrap().unwrap(),
    );
    assert_eq!(method, "keybinding.resolve");
    assert_eq!(params, json!({ "keys": "ctrl+k s", "window": "win_a" }));
    let (method, params) = call(parse(&args(&["keybinding", "context"])).unwrap().unwrap());
    assert_eq!(method, "context.keys");
    assert_eq!(params, json!({}));
    assert!(parse(&args(&["keybinding", "resolve"])).is_err(), "resolve needs keys");
    assert!(parse(&args(&["keybinding"])).is_err());
    assert!(parse(&args(&["keybinding", "list", "--nope", "x"])).is_err());
}

/// RED: `--confirm` sends `confirm: true` on every settings write, anywhere
/// after the verb; `settings reset` is its own verb (`unset` stays).
#[test]
fn settings_writes_take_confirm_and_reset_is_a_verb() {
    let cases = [
        (
            &["settings", "set", "history.terminalCommands", "false", "--confirm"][..],
            "settings.set",
            json!({ "path": "history.terminalCommands", "value": false, "confirm": true }),
        ),
        (
            &["settings", "set", "--confirm", "window.titlebar", "minimal"][..],
            "settings.set",
            json!({ "path": "window.titlebar", "value": "minimal", "confirm": true }),
        ),
        (
            &["settings", "reset", "a.b", "--confirm"][..],
            "settings.reset",
            json!({ "path": "a.b", "confirm": true }),
        ),
        (&["settings", "reset", "a.b"][..], "settings.reset", json!({ "path": "a.b" })),
        (
            &["settings", "unset", "a.b", "--confirm"][..],
            "settings.unset",
            json!({ "path": "a.b", "confirm": true }),
        ),
        (&["settings", "unset", "a.b"][..], "settings.unset", json!({ "path": "a.b" })),
        // `--yes` is the CLI's confirm word; `--confirm` is its old spelling.
        (
            &["settings", "reset", "a.b", "--yes"][..],
            "settings.reset",
            json!({ "path": "a.b", "confirm": true }),
        ),
    ];
    for (words, method, params) in cases {
        let command = parse(&args(words)).unwrap_or_else(|error| panic!("{words:?}: {error:?}"));
        assert_eq!(call(command.unwrap()), (method, params), "{words:?}");
    }
    assert!(parse(&args(&["settings", "set", "a.b"])).is_err());
    assert!(parse(&args(&["settings", "reset"])).is_err());
    assert!(parse(&args(&["settings", "reset", "a.b", "--yeah"])).is_err());
}

/// RED: a user-only key the app refuses (`setting_user_only`) ends the
/// command with exit 1, the CLI's code for an op the app refused, and the
/// request carries no `confirm`. With `--confirm` the CLI waits for the
/// person longer than any read deadline, and a declined sheet is exit 1.
#[test]
fn a_user_only_key_is_refused_without_confirm_and_waits_for_the_person_with_it() {
    let key = "history.terminalCommands";
    let refused = json!({ "id": 1, "ok": false, "error": { "code": "setting_user_only",
        "message": "history.terminalCommands can be changed only by you",
        "data": { "key": key } } });
    let (socket, app) = fake_app(vec![refused]);
    let command = parse(&args(&["settings", "set", key, "false"])).unwrap().unwrap();
    assert_eq!(run(&global_for(&socket), command), 1);
    let connections = app.join().unwrap();
    assert!(connections[0][0]["params"].get("confirm").is_none(), "{connections:?}");

    let approved = json!({ "id": 1, "ok": true, "result": { "path": ["history", "terminalCommands"], "value": false } });
    let (socket, app) = fake_app_after(READ_TIMEOUT + Duration::from_millis(500), vec![approved]);
    let command = parse(&args(&["settings", "set", key, "false", "--confirm"])).unwrap().unwrap();
    assert_eq!(run(&global_for(&socket), command), 0, "the CLI stopped waiting for the person");
    let connections = app.join().unwrap();
    assert_eq!(connections[0][0]["params"]["confirm"], true);

    let declined = json!({ "id": 1, "ok": false, "error": { "code": "setting_user_only",
        "message": "history.terminalCommands was not changed: the confirmation was declined",
        "data": { "key": key, "declined": true } } });
    let (socket, app) = fake_app(vec![declined]);
    let command = parse(&args(&["settings", "reset", key, "--confirm"])).unwrap().unwrap();
    assert_eq!(run(&global_for(&socket), command), 1);
    assert_eq!(app.join().unwrap()[0][0]["method"], "settings.reset");
}

/// `--confirm` waits with no client deadline; plain reads and writes keep
/// the control-plane one.
#[test]
fn only_a_confirmed_settings_write_waits_without_a_deadline() {
    let timeout = |words: &[&str]| match parse(&args(words)).unwrap().unwrap() {
        AppCommand::Call { timeout, .. } => timeout,
        AppCommand::Open { .. }
        | AppCommand::Events { .. }
        | AppCommand::DebugCall { .. }
        | AppCommand::Screenshot { .. }
        | AppCommand::HelperShot { .. }
        | AppCommand::Right { .. }
        | AppCommand::PasskeyWait { .. }
        | AppCommand::Renderers { .. }
        | AppCommand::RendererProfile { .. }
        | AppCommand::ChatPerf { .. }
        | AppCommand::MacScreenReplay(_)
        | AppCommand::ChatMemory { .. }
        | AppCommand::ChatPageSource { .. }
        | AppCommand::Settings(_)
        | AppCommand::Nightly(_)
        | AppCommand::Health(_)
        | AppCommand::MachinePorts(_)
        | AppCommand::Live(_)
        | AppCommand::Inner(_)
        | AppCommand::Try(_)
        | AppCommand::Share(_)
        | AppCommand::Published(_)
        | AppCommand::LaunchTimes(_)
        | AppCommand::Record(_)
        | AppCommand::WebPieces(_)
        | AppCommand::Phone { .. }
        | AppCommand::WebCas(_)
        | AppCommand::Ui(_)
        | AppCommand::Perf(_)
        | AppCommand::Version => panic!("expected a call"),
    };
    assert_eq!(timeout(&["settings", "set", "a.b", "1", "--confirm"]), None);
    assert_eq!(timeout(&["settings", "reset", "a.b", "--confirm"]), None);
    assert_eq!(timeout(&["settings", "set", "a.b", "1"]), Some(READ_TIMEOUT));
    assert_eq!(timeout(&["settings", "get"]), Some(READ_TIMEOUT));
}

/// A refusal without --confirm keeps the app's message and adds the rerun
/// hint; a declined sheet says "declined in cmux"; neither echoes the value.
#[test]
fn a_user_only_refusal_says_what_to_do() {
    let messages = &crate::localization::catalog().app_control;
    let refusal = |declined: bool| {
        json!({ "code": "setting_user_only", "message": "k can be changed only by you",
            "data": { "key": "k", "declined": declined } })
    };
    let secret = "s3cr3t-value";
    let mut error = refusal(false);
    settings::explain_refusal("settings.set", &json!({ "path": "k", "value": secret }), &mut error);
    let text = error["message"].as_str().unwrap();
    assert!(text.starts_with("k can be changed only by you\n"), "{text}");
    assert!(text.ends_with(messages.settings_confirm_hint), "{text}");
    assert!(!text.contains(secret));
    assert_eq!(error["code"], "setting_user_only", "JSON output keeps the code");

    let mut error = refusal(true);
    let confirmed = json!({ "path": "k", "value": secret, "confirm": true });
    settings::explain_refusal("settings.reset", &confirmed, &mut error);
    assert_eq!(error["message"], messages.settings_declined);
    assert_eq!(error["data"]["declined"], true);

    let mut other = json!({ "code": "managed", "message": "managed by your organization" });
    settings::explain_refusal("settings.set", &confirmed, &mut other);
    assert_eq!(other["message"], "managed by your organization");
}

/// RED: `--` ends the options, so a value or path may start with `--`
/// (`cmux settings set <key> -- --confirm` sets the string "--confirm").
#[test]
fn a_double_dash_ends_the_settings_options() {
    let cases = [
        (
            &["settings", "set", "a.b", "--", "--confirm"][..],
            "settings.set",
            json!({ "path": "a.b", "value": "--confirm" }),
        ),
        (
            &["settings", "set", "--confirm", "a.b", "--", "--x"][..],
            "settings.set",
            json!({ "path": "a.b", "value": "--x", "confirm": true }),
        ),
        (
            &["settings", "set", "--", "a.b", "-1"][..],
            "settings.set",
            json!({ "path": "a.b", "value": -1 }),
        ),
        (&["settings", "reset", "--", "--odd"][..], "settings.reset", json!({ "path": "--odd" })),
    ];
    for (words, method, params) in cases {
        let command = parse(&args(words)).unwrap_or_else(|error| panic!("{words:?}: {error:?}"));
        assert_eq!(call(command.unwrap()), (method, params), "{words:?}");
    }
    assert!(parse(&args(&["settings", "set", "a.b", "--"])).is_err());
    assert!(parse(&args(&["settings", "set", "a.b", "--", "x", "y"])).is_err());
}

/// A `--confirm` write says first that the sheet is in the app; other
/// requests print no note.
#[test]
fn a_confirmed_write_says_where_to_answer() {
    let messages = &crate::localization::catalog().app_control;
    let confirmed = json!({ "path": "a.b", "confirm": true });
    for method in ["settings.set", "settings.reset", "settings.unset"] {
        assert_eq!(settings::waiting_note(method, &confirmed), Some(messages.settings_waiting));
    }
    assert_eq!(settings::waiting_note("settings.set", &json!({ "path": "a.b" })), None);
    assert_eq!(settings::waiting_note("action.run", &confirmed), None);
    assert!(output_shows_notes(OutputMode::Human));
    assert!(!output_shows_notes(OutputMode::Json) && !output_shows_notes(OutputMode::Quiet));
}

fn identify_answer(bundle_id: &str) -> Value {
    json!({ "id": 1, "ok": true, "result": { "app": "cmux-next", "bundle_id": bundle_id, "tag": "occl1-v1" } })
}

fn app_call(socket: &Path, words: &[&str]) -> i32 {
    let mut command_args = vec!["app", "call"];
    command_args.extend_from_slice(words);
    run(&global_for(socket), parse(&args(&command_args)).unwrap().unwrap())
}

/// RED: `app call <method> [json]` asks the app who it is, then sends the
/// method with exactly the given params plus the CLI's origin (no read
/// barrier, so `debug.hangs` keeps its own `after`).
#[test]
fn app_call_sends_the_method_to_a_debug_build() {
    let answer = json!({ "id": 1, "ok": true, "result": { "surfaces": [] } });
    let (socket, app) = fake_app(vec![identify_answer("com.cmuxterm.app.debug.occl1-v1"), answer]);
    assert_eq!(app_call(&socket, &["debug.surfaces", r#"{"window":"win_1"}"#]), 0);
    let connections = app.join().unwrap();
    let methods: Vec<_> = connections[0].iter().map(|request| request["method"].clone()).collect();
    assert_eq!(methods, vec![json!("system.identify"), json!("debug.surfaces")]);
    assert_eq!(connections[0][1]["params"], json!({ "window": "win_1", "origin": "script" }));

    let (socket, app) = fake_app(vec![
        identify_answer("com.cmuxterm.app.debug"),
        json!({ "id": 1, "ok": true, "result": {} }),
    ]);
    assert_eq!(app_call(&socket, &["debug.hangs"]), 0);
    assert_eq!(app.join().unwrap()[0][1]["params"], json!({ "origin": "script" }));
}

/// RED: a release, nightly or rc app is refused before any method is sent.
#[test]
fn app_call_refuses_an_app_that_is_not_a_debug_build() {
    for bundle in ["com.cmuxterm.app", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debugger"] {
        let (socket, app) =
            fake_app(vec![identify_answer(bundle), json!({ "id": 1, "ok": true, "result": {} })]);
        assert_eq!(app_call(&socket, &["debug.surfaces"]), 1, "{bundle}");
        let connections = app.join().unwrap();
        assert_eq!(connections[0].len(), 1, "{bundle}: sent more than identify: {connections:?}");
    }
}

/// RED: the params must be one JSON object (else a usage error, exit 2), and
/// a method is required.
#[test]
fn app_call_params_are_one_json_object() {
    for words in [
        &["app", "call"][..],
        &["app", "call", "debug.surfaces", "{nope"],
        &["app", "call", "debug.surfaces", "[1]"],
        &["app", "call", "debug.surfaces", "{}", "extra"],
    ] {
        assert!(parse(&args(words)).is_err(), "{words:?}");
    }
}

/// RED: a caller cannot claim to be the person: the CLI's origin replaces any
/// `origin` in the JSON, and a person-only answer passes through as exit 1.
#[test]
fn app_call_never_claims_the_person_and_passes_app_refusals_through() {
    let refused = json!({ "id": 1, "ok": false, "error": { "code": "setting_user_only",
        "message": "history.terminalCommands can be changed only by you",
        "data": { "key": "history.terminalCommands" } } });
    let (socket, app) = fake_app(vec![identify_answer("com.cmuxterm.app.debug.t1"), refused]);
    let params =
        r#"{"path":"history.terminalCommands","value":false,"origin":"user","confirm":false}"#;
    assert_eq!(app_call(&socket, &["settings.set", params]), 1);
    let sent = &app.join().unwrap()[0][1];
    assert_eq!(sent["method"], "settings.set");
    assert_eq!(sent["params"]["origin"], "script");
}

/// R92: `cmux ghostty diagnostics` prints the app's `ghostty.diagnostics`
/// report (the Ghostty config keys and keybind actions cmux does not
/// apply); extra words are a usage error.
#[test]
fn ghostty_diagnostics_reads_the_app_report() {
    let (method, params) = call(parse(&args(&["ghostty", "diagnostics"])).unwrap().unwrap());
    assert_eq!(method, "ghostty.diagnostics");
    assert_eq!(params, json!({}));
    assert!(parse(&args(&["ghostty", "diagnostics", "extra"])).is_err());
}

/// `cmux errors` lists the app's error journal (`errors.list`) with its
/// filters; `cmux errors clear` forgets entries (`errors.clear`).
#[test]
fn errors_lists_and_clears_the_app_journal() {
    let (method, params) = call(parse(&args(&["errors"])).unwrap().unwrap());
    assert_eq!(method, "errors.list");
    assert_eq!(params, json!({}));
    let (method, params) = call(
        parse(&args(&[
            "errors",
            "list",
            "--since",
            "2h",
            "--source",
            "acpmux",
            "--source",
            "page",
            "--level",
            "error",
            "--text",
            "hello",
            "--top",
            "--limit",
            "5",
            "--no-harvest",
        ]))
        .unwrap()
        .unwrap(),
    );
    assert_eq!(method, "errors.list");
    assert_eq!(
        params,
        json!({"since": "2h", "source": ["acpmux", "page"], "level": "error", "text": "hello",
               "order": "count", "limit": 5, "harvest": false})
    );
    let (method, params) = call(
        parse(&args(&["errors", "clear", "--fingerprint", "ab", "--fingerprint", "cd"]))
            .unwrap()
            .unwrap(),
    );
    assert_eq!(method, "errors.clear");
    assert_eq!(params, json!({"fingerprints": ["ab", "cd"]}));
    assert!(parse(&args(&["errors", "list", "--limit", "0"])).is_err());
    assert!(parse(&args(&["errors", "list", "stray"])).is_err());
}

#[test]
fn open_dash_reads_urls_from_stdin_and_passes_the_callers_terminal() {
    let environment =
        std::collections::HashMap::from([("CMUX_TUI_TERMINAL_ID".to_owned(), "term_1".to_owned())]);
    let mut stdin = "https://a.example/\n\n  \nhttp://127.0.0.1:7739/o/code\r\n".as_bytes();
    let AppCommand::Open { requests, stop_on_failure } =
        parse_open_with(&args(&["-"]), false, &environment, &mut stdin).unwrap()
    else {
        panic!("expected open command")
    };
    assert!(stop_on_failure);
    let urls: Vec<_> = requests.iter().map(|request| request.params["url"].clone()).collect();
    assert_eq!(urls, vec![json!("https://a.example/"), json!("http://127.0.0.1:7739/o/code")]);
    for request in &requests {
        assert_eq!(request.method, "browser.open_split");
        assert_eq!(request.params["terminal_id"], "term_1");
        assert_eq!(request.params["focus"], false);
        assert_eq!(request.timeout(), WAITING_RUN_TIMEOUT);
    }
}

#[test]
fn open_dash_from_a_program_in_a_terminal_is_interactive() {
    // gh's "Press Enter to open https://github.com/login/device in your browser" runs
    // BROWSER (cmux-open-url) with its own stdout, the person's terminal; the shim runs
    // `cmux --quiet open --link -` with the URL on stdin. Stdin is the URL, not the person:
    // stdout alone tells, or the tab opens in the background and Enter seems to do nothing.
    let link = args(&["--link", "--caller", "gh", "-"]);
    assert!(open_is_interactive(&link, false, true, true));
    assert!(
        !open_is_interactive(&link, false, false, false),
        "an agent's pipe stays in the background"
    );
    let mut stdin = "https://github.com/login/device\n".as_bytes();
    let environment = std::collections::HashMap::new();
    let AppCommand::Open { requests, .. } = parse_open_with(
        &link,
        open_is_interactive(&link, false, true, true),
        &environment,
        &mut stdin,
    )
    .unwrap() else {
        panic!("expected open command")
    };
    assert_eq!(requests[0].method, "browser.open_link");
    assert_eq!(requests[0].params["focus"], true);
    // A typed `cmux open URL` still needs both; `-` after `--` is a path, not stdin.
    assert!(open_is_interactive(&args(&["https://a.example/"]), true, true, true));
    assert!(!open_is_interactive(&args(&["https://a.example/"]), false, true, true));
    assert!(!open_is_interactive(&args(&["--", "-"]), false, true, true));
}

#[test]
fn open_dash_from_a_program_with_its_output_elsewhere_is_interactive() {
    // Lawrence 2026-11-12: `pscale auth login` in a cmux-next terminal printed its device URL,
    // and no page showed. pscale (Go's `exec.Command("open", url).Run()`, as pkg/browser does)
    // runs `open` with stdin and stdout on /dev/null, so the shim's `cmux open --link -` has no
    // terminal on either. The process still has the person's terminal as its controlling
    // terminal, which an agent's command (run with no terminal) does not: the page takes the focus.
    let link = args(&["--link", "--caller", "pscale", "-"]);
    assert!(open_is_interactive(&link, false, false, true), "a program in the person's terminal");
    assert!(!open_is_interactive(&link, false, false, false), "an agent's command has no terminal");
    // A typed `cmux open URL` with its output redirected stays as it was: stdin and stdout tell.
    assert!(!open_is_interactive(&args(&["https://a.example/"]), true, false, true));
}

#[test]
fn open_dash_names_the_bad_line_without_echoing_it() {
    let environment = std::collections::HashMap::new();
    let mut stdin = "https://a.example/\nexample.com/?token=SECRET\n".as_bytes();
    let error = parse_open_with(&args(&["-"]), false, &environment, &mut stdin).unwrap_err();
    let message = error.to_string();
    assert!(message.contains("line 2"), "{message}");
    assert!(!message.contains("SECRET"), "{message}");
    let mut empty = "\n \n".as_bytes();
    assert!(parse_open_with(&args(&["-"]), false, &environment, &mut empty).is_err());
    let mut unused = "https://a.example/\n".as_bytes();
    assert!(
        parse_open_with(&args(&["-", "https://b.example/"]), false, &environment, &mut unused)
            .is_err()
    );
}

#[test]
fn open_workspace_names_the_workspace_and_defaults_to_no_focus() {
    let environment = std::collections::HashMap::new();
    for given in [
        vec!["--workspace", "ws_1", "https://a.example/"],
        vec!["--workspace=ws_1", "https://a.example/"],
    ] {
        let AppCommand::Open { requests, .. } =
            parse_open_with(&args(&given), true, &environment, &mut std::io::empty()).unwrap()
        else {
            panic!("expected open command")
        };
        assert_eq!(requests[0].params["workspace_id"], "ws_1");
        assert_eq!(requests[0].params["focus"], false, "a named workspace keeps the view");
    }
    let AppCommand::Open { requests, .. } = parse_open_with(
        &args(&["--workspace", "ws_1", "--focus", "https://a.example/"]),
        false,
        &environment,
        &mut std::io::empty(),
    )
    .unwrap() else {
        panic!("expected open command")
    };
    assert_eq!(requests[0].params["focus"], true);
    assert!(
        parse_open_with(
            &args(&["--workspace", "ws_1", "/tmp"]),
            false,
            &environment,
            &mut std::io::empty()
        )
        .is_err(),
        "--workspace is for URLs"
    );
}

#[test]
fn web_urls_are_absolute_http_with_a_host() {
    for good in [
        "https://example.com",
        "http://127.0.0.1:7739/o/x",
        "HTTPS://EXAMPLE.COM/a?b#c",
        "http://[::1]:80/",
    ] {
        assert!(is_web_url(good), "{good}");
    }
    for bad in [
        "",
        "example.com",
        "https://",
        "https:///path",
        "javascript:alert(1)",
        "file:///etc",
        "mailto:a@b.c",
        "https://a b.com/",
        "https://a.com/\u{7}",
    ] {
        assert!(!is_web_url(bad), "{bad}");
    }
}

fn local(command: AppCommand) -> Result<Value, Value> {
    match command {
        AppCommand::Settings(settings::Command::Local(answer)) => answer,
        _ => panic!("expected a local answer"),
    }
}

#[test]
fn config_is_the_settings_scope() {
    assert_eq!(
        call(parse(&args(&["config", "set", "sidebar.side", "right"])).unwrap().unwrap()),
        ("settings.set", json!({ "path": "sidebar.side", "value": "right" }))
    );
    assert_eq!(
        call(parse(&args(&["config", "get", "sidebar.side"])).unwrap().unwrap()),
        ("settings.get", json!({ "path": "sidebar.side" }))
    );
}

/// `cmux config set on cloud` (Leo's walkthrough): `on` is the CLI's short name for `chat.on`.
#[test]
fn on_is_the_default_chat_target_key() {
    let sent = |words: &[&str]| call(parse(&args(words)).unwrap().unwrap());
    assert_eq!(
        sent(&["config", "set", "on", "cloud"]),
        ("settings.set", json!({ "path": "chat.on", "value": "cloud" }))
    );
    assert_eq!(sent(&["settings", "get", "on"]), ("settings.get", json!({ "path": "chat.on" })));
    assert_eq!(sent(&["config", "reset", "on"]), ("settings.reset", json!({ "path": "chat.on" })));
    assert_eq!(sent(&["config", "unset", "on"]), ("settings.unset", json!({ "path": "chat.on" })));
    // The key itself still works, and an alias never shadows a schema key.
    assert_eq!(sent(&["config", "get", "chat.on"]), ("settings.get", json!({ "path": "chat.on" })));
    for (alias, key) in super::super::command::KEY_ALIASES {
        assert!(cmux_config::Schema::embedded().row(alias).is_none(), "{alias} is a key");
        assert_eq!(super::super::command::resolve_alias(alias), *key);
        // The key is in the embedded export (settings-schema.json), which the CLI's list and
        // validate and MCP's settings_* tools read; agents may set it (schemas/settings/source/agent-policy/).
        let row = cmux_config::Schema::embedded().row(key);
        assert!(row.is_some_and(|row| row.agent_settable), "{key} is not an agent-settable key");
    }
}

#[test]
fn settings_list_keys_and_schema_answer_without_the_app() {
    let keys = local(parse(&args(&["settings", "list", "--keys"])).unwrap().unwrap()).unwrap();
    assert_eq!(
        local(parse(&args(&["settings", "list", "--keys", "--keys"])).unwrap().unwrap()).unwrap(),
        keys,
        "repeated completion flag remains harmless",
    );
    let keys: Vec<&str> =
        keys.as_array().unwrap().iter().map(|key| key.as_str().unwrap()).collect();
    assert!(keys.contains(&"sidebar.side") && keys.contains(&"appearance.theme"), "{keys:?}");
    assert!(keys.windows(2).all(|pair| pair[0] < pair[1]), "sorted, no duplicates");
    let section = local(
        parse(&args(&["config", "list", "--keys", "--section", "browser"])).unwrap().unwrap(),
    )
    .unwrap();
    let section = section.as_array().unwrap();
    assert!(!section.is_empty() && section.len() < keys.len());
    assert!(!section.contains(&json!("sidebar.side")));

    let AppCommand::Settings(settings::Command::Document(schema)) =
        parse(&args(&["settings", "schema"])).unwrap().unwrap()
    else {
        panic!("schema is a local document")
    };
    assert_eq!(schema["$schema"], "https://json-schema.org/draft/2020-12/schema");
    assert_eq!(
        schema["properties"]["sidebar"]["properties"]["side"]["enum"],
        json!(["left", "right"])
    );
    assert!(parse(&args(&["settings", "schema", "extra"])).is_err());
    assert!(parse(&args(&["settings", "list", "--nope"])).is_err());
    assert!(parse(&args(&["settings", "list", "--section"])).is_err());
}

#[test]
fn settings_list_leaves_value_reads_to_the_daemon() {
    for scope in ["settings", "config"] {
        assert!(parse(&args(&[scope, "list"])).unwrap().is_none());
        assert!(parse(&args(&[scope, "list", "--section", "appearance"])).unwrap().is_none());
    }
    let error = parse(&args(&["settings", "list", "--section", "nope"])).err().unwrap();
    assert!(error.to_string().contains("appearance"), "{error}");
    assert!(
        parse(&args(&["settings", "list", "--section", "browser", "--section", "general"]))
            .is_err()
    );
}

#[test]
fn settings_validate_reports_what_the_owner_would() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("cmux-next.json");
    let validate = |text: &str| {
        std::fs::write(&file, text).unwrap();
        let path = file.display().to_string();
        local(parse(&args(&["config", "validate", path.as_str()])).unwrap().unwrap())
    };
    let ok = validate("// my rice\n{ \"sidebar\": { \"side\": \"right\", }, \"actions\": {} }\n")
        .unwrap();
    assert_eq!(ok["valid"], true);
    assert_eq!(ok.get("deprecated"), None);

    // A key the file names the old way: valid (it still applies), with the new name.
    let old = validate("{ \"sidebar\": { \"showCounts\": false } }").unwrap();
    assert_eq!(old["valid"], true);
    assert_eq!(old["deprecated"][0]["from"], "sidebar.showCounts");
    assert_eq!(old["deprecated"][0]["to"], "sidebar.workspaceRow.tabCount");
    let message = old["deprecated"][0]["message"].as_str().unwrap();
    assert!(
        message.starts_with("sidebar.showCounts is now sidebar.workspaceRow.tabCount"),
        "{message}"
    );

    let error = validate(
        "{ \"sidebar\": { \"side\": \"top\" }, \"appearance\": { \"glassTransparency\": 9 } }",
    )
    .unwrap_err();
    assert_eq!(error["code"], "settings.invalid");
    let keys: Vec<&Value> =
        error["details"]["diagnostics"].as_array().unwrap().iter().map(|d| &d["path"]).collect();
    assert!(
        keys.contains(&&json!("sidebar.side"))
            && keys.contains(&&json!("appearance.glassTransparency")),
        "{keys:?}"
    );
    let message = error["message"].as_str().unwrap();
    assert!(
        message.contains("sidebar.side does not accept \"top\"; expected one of left, right"),
        "{message}"
    );
    assert!(message.contains("expected a number from 0 to 1"), "{message}");
    let side = error["details"]["diagnostics"]
        .as_array()
        .unwrap()
        .iter()
        .find(|d| d["path"] == "sidebar.side")
        .unwrap();
    assert_eq!(side["accepted"], json!({ "choices": ["left", "right"] }));

    let broken = validate("{ \"sidebar\": ").unwrap_err();
    assert_eq!(broken["details"]["diagnostics"][0]["kind"], "unreadable_file");

    let missing = dir.path().join("nope.json").display().to_string();
    let missing =
        local(parse(&args(&["settings", "validate", missing.as_str()])).unwrap().unwrap());
    assert_eq!(missing.unwrap_err()["code"], "settings.unreadable");
}

/// Lawrence 2026-10-19: `cmux <noun> move-to-window --new` moves the object
/// to a new window, as `cmux <noun> move-to-new-window` does, for every noun.
#[test]
fn move_to_window_new_is_move_to_new_window() {
    for noun in
        ["tab", "tab-group", "pane", "workspace", "workspace-group", "screen", "screen-group"]
    {
        let name = format!("{noun} move-to-window");
        assert_eq!(
            new_window_spelling(&name, &args(&["--new", "--target", "x1"])),
            Some((format!("{noun} move-to-new-window"), args(&["--target", "x1"]))),
            "{noun}"
        );
        assert_eq!(
            new_window_spelling(&name, &args(&["--target", "x1", "--new=true"])),
            Some((format!("{noun} move-to-new-window"), args(&["--target", "x1"]))),
            "{noun} --new=true"
        );
    }
    // Without --new it names a window: the action keeps its own name.
    assert_eq!(new_window_spelling("workspace move-to-window", &args(&["--window", "w1"])), None);
    assert_eq!(new_window_spelling("workspace move-to-window", &args(&["--new=false"])), None);
    assert_eq!(new_window_spelling("workspace rename", &args(&["--new"])), None);
}

/// A Chief turn (`CMUX_CALLER_HOME_CHAT=1`, set by the Chief host) names the
/// Home chat too, so the app opens its tabs beside Home's chat when it does not
/// know the turn's agent session (a Cloud Chief turn on a VM, or a local turn).
#[test]
fn a_chief_turn_names_the_home_chat_as_its_caller() {
    let env = |pairs: &'static [(&'static str, &'static str)]| {
        move |key: &str| pairs.iter().find(|(k, _)| *k == key).map(|(_, v)| (*v).to_owned())
    };
    assert_eq!(
        caller_from(env(&[("CMUX_AGENT_SESSION", "turn-1"), ("CMUX_CALLER_HOME_CHAT", "1")])),
        Some(json!({ "agent_session": "turn-1", "home_chat": true }))
    );
    assert_eq!(
        caller_from(env(&[("CMUX_CALLER_HOME_CHAT", "1")])),
        Some(json!({ "home_chat": true }))
    );
    assert_eq!(
        caller_from(env(&[("CMUX_AGENT_SESSION", "turn-1")])),
        Some(json!({ "agent_session": "turn-1" }))
    );
    assert_eq!(caller_from(env(&[("CMUX_CALLER_HOME_CHAT", "0")])), None);
}

/// An agent names the workspace its session runs in (`CMUX_WORKSPACE_ID`), so
/// the app places it there when no tab shows its chat (a closed chat tab, a
/// Chief subagent told again later), never in the focused workspace, Home
/// (user, 2026-11-18).
#[test]
fn an_agent_names_its_own_workspace_in_its_caller() {
    let env = |pairs: &'static [(&'static str, &'static str)]| {
        move |key: &str| pairs.iter().find(|(k, _)| *k == key).map(|(_, v)| (*v).to_owned())
    };
    assert_eq!(
        caller_from(env(&[("CMUX_AGENT_SESSION", "a1"), ("CMUX_WORKSPACE_ID", "W-1")])),
        Some(json!({ "agent_session": "a1", "workspace": "W-1" }))
    );
    // A terminal caller is found by its terminal; it names no workspace.
    assert_eq!(
        caller_from(env(&[("CMUX_TUI_TERMINAL_ID", "t1"), ("CMUX_WORKSPACE_ID", "W-1")])),
        Some(json!({ "terminal_id": "t1" }))
    );
}

/// `cmux open --link` (the `BROWSER` and `open` shims every agent runs) names
/// its caller, so an agent's link opens beside its own chat, not beside the
/// focused pane in Home (user, 2026-11-18).
#[test]
fn open_link_sends_the_caller() {
    assert!(takes_caller("browser.open_link"));
    assert!(takes_caller("file.open"), "an agent's `cmux open FILE` opens in its own workspace");
}

/// Every page verb sends its caller: the app runs a verb without a tab on the
/// browser nearest the caller, not the person's focused tab in another window
/// (#26648), and an input verb's agent cursor tag says who drives and where
/// (user, 2026-10-20).
#[test]
fn page_verbs_send_the_caller() {
    for method in [
        "browser.page.click",
        "browser.page.fill",
        "browser.page.press",
        "browser.page.drag",
        "browser.page.text",
        "browser.page.navigate",
        "browser.page.screenshot",
        "browser.page.snapshot",
        "browser.page.tabs",
    ] {
        assert!(takes_caller(method), "{method}");
    }
    assert!(takes_caller("action.run"));
    assert!(!takes_caller("settings.get"));
}

/// `cmux browser right <verb>` names its caller, so the app answers the column
/// right of the agent's own chat in its own workspace, never Home's beside the
/// Chief (https://github.com/manaflow-ai/cmux/issues/74419).
#[test]
fn browser_right_sends_the_caller() {
    assert!(takes_caller("browser.page.right"));
}

#[path = "right_tests.rs"]
mod right;

#[path = "refusal_tests.rs"]
mod refusal;

#[test]
fn only_reads_and_keyed_runs_are_resent_after_a_dropped_connection() {
    use super::run::safe_to_resend;
    assert!(safe_to_resend("system.identify", &json!({})));
    assert!(safe_to_resend("action.run", &json!({ "idempotency_key": "mutation_1" })));
    assert!(!safe_to_resend("action.run", &json!({})));
    assert!(!safe_to_resend("errors.clear", &json!({})));
}

#[test]
fn open_link_sends_browser_open_link_with_the_callers_and_terminal() {
    let environment =
        std::collections::HashMap::from([("CMUX_TUI_TERMINAL_ID".to_owned(), "term_1".to_owned())]);
    let mut stdin = "https://signin.aws.amazon.com/oauth?state=x\n".as_bytes();
    let AppCommand::Open { requests, stop_on_failure } = parse_open_with(
        &args(&["--link", "--caller", "python3,aws", "--caller=zsh", "-"]),
        false,
        &environment,
        &mut stdin,
    )
    .unwrap() else {
        panic!("expected open command")
    };
    assert!(stop_on_failure);
    assert_eq!(requests.len(), 1);
    let request = &requests[0];
    assert_eq!(request.method, "browser.open_link");
    assert_eq!(request.params["url"], "https://signin.aws.amazon.com/oauth?state=x");
    assert_eq!(request.params["callers"], json!(["python3", "aws", "zsh"]));
    assert_eq!(request.params["terminal_id"], "term_1");
    assert_eq!(request.params["focus"], false, "a program's browser keeps the terminal's keyboard");
    assert!(request.params.get("target").is_none());

    let AppCommand::Open { requests, .. } = parse_open_with(
        &args(&["--link", "--target", "chrome@Work", "https://a.example/"]),
        false,
        &environment,
        &mut std::io::empty(),
    )
    .unwrap() else {
        panic!("expected open command")
    };
    assert_eq!(requests[0].params["target"], "chrome@Work");
}

#[test]
fn open_link_refuses_files_workspaces_and_stray_flags_without_echoing_urls() {
    let environment = std::collections::HashMap::new();
    let error = parse_open_with(
        &args(&["--link", "https://a.example/", "/tmp/notes?token=SECRET"]),
        false,
        &environment,
        &mut std::io::empty(),
    )
    .unwrap_err()
    .to_string();
    assert!(error.contains("argument 2"), "{error}");
    assert!(!error.contains("SECRET"), "{error}");
    assert!(
        parse_open_with(
            &args(&["--link", "--workspace", "ws_1", "https://a.example/"]),
            false,
            &environment,
            &mut std::io::empty()
        )
        .is_err()
    );
    for stray in [
        vec!["--caller", "aws", "https://a.example/"],
        vec!["--target", "system", "https://a.example/"],
    ] {
        assert!(
            parse_open_with(&args(&stray), false, &environment, &mut std::io::empty()).is_err(),
            "{stray:?} needs --link"
        );
    }
}

/// The app's `not_found` for an unknown CLI action has no reason; an action whose target names
/// nothing gives one, and that reaches the caller instead of reading as a missing command.
#[test]
fn a_missing_target_is_not_a_missing_action() {
    let unknown =
        serde_json::json!({"code": "not_found", "message": "Unknown action 'share chat'"});
    assert!(!names_a_target(&unknown));
    let missing = serde_json::json!({"code": "not_found", "message": "No agent chat is on surface 99.",
        "data": {"action": "share chat", "reason": "No agent chat is on surface 99."}});
    assert!(names_a_target(&missing));
}

/// `cmux workspace group create --remote HOST` is the app's New Remote Group
/// (plans/cmux-next/remote-groups-DESIGN.md): the sidebar document holds remote
/// groups, so the app makes it, with the group's name when one is given.
#[test]
fn workspace_group_create_remote_runs_new_remote_group() {
    let (method, params) = call(
        parse(&args(&["workspace", "group", "create", "--remote", "mini", "--name", "Mini"]))
            .unwrap()
            .expect("an app command"),
    );
    assert_eq!(method, "action.run");
    assert_eq!(params["action"], "remote.newGroup");
    assert_eq!(params["args"], json!({ "destination": "mini", "name": "Mini" }));
    assert_eq!(params["wait"], true);
    let (_, params) =
        call(parse(&args(&["workspace", "group", "create", "--remote=box"])).unwrap().unwrap());
    assert_eq!(params["args"], json!({ "destination": "box" }));
}

/// `--parent GROUP` makes a nested group (New Subgroup) inside GROUP, named.
#[test]
fn workspace_group_create_parent_runs_new_subgroup() {
    let (method, params) = call(
        parse(&args(&["workspace", "group", "create", "--parent", "grp_1", "--name", "API"]))
            .unwrap()
            .expect("an app command"),
    );
    assert_eq!(method, "action.run");
    assert_eq!(params["action"], "workspaceGroup.newSubgroup");
    assert_eq!(params["args"], json!({ "group": "grp_1", "name": "API" }));
}

/// A plain group stays the daemon's (`workspace_group.create`); a flag with no
/// value, or a remote group inside a parent, is a usage error.
#[test]
fn workspace_group_create_without_remote_or_parent_stays_with_the_daemon() {
    assert_eq!(parse(&args(&["workspace", "group", "create", "--name", "Work"])).unwrap(), None);
    assert_eq!(parse(&args(&["workspace", "group", "list"])).unwrap(), None);
    assert!(parse(&args(&["workspace", "group", "create", "--remote"])).is_err());
    assert!(parse(&args(&["workspace", "group", "create", "--parent", "grp_1"])).is_err());
    assert!(
        parse(&args(&["workspace", "group", "create", "--remote", "a", "--parent", "grp_1"]))
            .is_err()
    );
    assert!(
        parse(&args(&["workspace", "group", "create", "--remote", "a", "--color", "red"])).is_err()
    );
}

/// u18462: `cmux open --as-text FILE` (alias `--source`) asks the app to open
/// HTML, SVG and Markdown as their source in the code editor; a plain open
/// sends no `as_text`, and the flag never applies to URLs from stdin or --link.
#[test]
fn open_as_text_sends_as_text_with_the_files() {
    let environment = std::collections::HashMap::new();
    for flag in ["--as-text", "--source"] {
        let AppCommand::Open { requests, .. } = parse_open_with(
            &args(&[flag, "/tmp/site/index.html", "/tmp/site/README.md"]),
            false,
            &environment,
            &mut std::io::empty(),
        )
        .unwrap() else {
            panic!("expected open command")
        };
        assert_eq!(requests.len(), 1, "{flag}");
        assert_eq!(requests[0].method, "file.open");
        assert_eq!(requests[0].params["as_text"], json!(true), "{flag}");
        assert_eq!(
            requests[0].params["paths"],
            json!(["/tmp/site/index.html", "/tmp/site/README.md"])
        );
    }
    let AppCommand::Open { requests, .. } = parse_open_with(
        &args(&["/tmp/site/index.html"]),
        false,
        &environment,
        &mut std::io::empty(),
    )
    .unwrap() else {
        panic!("expected open command")
    };
    assert!(requests[0].params.get("as_text").is_none());
    assert!(
        parse_open_with(
            &args(&["--as-text", "-"]),
            false,
            &environment,
            &mut "https://a.example/\n".as_bytes()
        )
        .is_err()
    );
    assert!(
        parse_open_with(
            &args(&["--as-text", "--link", "https://a.example/"]),
            false,
            &environment,
            &mut std::io::empty()
        )
        .is_err()
    );
    assert!(
        parse_open_with(
            &args(&["--as-text=yes", "/tmp/a.html"]),
            false,
            &environment,
            &mut std::io::empty()
        )
        .is_err()
    );
}

/// A fake app that serves every connection at once, like the app's control socket: a plain
/// `ping` gets `PONG`, `slow.get` answers after `slow`, any other method at once (its result
/// names the method). Returns the socket and a guard that keeps it.
fn concurrent_fake_app(slow: Duration) -> (PathBuf, cmux_unix_socket::TestDir) {
    hooked_fake_app(move || std::thread::sleep(slow), || {})
}

/// [`concurrent_fake_app`] with hooks: `hold_slow` runs before `slow.get` answers (it answers when
/// the hook returns), `pinged` on each `ping` before its `PONG`.
fn hooked_fake_app(
    hold_slow: impl Fn() + Send + Sync + 'static,
    pinged: impl Fn() + Send + Sync + 'static,
) -> (PathBuf, cmux_unix_socket::TestDir) {
    use std::os::unix::net::UnixListener;
    let dir = cmux_unix_socket::short_test_dir("cmux-app-busy");
    let socket = dir.path().join("app.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let hooks = std::sync::Arc::new((hold_slow, pinged));
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { return };
            let hooks = hooks.clone();
            std::thread::spawn(move || {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut writer = stream;
                let mut line = String::new();
                while reader.read_line(&mut line).unwrap_or(0) > 0 {
                    if line.trim() == "ping" {
                        (hooks.1)();
                        let _ = writeln!(writer, "PONG");
                    } else {
                        let request: Value = serde_json::from_str(&line).unwrap();
                        let method = request["method"].as_str().unwrap_or_default().to_owned();
                        if method == "slow.get" {
                            (hooks.0)();
                        }
                        let reply = json!({ "id": 1, "ok": true, "result": { "method": method } });
                        let _ = writeln!(writer, "{reply}");
                    }
                    line.clear();
                }
            });
        }
    });
    (socket, dir)
}

/// #32724: a request the app answers after several read windows still gets its answer while
/// the app is alive (it answers `ping`), and `identify` and the dialog list (`feed.list`) sent
/// meanwhile complete instead of failing or waiting behind it. Each step waits for the event it
/// needs (the app saw two pings; the test let `slow.get` answer), never for a time to pass: under
/// load a 150 ms budget for `identify` failed ("did not answer within 0 s", rbx, 2026-12-03).
#[test]
fn a_slow_request_waits_for_a_live_app_while_identify_and_dialog_list_complete() {
    // The slow request's read window, the product's liveness check: past each window with no
    // answer it pings the app and reads on while the app answers.
    const WINDOW: Duration = Duration::from_secs(1);
    // Only how long a broken build may take to fail, never what a pass waits for.
    const FAIL_AFTER: Duration = Duration::from_secs(60);
    let (release, released) = std::sync::mpsc::channel::<()>();
    let (pinged, pings) = std::sync::mpsc::channel::<()>();
    let (released, pinged) = (std::sync::Mutex::new(released), std::sync::Mutex::new(pinged));
    let (socket, _dir) = hooked_fake_app(
        move || {
            let _ = released.lock().unwrap().recv();
        },
        move || {
            let _ = pinged.lock().unwrap().send(());
        },
    );
    let slow_socket = socket.clone();
    let slow = std::thread::spawn(move || {
        let mut stream = connect(&slow_socket).unwrap();
        request(&mut stream, "slow.get", json!({}), WINDOW)
    });
    // Two pings: the slow request read past two windows and found the app alive each time.
    for ping in 1..=2 {
        assert!(pings.recv_timeout(FAIL_AFTER).is_ok(), "no ping {ping}: the slow request stopped");
    }
    // `slow.get` answers only when released below, so these cannot be waiting behind it.
    let bound = Some(Instant::now() + FAIL_AFTER);
    for method in ["system.identify", "feed.list"] {
        let mut stream = connect(&socket).unwrap();
        let answer = request_by(&mut stream, method, json!({}), READ_TIMEOUT, bound);
        assert_eq!(answer.unwrap().unwrap()["method"], method);
    }
    release.send(()).unwrap();
    let answer = slow.join().unwrap();
    assert_eq!(answer.unwrap().unwrap()["method"], "slow.get", "a live app's slow request failed");
}

/// #32724, under artificial CPU starvation (four spinning threads per core): a request whose
/// answer comes long after its read window is answered, not failed, while the app answers `ping`.
///
/// The starvation is this test's alone: it runs again in a child process of its own
/// ([`STARVED_CHILD`]), which on Linux keeps itself to two CPUs ([`starve_only_this_process`]) and
/// spins four threads on each. It spun four threads per core of the host inside the shared test
/// process until 2026-12-03, and on a 192-core runner its 768 spinners starved the tests that ran
/// beside it: the CLI suites at 32 threads failed 11 times in 5 runs on 6 timing tests
/// (`a_slow_live_app_still_names_the_chat_target` 4 of 5), each an app judged gone because its
/// `PONG` came late.
#[test]
fn a_request_is_answered_not_failed_under_cpu_starvation() {
    use std::sync::atomic::{AtomicBool, Ordering};
    if std::env::var_os(STARVED_CHILD).is_none() {
        let path = module_path!().split_once("::").map_or(module_path!(), |(_, rest)| rest);
        let name = format!("{path}::a_request_is_answered_not_failed_under_cpu_starvation");
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args([name.as_str(), "--exact", "--nocapture", "--test-threads", "1"])
            .env(STARVED_CHILD, "1")
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&output.stdout);
        assert!(
            output.status.success() && stdout.contains("1 passed"),
            "the starved child did not pass its one test:\nstdout:\n{stdout}\nstderr:\n{}",
            String::from_utf8_lossy(&output.stderr)
        );
        return;
    }
    let cores = starve_only_this_process();
    let (socket, _dir) = concurrent_fake_app(Duration::from_millis(1200));
    let stop = std::sync::Arc::new(AtomicBool::new(false));
    let spinners: Vec<_> = (0..cores * 4)
        .map(|_| {
            let stop = stop.clone();
            std::thread::spawn(move || {
                let mut spins = 0u64;
                while !stop.load(Ordering::Relaxed) {
                    spins = std::hint::black_box(spins.wrapping_add(1));
                }
            })
        })
        .collect();
    let mut stream = connect(&socket).unwrap();
    let slow = request(&mut stream, "slow.get", json!({}), Duration::from_millis(100));
    let mut stream = connect(&socket).unwrap();
    let identify = request(&mut stream, "system.identify", json!({}), Duration::from_millis(100));
    stop.store(true, Ordering::Relaxed);
    for spinner in spinners {
        spinner.join().unwrap();
    }

    assert_eq!(slow.unwrap().unwrap()["method"], "slow.get");
    assert_eq!(identify.unwrap().unwrap()["method"], "system.identify");
}

/// Set in the child process [`a_request_is_answered_not_failed_under_cpu_starvation`] starves.
const STARVED_CHILD: &str = "CMUX_CLI_STARVED_CHILD";

/// The CPUs this thread, and every thread it starts after, may run on: two of the ones it has on
/// Linux, so four spinners per CPU starve this process and not the host; every one elsewhere (no
/// affinity call), which the child process still keeps away from the other tests' process.
fn starve_only_this_process() -> usize {
    #[cfg(target_os = "linux")]
    // SAFETY: a zeroed cpu_set_t is an empty set; the calls read and write only `set`, for this thread (0).
    unsafe {
        let mut set: libc::cpu_set_t = std::mem::zeroed();
        if libc::sched_getaffinity(0, size_of::<libc::cpu_set_t>(), &mut set) == 0 {
            let allowed: Vec<usize> =
                (0..libc::CPU_SETSIZE as usize).filter(|&cpu| libc::CPU_ISSET(cpu, &set)).collect();
            if allowed.len() > 2 {
                let mut two: libc::cpu_set_t = std::mem::zeroed();
                for &cpu in &allowed[..2] {
                    libc::CPU_SET(cpu, &mut two);
                }
                if libc::sched_setaffinity(0, size_of::<libc::cpu_set_t>(), &two) == 0 {
                    return 2;
                }
            }
        }
    }
    std::thread::available_parallelism().map_or(4, |count| count.get())
}

/// An app that does not answer `ping` either is gone or wedged: the read still ends at its window.
#[test]
fn a_request_to_an_app_that_does_not_answer_ping_ends_at_its_window() {
    let dir = cmux_unix_socket::short_test_dir("cmux-app-silent");
    let socket = dir.path().join("app.sock");
    // Never accepted: the request and the `ping` wait in the backlog and nothing answers.
    let _listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    let mut stream = UnixStream::connect(&socket).unwrap();
    let started = Instant::now();
    let answer = request(&mut stream, "system.identify", json!({}), Duration::from_millis(200));
    assert_eq!(answer, Err(wait::timeout_message(Duration::from_millis(200))));
    assert!(started.elapsed() < Duration::from_secs(5), "{:?}", started.elapsed());
}

/// #32724: an app that says nothing ran because its daemon connection was reconnecting
/// (`unavailable`, `not_run`) is asked again by the CLI; the caller sees only the answer.
#[test]
fn a_not_run_refusal_is_retried_inside_the_cli() {
    let refused = json!({ "id": 1, "ok": false, "error": { "code": "unavailable",
        "message": "the daemon connection closed", "data": { "not_run": true, "state": "not_run", "retry_after_ms": 1 } } });
    let answered = json!({ "id": 1, "ok": true, "result": { "machines": [] } });
    let (socket, app) = fake_app(vec![refused.clone(), refused, answered]);
    let mut stream = connect(&socket).unwrap();
    let answer = request_with_retry(
        &mut stream,
        "action.run",
        &json!({ "action": "cloud.list" }),
        READ_TIMEOUT,
    );
    drop(stream);
    let connections = app.join().unwrap();
    assert_eq!(answer.unwrap().unwrap()["machines"], json!([]));
    assert_eq!(connections[0].len(), 3, "{connections:?}");
}

/// An app whose daemon connection takes 5 s to come back (every answer until then `unavailable`, `not_run`):
/// the CLI asks again, with backoff, until the request's deadline, and the caller gets the answer. Five fixed
/// tries (about 3 s) failed this slow-but-working daemon.
#[test]
fn a_daemon_that_comes_back_after_5_s_is_waited_for() {
    use std::os::unix::net::UnixListener;
    let dir = cmux_unix_socket::short_test_dir("cmux-app-slow");
    let socket = dir.path().join("app.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let back_after = Duration::from_secs(5);
    let app = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let mut writer = stream;
        let (mut line, mut asked, mut first) = (String::new(), 0, None);
        while reader.read_line(&mut line).unwrap() > 0 {
            line.clear();
            asked += 1;
            let since = *first.get_or_insert_with(Instant::now);
            let answer = if since.elapsed() < back_after {
                json!({ "id": 1, "ok": false, "error": { "code": "unavailable",
                    "message": "the daemon connection closed", "data": { "not_run": true, "state": "not_run", "retry_after_ms": 100 } } })
            } else {
                json!({ "id": 1, "ok": true, "result": { "machines": [] } })
            };
            writeln!(writer, "{answer}").unwrap();
            if answer["ok"] == true {
                break;
            }
        }
        drop(dir);
        asked
    });
    let mut stream = connect(&socket).unwrap();
    let started = Instant::now();
    let answer = request_with_retry(
        &mut stream,
        "action.run",
        &json!({ "action": "cloud.list" }),
        READ_TIMEOUT,
    );
    let took = started.elapsed();
    drop(stream);
    let asked = app.join().unwrap();
    assert_eq!(answer.unwrap().unwrap()["machines"], json!([]), "asked {asked} times in {took:?}");
    // The retry behaviour, not a wall-clock window a loaded runner can miss: the app was asked again until it
    // answered (more than the old five tries), and never before its 5 s were up.
    assert!(took >= back_after, "{took:?}");
    assert!(asked > 6, "more than the old five retries: {asked}");
}

/// A caller with its own short budget (an MCP tool call) keeps it: a refusal that never passes ends at that
/// budget, not at the 30 s a person's command waits.
#[test]
fn a_short_caller_keeps_its_own_deadline() {
    use std::os::unix::net::UnixListener;
    let dir = cmux_unix_socket::short_test_dir("cmux-app-short");
    let socket = dir.path().join("app.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let app = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let mut writer = stream;
        let (mut line, mut asked) = (String::new(), 0);
        while reader.read_line(&mut line).unwrap_or(0) > 0 {
            line.clear();
            asked += 1;
            let refused = json!({ "id": 1, "ok": false, "error": { "code": "unavailable",
                "message": "the daemon connection closed", "data": { "not_run": true, "state": "not_run", "retry_after_ms": 50 } } });
            if writeln!(writer, "{refused}").is_err() {
                break;
            }
        }
        drop(dir);
        asked
    });
    let mut stream = connect(&socket).unwrap();
    let budget = Duration::from_millis(600);
    let answer = request_with_retry_within(
        &mut stream,
        "action.run",
        &json!({ "action": "cloud.list" }),
        budget,
    );
    drop(stream);
    let asked = app.join().unwrap();
    let refusal = answer.unwrap().unwrap_err();
    assert_eq!(refusal["code"], "unavailable", "{refusal}");
    // Asked again within the budget, then the refusal is the answer: named, and far short of the 30 s floor.
    assert!(asked > 1, "{asked}");
    let waited = refusal["data"]["not_run_waited_ms"].as_u64().unwrap();
    assert!(u128::from(waited) < run::NOT_RUN_DEADLINE_FLOOR.as_millis() / 2, "{refusal}");
}

/// A refusal that says nothing ran and never passes is answered at the request's deadline, never held past it.
#[test]
fn a_not_run_refusal_that_never_passes_ends_at_the_deadline() {
    assert_eq!(run::not_run_deadline(None), run::NOT_RUN_DEADLINE_FLOOR);
    assert_eq!(run::not_run_deadline(Some(READ_TIMEOUT)), run::NOT_RUN_DEADLINE_FLOOR);
    assert_eq!(run::not_run_deadline(Some(WAITING_RUN_TIMEOUT)), WAITING_RUN_TIMEOUT);
    let refused = json!({ "code": "busy", "data": { "not_run": true, "retry_after_ms": 100 } });
    let waits: Vec<u128> = (0..6).map(|n| run::retry_wait(&refused, n).as_millis()).collect();
    assert_eq!(waits, [100, 200, 400, 800, 1600, 2000]);
}

/// A person's `cmux machine new` / `cloud new-machine` opens the machine it made, so the window's
/// new-terminal button opens there; a script's JSON or quiet run, a machine still starting, and
/// every other action open nothing. The open is `cloud new-terminal-on-machine` on that machine.
#[test]
fn a_persons_new_machine_opens_the_machine_it_made() {
    let params = json!({ "action": "cloud new-machine" });
    let made = json!({ "result": { "machine_id": "vm_1", "target": "machine:vm_1", "status": "running" } });
    assert_eq!(created_target(OutputMode::Human, &params, &made).as_deref(), Some("machine:vm_1"));
    let bare = json!({ "result": { "machine_id": "vm_2" } });
    assert_eq!(created_target(OutputMode::Human, &params, &bare).as_deref(), Some("machine:vm_2"));
    assert_eq!(created_target(OutputMode::Json, &params, &made), None);
    assert_eq!(created_target(OutputMode::Quiet, &params, &made), None);
    let starting = json!({ "result": { "pending": true, "status": "creating" } });
    assert_eq!(created_target(OutputMode::Human, &params, &starting), None);
    assert_eq!(created_target(OutputMode::Human, &json!({ "action": "cloud exec" }), &made), None);

    let (method, open) = call(open_created_command("machine:vm_1".to_owned()).unwrap());
    assert_eq!(method, "action.run");
    assert_eq!(open["action"], "cloud new-terminal-on-machine");
    assert_eq!(open["cli"], true, "named by its CLI name: {open}");
    assert!(open.to_string().contains("machine:vm_1"), "{open}");
    assert_eq!(open["focus"], true, "a CLI run shows the workspace only when it asks to: {open}");
}

/// A reply that trickles in a byte at a time, each inside the read window, still ends at the
/// request's deadline: every socket read gets only what is left of it, not a fresh window.
#[test]
fn a_reply_sent_in_chunks_ends_at_the_deadline() {
    let (reader, mut writer) = UnixStream::pair().unwrap();
    let sender = std::thread::spawn(move || {
        for _ in 0..30 {
            std::thread::sleep(Duration::from_millis(30));
            if writer.write_all(b" ").is_err() {
                return;
            }
        }
        let _ = writer.write_all(b"{\"id\":1,\"ok\":true,\"result\":{}}\n");
    });
    let started = Instant::now();
    let deadline = Some(started + Duration::from_millis(300));
    let answer =
        read_reply(&reader, "slow.get", Some(Duration::from_millis(100)), deadline, |_, _| true);
    let waited = started.elapsed();
    drop(reader);
    sender.join().unwrap();

    assert_eq!(answer, Ok(Err(deadline_passed("slow.get"))));
    assert!(waited < Duration::from_millis(700), "{waited:?}");
}

/// The liveness ping is held to the request's deadline: it gets what is left, not a whole read
/// window, and one that ends past the deadline gives the deadline refusal, not a transport error.
#[test]
fn the_ping_gets_only_what_is_left_of_the_deadline() {
    let (reader, _writer) = UnixStream::pair().unwrap();
    let windows = std::cell::RefCell::new(Vec::new());
    let started = Instant::now();
    let deadline = Some(started + Duration::from_millis(300));
    let answer =
        read_reply(&reader, "slow.get", Some(Duration::from_millis(200)), deadline, |_, window| {
            windows.borrow_mut().push(window);
            // A probe that takes its whole window and a little more, then finds nobody.
            std::thread::sleep(window + Duration::from_millis(20));
            false
        });

    assert_eq!(answer, Ok(Err(deadline_passed("slow.get"))));
    let windows = windows.into_inner();
    assert_eq!(windows.len(), 1, "{windows:?}");
    assert!(windows.iter().all(|window| *window <= Duration::from_millis(110)), "{windows:?}");
}

#[test]
fn app_publish_versions_rollback_and_ls_run_here_not_on_the_app_socket() {
    let parsed = |words: &[&str]| match parse(&args(words)) {
        Ok(Some(AppCommand::Published(parsed))) => parsed.command,
        other => panic!("{words:?} parsed to {other:?}"),
    };
    assert_eq!(
        parsed(&["app", "publish", "web", "--port", "3000"]),
        cmux_apps::cli::Command::Publish {
            name: Some("web".into()),
            port: Some(3000),
            cmd: None,
            dir: None,
            git_ref: None,
            include_dirty: false,
            share_team: false,
        }
    );
    assert_eq!(
        parsed(&["app", "versions", "web"]),
        cmux_apps::cli::Command::Versions { name: "web".into() }
    );
    assert_eq!(
        parsed(&["app", "rollback", "web", "--to", "v1"]),
        cmux_apps::cli::Command::Rollback { name: "web".into(), to: Some(1) }
    );
    assert_eq!(parsed(&["app", "ls"]), cmux_apps::cli::Command::Ls);
    assert!(parse(&args(&["app", "publish", "--port", "x"])).is_err());
}

#[test]
fn app_publish_include_dirty_leaves_a_following_json_to_the_output_mode() {
    let (global, command) = super::super::parse_globals(&args(&[
        "app",
        "publish",
        "web",
        "--cmd",
        "npm start",
        "--include-dirty",
        "--json",
    ]))
    .unwrap();
    assert_eq!(global.output, OutputMode::Json);
    assert_eq!(command, args(&["app", "publish", "web", "--cmd", "npm start", "--include-dirty"]));
}

/// An agent's `cmux window screenshot` of Home came back grey and was read as a blank pane: the
/// grey is the app's privacy mask. The CLI's line names the masked areas for every screenshot
/// verb; a raw capture, an empty list or another action adds nothing.
#[test]
fn a_masked_screenshot_says_what_its_grey_areas_are() {
    let masked = json!({ "id": "run_1", "result": { "path": "/tmp/s.png", "masked": 2, "masked_areas": ["chat", "home"] } });
    for action in ["window screenshot", "pane screenshot", "tab screenshot"] {
        let note = page::masked_note(&json!({ "action": action }), &masked).expect(action);
        assert!(note.contains("chat, home"), "{action}: {note}");
        assert!(note.contains("not blank"), "{action}: {note}");
    }
    let raw = json!({ "result": { "path": "/tmp/s.png" } });
    assert_eq!(page::masked_note(&json!({ "action": "window screenshot" }), &raw), None);
    let none = json!({ "result": { "path": "/tmp/s.png", "masked": 0, "masked_areas": [] } });
    assert_eq!(page::masked_note(&json!({ "action": "window screenshot" }), &none), None);
    assert_eq!(page::masked_note(&json!({ "action": "window close" }), &masked), None);
}

/// Leo: "you guys kept fighting focus". `cmux cloud start-session --no-focus` (an agent's or a probe's
/// start, `cloud start-chat --no-focus`'s step) says `focus: false` in the run itself, never an argument the
/// action does not take; the app then shows, selects and raises nothing for it. Without the flag the run is
/// today's: no `focus` at all, so a CLI start changes the app's view only with `--focus` (a person's own
/// start in the app is origin `user`, which always may: `ActionInvocation.allowsViewChange`).
#[test]
fn no_focus_asks_the_app_to_leave_the_view_alone() {
    let start = |extra: &[&str]| {
        let mut words = args(&["--name", "box", "--agent", "claude"]);
        words.extend(args(extra));
        let (method, params) =
            call(run_action("cloud start-session", &words, ActionName::Cli).unwrap());
        assert_eq!(method, "action.run");
        assert_eq!(params["args"]["name"], "box");
        params
    };
    let quiet = start(&["--no-focus"]);
    assert_eq!(quiet["focus"], false, "{quiet}");
    assert!(quiet["args"].get("noFocus").is_none(), "{quiet}");
    // Today's runs, unchanged: none says focus, and `--focus` asks for the view change.
    assert!(start(&[]).get("focus").is_none());
    assert_eq!(start(&["--focus"])["focus"], true);
    // An action with its own `focus` argument (`open-remote`) gets it as that argument too.
    let (_, remote) =
        call(run_action("open-remote", &args(&["--no-focus"]), ActionName::Cli).unwrap());
    assert_eq!(
        (remote["focus"].clone(), remote["args"]["focus"].clone()),
        (json!(false), json!(false))
    );
    // A person's `cmux cloud new-machine` opens the machine it made; with `--no-focus` nothing opens.
    let made = json!({ "result": { "machine_id": "vm_1", "status": "running" } });
    let (_, asked) =
        call(run_action("cloud new-machine", &args(&["--no-focus"]), ActionName::Cli).unwrap());
    assert_eq!(created_target(OutputMode::Human, &asked, &made), None);
    let (_, plain) = call(run_action("cloud new-machine", &[], ActionName::Cli).unwrap());
    assert_eq!(created_target(OutputMode::Human, &plain, &made).as_deref(), Some("machine:vm_1"));
    // `cmux vm start-session --help` lists it.
    let help = super::super::cloud_help::verb_help("start-session", false).unwrap();
    assert!(help.contains("[--no-focus]"), "{help}");
}

/// `cmux app hangs` reads the app's every-build `app.hangs` (never `app call`, which is debug
/// only, and never an `action.run`); `--limit` must be a count.
#[test]
fn hangs_reads_the_release_stall_counts() {
    let (method, params) = call(parse(&args(&["app", "hangs"])).unwrap().unwrap());
    assert_eq!(method, APP_HANGS_METHOD);
    assert_eq!(method, "app.hangs");
    assert_eq!(params, json!({}));
    let (_, params) = call(parse(&args(&["app", "hangs", "--limit", "5"])).unwrap().unwrap());
    assert_eq!(params, json!({ "limit": 5 }));
    assert!(parse(&args(&["app", "hangs", "--limit", "many"])).is_err());
    assert!(parse(&args(&["app", "hangs", "--limit", "0"])).is_err());
    assert!(parse(&args(&["app", "hangs", "--clear"])).is_err());
    assert!(parse(&args(&["app", "hangs", "reset"])).is_err());
}

/// `cmux apps install REF` waits up to 200 s for the person's click on the App Store's consent
/// card; a terminal is told so instead of sitting silent (ask-b6bc62ad66), a pipe is not.
#[test]
fn apps_install_tells_a_terminal_it_waits_for_the_person() {
    let words: Vec<String> = ["--app", "github.com/manaflow-ai/cmux-extension-sample"]
        .into_iter()
        .map(str::to_owned)
        .collect();
    let command = run_action("apps install", &words, ActionName::Cli).expect("apps install parses");
    let notice = person_wait_notice("apps install", &command, true).expect("a terminal is told");
    assert!(notice.contains("apps install") && notice.contains("200 s"), "{notice}");
    assert_eq!(person_wait_notice("apps install", &command, false), None);
    let list = run_action("apps reload", &[], ActionName::Cli).expect("apps reload parses");
    assert_eq!(person_wait_notice("apps reload", &list, true), None);
}

#[test]
fn a_close_without_an_outcome_reads_whether_the_tab_is_gone() {
    use super::close_outcome::{AfterClose, classify, closes_a_tab};
    assert!(closes_a_tab("browser.page.close", &serde_json::json!({"tab": "tab_1"})));
    assert!(!closes_a_tab("browser.page.close", &serde_json::json!({})));
    assert!(!closes_a_tab("browser.page.navigate", &serde_json::json!({"tab": "tab_1"})));
    assert_eq!(classify(&Ok(Ok(serde_json::json!({"tab": "tab_1"})))), AfterClose::Open);
    assert_eq!(classify(&Ok(Err(serde_json::json!({"code": "not_found"})))), AfterClose::Closed);
    assert_eq!(classify(&Ok(Err(serde_json::json!({"code": "timeout"})))), AfterClose::Unknown);
    assert_eq!(
        classify(&Err(serde_json::json!({"code": "transport.failed"}))),
        AfterClose::Unknown
    );
}
