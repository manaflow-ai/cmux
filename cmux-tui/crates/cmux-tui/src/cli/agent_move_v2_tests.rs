use super::*;

fn ask<'a>(
    sessions: &'a [String],
    target: &'a str,
    from: Option<&'a str>,
    all_idle: bool,
) -> Ask<'a> {
    Ask {
        sessions,
        target,
        from,
        all_idle,
        options: &[],
        dry_run: false,
        timings: false,
        yes: false,
    }
}

#[test]
fn cloud_and_here_take_cloud_v2_and_the_rest_keep_their_routes() {
    let one = vec!["s1".to_owned()];
    assert_eq!(place_for(&ask(&one, "cloud", None, false)), Some("cloud"));
    assert_eq!(place_for(&ask(&one, "local", None, false)), Some("local"));
    assert_eq!(place_for(&ask(&one, "local", Some("peer"), false)), None);
    assert_eq!(place_for(&ask(&one, "vm:abc", None, false)), None);
    assert_eq!(place_for(&ask(&one, "auto", None, false)), None);
    assert_eq!(place_for(&ask(&[], "cloud", None, true)), None);
}

#[test]
fn the_url_is_cloud_v2_on_the_apps_api() {
    assert_eq!(
        cloud_v2_url("https://cloud-api.cmux.dev/"),
        "https://cloud-api.cmux.dev/v1/cloud/v2"
    );
}

#[test]
fn the_words_carry_force_and_interrupt_only() {
    let options = ["--interrupt".to_owned(), "--after-turn".to_owned()];
    assert_eq!(
        bridge_words("s1", "cloud", &options),
        ["move", "--session", "s1", "--on", "cloud", "--json", "--interrupt"]
    );
}

/// The matrix's both-edit bring-back (run 48716557019) asked `cmux move --to here --force` and
/// the bridge got `--interrupt`: `--force` was folded into `--interrupt` before it, so the
/// folder conflict never took the backup path.
#[test]
fn force_reaches_the_bridge_as_force() {
    let options = ["--force".to_owned()];
    assert_eq!(
        bridge_words("s1", "local", &options),
        ["move", "--session", "s1", "--on", "local", "--json", "--force"]
    );
}

#[test]
fn moved_and_already_are_placed() {
    let moved = read_answer(Some(0), "cloud", "{\"status\":\"moved\",\"place\":\"cloud\"}\n", "");
    assert!(
        matches!(moved, Answer::Placed { ref status, ref place, .. } if status == "moved" && place == "cloud")
    );
    let already = read_answer(Some(0), "local", "{\"status\":\"already\",\"place\":\"local\"}", "");
    assert!(matches!(already, Answer::Placed { ref status, .. } if status == "already"));
}

#[test]
fn a_chat_never_in_cloud_is_already_here() {
    let refused = read_answer(
        Some(1),
        "local",
        "{\"error\":{\"message\":\"this chat has not been in Cloud\"}}",
        "",
    );
    assert!(
        matches!(refused, Answer::Placed { ref status, ref place, .. } if status == "already" && place == "local")
    );
}

#[test]
fn a_server_refusal_keeps_its_details_beside_the_timings() {
    let Answer::Failed(error) = read_answer(
        Some(1),
        "cloud",
        r#"{"error":{"code":"http_502","message":"Codex is not set up","details":{"reason":"team-unreachable","edge":{"addr":"none","curl":"6"}}},"steps":[],"totalMs":7}"#,
        "",
    ) else {
        panic!("a refusal is a failure");
    };
    assert_eq!(error["details"]["reason"], "team-unreachable");
    assert_eq!(error["details"]["edge"], json!({"addr": "none", "curl": "6"}));
    assert_eq!(error["details"]["timings"]["bridge_ms"], 7);
}

#[test]
fn a_refusal_keeps_its_code_message_and_stage_timings() {
    let Answer::Failed(error) = read_answer(
        Some(1),
        "cloud",
        r#"{"error":{"code":"busy","message":"a turn runs"},"steps":[{"step":"local_get","ms":3}],"totalMs":5}"#,
        "",
    ) else {
        panic!("a refusal is a failure");
    };
    assert_eq!(error["code"], "busy");
    assert_eq!(error["message"], "a turn runs");
    assert_eq!(
        error["details"]["timings"],
        json!({"steps": [{"step": "local_get", "ms": 3}], "bridge_ms": 5})
    );
    let Answer::Failed(error) = read_answer(Some(2), "cloud", "", "usage: x\nboom") else {
        panic!()
    };
    assert_eq!(error["code"], "move.cloud_v2_failed");
    assert_eq!(error["message"], "boom");
    assert_eq!(error["details"], json!({}));
}

#[test]
fn the_bridge_is_found_only_beside_cmux() {
    let dir = std::env::temp_dir().join(format!("cmux-move-v2-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let exe = dir.join("cmux");
    assert_eq!(bridge_beside(&exe), None);
    std::fs::write(dir.join(BRIDGE_BIN), "").unwrap();
    assert_eq!(bridge_beside(&exe), Some(dir.join(BRIDGE_BIN)));
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_person_reads_where_the_chat_is() {
    assert_eq!(human_line("s1", "moved", "cloud"), "moved s1 in Cloud");
    assert_eq!(human_line("s1", "already", "local"), "s1 is already on this computer");
}

/// The app may run on another backend than its bundle names; its token goes only to its own API.
#[test]
fn a_token_goes_to_the_api_it_is_for_not_the_bundles() {
    let (staging, production) = ("https://staging.example", "https://production.example");
    let bundle = || Some(production.to_owned());
    assert_eq!(known_origin(Some(staging), bundle()).as_deref(), Some(staging));
    // No token yet: the bundle's API, so a slow mint does not refuse the move.
    assert_eq!(known_origin(None, bundle()).as_deref(), Some(production));
    assert_eq!(known_origin(None, None), None);
}

fn minted(origin: &str) -> super::super::auth_token::AppToken {
    super::super::auth_token::AppToken {
        token: zeroize::Zeroizing::new("t".to_owned()),
        team: "team".to_owned(),
        api_origin: origin.to_owned(),
    }
}

#[test]
fn a_mint_that_passes_is_tried_again_and_never_called_signed_out() {
    let answers = std::cell::RefCell::new(vec![
        Ok(minted("https://cmux.example")),
        Err("unavailable".to_owned()),
    ]);
    let waited = std::cell::RefCell::new(Vec::new());
    let origin = app_origin(
        |_| answers.borrow_mut().pop().unwrap(),
        |pause| waited.borrow_mut().push(pause),
    );
    assert_eq!(origin.unwrap(), "https://cmux.example");
    assert_eq!(waited.borrow().len(), 1);

    let tries = std::cell::Cell::new(0);
    let error = app_origin(
        |_| {
            tries.set(tries.get() + 1);
            Err("unavailable".to_owned())
        },
        |_| {},
    )
    .unwrap_err();
    assert_eq!(tries.get(), MINT_RETRY_WAITS.len() + 1);
    assert_eq!(error["code"], "move.cloud_unreachable");
    assert_eq!(error["retryable"], true);
}

#[test]
fn signed_out_and_no_team_still_say_signed_out_at_once() {
    for code in ["not_signed_in", "no_team"] {
        let tries = std::cell::Cell::new(0);
        let error = app_origin(
            |_| {
                tries.set(tries.get() + 1);
                Err(code.to_owned())
            },
            |_| panic!("a signed-out app is not waited on"),
        )
        .unwrap_err();
        assert_eq!(tries.get(), 1);
        assert_eq!(error["code"], "move.cloud_signed_out");
        assert_eq!(error["retryable"], false);
    }
}

#[test]
fn the_bridge_gets_the_minted_token_and_nothing_else_of_the_answer() {
    let answer = json!({"access_token": "t", "expires_in": 600, "team": "team_a",
                        "api_origin": "https://cmux.example", "user": {"email": "a@b.c"}});
    let seed: Value = serde_json::from_str(&token_seed(&answer).unwrap()).unwrap();
    assert_eq!(
        seed,
        json!({"access_token": "t", "expires_in": 600, "team": "team_a",
               "api_origin": "https://cmux.example"})
    );
    assert_eq!(token_seed(&json!({"access_token": " "})), None);
    assert_eq!(token_seed(&json!({"error": "not_signed_in"})), None);
    assert!(DROPPED_ENV.contains(&"CMUX_CLOUD_V2_TOKEN_SEED"));
}

#[test]
fn a_pinned_move_keeps_its_scope_when_the_app_link_moves_before_discovery() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let link = root.join("app.sock");
    let first = root.join("original.sock");
    let second = root.join("other.sock");
    let _a = std::os::unix::net::UnixListener::bind(&first).unwrap();
    let _b = std::os::unix::net::UnixListener::bind(&second).unwrap();
    std::os::unix::fs::symlink(&first, &link).unwrap();
    let source =
        move_source(&GlobalArgs { app_socket: Some(link.clone()), ..Default::default() }).unwrap();
    std::fs::remove_file(&link).unwrap();
    std::os::unix::fs::symlink(&second, &link).unwrap();
    assert_eq!(source.args.app_socket.as_ref().unwrap(), &first.canonicalize().unwrap());
    assert!(source.owns(&link));
    assert!(source.owns(&first));
    assert!(!source.owns(&second));
}

#[test]
fn a_daemon_probe_cannot_redirect_a_pinned_move_or_vm_to_an_unrelated_app() {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::{UnixListener, UnixStream};
    for matches in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let link = root.join("control");
        let control = root.join("selected");
        let other = root.join("other");
        let daemon = root.join("daemon");
        let _listener = UnixListener::bind(&daemon).unwrap();
        let _app = UnixListener::bind(&control).unwrap();
        let next = UnixListener::bind(&other).unwrap();
        std::os::unix::fs::symlink(&control, &link).unwrap();
        let reported = if matches { daemon.clone() } else { root.join("daemon-b") };
        std::thread::spawn(move || {
            // Only the app's identity query is allowed before this check.
            for stream in next.incoming().take(2).flatten() {
                let mut input = BufReader::new(stream);
                let mut line = String::new();
                if input.read_line(&mut line).unwrap() == 0 {
                    continue;
                }
                let request: Value = serde_json::from_str(&line).unwrap();
                assert_eq!(request["method"], "agent.acpmux");
                assert_eq!(request["params"]["include_daemon"], true);
                let answer =
                    json!({"id":request["id"],"ok":true,"result":{"daemon_socket_path":reported}});
                writeln!(input.get_mut(), "{answer}").unwrap();
            }
        });
        let args = GlobalArgs { socket: Some(daemon.clone()), ..Default::default() };
        let selected = move_source_using(&args, |pinned| {
            // A daemon's negative system.ping leads connect_command to
            // the live control link, which can have just been replaced.
            assert_eq!(pinned.socket.as_deref(), Some(daemon.as_path()));
            std::fs::remove_file(&link).unwrap();
            std::os::unix::fs::symlink(&other, &link).unwrap();
            Ok(UnixStream::connect(&link).unwrap())
        });
        if matches {
            assert_eq!(selected.unwrap().args.app_socket.as_ref(), Some(&other));
        } else {
            assert_eq!(selected.err().unwrap()["code"], "socket.mismatched_daemon");
        }
    }
}

#[test]
fn an_explicit_app_control_socket_wins_over_a_session_default() {
    use std::os::unix::net::{UnixListener, UnixStream};
    let dir = tempfile::tempdir().unwrap();
    let control = dir.path().canonicalize().unwrap().join("control");
    let listener = UnixListener::bind(&control).unwrap();
    let args = GlobalArgs {
        session: Some("session-default".into()),
        socket: Some(control.clone()),
        ..Default::default()
    };
    let selected = move_source_using(&args, |pinned| {
        assert_eq!(pinned.socket.as_ref(), Some(&control));
        let stream = UnixStream::connect(&control).unwrap();
        drop(listener);
        Ok(stream)
    })
    .unwrap();
    assert_eq!(selected.args.app_socket, Some(control));
    assert!(selected.args.session.is_none());
    assert!(selected.args.socket.is_none());
}

#[cfg(target_os = "macos")]
#[test]
fn a_selected_socket_under_tmp_stays_connectable_after_verification() {
    use std::os::unix::net::{UnixListener, UnixStream};
    let dir = tempfile::Builder::new().prefix("chief").tempdir_in("/tmp").unwrap();
    let path = dir.path().join("a".repeat(99 - dir.path().as_os_str().len()));
    let _listener = UnixListener::bind(&path).unwrap();
    assert_eq!(path.as_os_str().len(), 100);
    let canonical = path.canonicalize().unwrap();
    assert!(canonical.as_os_str().len() >= 104);
    let _socket = UnixStream::connect(connection_path(canonical)).unwrap();
}
