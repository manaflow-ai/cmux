//! Window keys on `catch-up` (paging design 3.6, WS-PAGE-24): the gate, the request, [`decide`]
//! on every outcome, and the recorded reply of a hostd from before `catch-up-window-v1`.

use serde_json::{Value, json};

use super::*;

const MAC: &str = "mac-1";
const S1: &str = "00000000-0000-7000-8000-000000000001";

fn window() -> Value {
    json!({"limit": 40, "count": 0, "prefix": [], "rows": []})
}

fn host(with_window: bool) -> Vec<String> {
    let mut capabilities = vec!["removal-v1".to_string(), "api-describe-v1".to_string()];
    if with_window {
        capabilities.push(WINDOW_CAPABILITY.to_string());
    }
    capabilities
}

/// The ask a foreground round makes: the chat on screen, the window when the gate allows it.
fn ask(gate: &WindowGate, host_capabilities: &[String]) -> Ask {
    let mut ask = Ask::new(Wake::Foreground { chat: Some(S1.into()), terminal: None });
    ask.chats = vec![(S1.into(), Some(0))];
    ask.window = Some(window());
    ask.window_keys = gate.sends_keys(host_capabilities);
    ask
}

fn closed<'a>(code: &'a str, reason: &'a str) -> Outcome<'a> {
    Outcome::Closed { code, reason }
}

// WS-PAGE-24 (a): no window keys to a hostd without `catch-up-window-v1`.
#[test]
fn window_keys_go_only_to_a_hostd_that_lists_the_capability() {
    let gate = WindowGate::default();
    let old = request(&Cursors::default(), &ask(&gate, &host(false)));
    assert!(!carries_window_keys(&old));
    assert_eq!(old["workspaces"], json!({"known": {}}), "today's request, byte for byte");
    let new = request(&Cursors::default(), &ask(&gate, &host(true)));
    assert!(carries_window_keys(&new));
    // `known` and `limit` beside the window (3.6): a hop that drops `window` answers a page.
    assert_eq!(new["workspaces"], json!({"known": {}, "limit": WINDOW_LIMIT, "window": window()}));
    // A window that is not an object is never sent.
    let mut odd = ask(&gate, &host(true));
    odd.window = Some(json!([1, 2]));
    assert_eq!(request(&Cursors::default(), &odd)["workspaces"], json!({"known": {}}));
}

#[test]
fn a_refused_mac_gets_no_window_keys_until_its_capabilities_are_read_again() {
    let mut gate = WindowGate { refused: true, refusals: 1 };
    assert!(!gate.sends_keys(&host(true)));
    assert!(!carries_window_keys(&request(&Cursors::default(), &ask(&gate, &host(true)))));
    gate.capabilities_read();
    assert!(gate.sends_keys(&host(true)));
    assert_eq!(gate.refusals, 1, "the count is telemetry: it stays");
    assert!(!gate.sends_keys(&host(false)), "read again without the capability: still none");
}

#[test]
fn a_bad_request_for_a_request_with_window_keys_asks_again_once_without_them() {
    let mut gate = WindowGate::default();
    let first = request(&Cursors::default(), &ask(&gate, &host(true)));
    let next =
        decide(&mut gate, MAC, &first, closed(BAD_REQUEST, "workspaces.window is not understood"));
    assert_eq!(
        next,
        Next::RetryWithoutWindowKeys {
            log: "catch-up: mac-1 refused the window keys (workspaces.window is not understood); asking again without them".into(),
            refusals: 1,
        }
    );
    assert!(gate.refused, "the Mac is marked catchUpWindowRefused");
    // The retry is built from the same ask: no window keys, the chats as before.
    let retry = request(&Cursors::default(), &ask(&gate, &host(true)));
    assert!(!carries_window_keys(&retry));
    assert_eq!(retry["chats"], first["chats"], "chat pages ride the retry");
    // A retry that is refused again takes today's error path: never a second retry.
    let again =
        decide(&mut gate, MAC, &retry, closed(BAD_REQUEST, "workspaces.window is not understood"));
    assert_eq!(
        again,
        Next::Fail {
            code: BAD_REQUEST.into(),
            reason: "workspaces.window is not understood".into()
        }
    );
    assert_eq!(gate.refusals, 1);
}

#[test]
fn an_error_frame_counts_as_the_refusal_it_names() {
    let mut gate = WindowGate::default();
    let first = request(&Cursors::default(), &ask(&gate, &host(true)));
    let line = br#"{"ok":false,"error_code":"bad_request","error":"workspaces.window is not understood","id":null}"#;
    let Next::RetryWithoutWindowKeys { log, .. } =
        decide(&mut gate, MAC, &first, Outcome::Reply(line))
    else {
        panic!("an error line with bad_request is a refusal")
    };
    assert!(log.contains("(workspaces.window is not understood)"), "{log}");
    let mut gate = WindowGate::default();
    let rpc = br#"{"error":{"code":"bad_request","message":"no"}}"#;
    assert!(matches!(
        decide(&mut gate, MAC, &first, Outcome::Reply(rpc)),
        Next::RetryWithoutWindowKeys { .. }
    ));
    // An error frame with another code fails as today; a reply (`v`) applies even with `error` in it.
    let mut gate = WindowGate::default();
    let other = br#"{"ok":false,"error_code":"forbidden","error":"no"}"#;
    assert_eq!(
        decide(&mut gate, MAC, &first, Outcome::Reply(other)),
        Next::Fail { code: "forbidden".into(), reason: "no".into() }
    );
    let reply = br#"{"v":1,"error":"not an error frame","chats":[],"cut":[]}"#;
    assert_eq!(decide(&mut gate, MAC, &first, Outcome::Reply(reply)), Next::Apply);
    assert!(!gate.refused);
}

#[test]
fn a_bad_request_without_window_keys_and_every_other_close_keep_todays_paths() {
    let mut gate = WindowGate::default();
    let today = request(&Cursors::default(), &ask(&gate, &host(false)));
    assert_eq!(
        decide(&mut gate, MAC, &today, closed(BAD_REQUEST, "chatList.cursor is not understood")),
        Next::Fail { code: BAD_REQUEST.into(), reason: "chatList.cursor is not understood".into() }
    );
    let with_keys = request(&Cursors::default(), &ask(&gate, &host(true)));
    // `unknown_service` lists as today, window keys or not, and marks nothing.
    for args in [&today, &with_keys] {
        assert_eq!(
            decide(&mut gate, MAC, args, closed(UNKNOWN_SERVICE, "no service catch-up")),
            Next::ListAsToday
        );
    }
    for code in ["timeout", "closed", "forbidden", "eof", ""] {
        assert!(
            matches!(decide(&mut gate, MAC, &with_keys, closed(code, "x")), Next::Fail { .. }),
            "{code}"
        );
    }
    assert!(!gate.refused);
    assert_eq!(gate.refusals, 0);
    // A refusal with no reason names its code.
    let Next::RetryWithoutWindowKeys { log, .. } =
        decide(&mut gate, MAC, &with_keys, closed(BAD_REQUEST, ""))
    else {
        panic!("a bad_request with window keys is retried")
    };
    assert_eq!(
        log,
        "catch-up: mac-1 refused the window keys (bad_request); asking again without them"
    );
}

#[test]
fn a_reply_names_the_workspace_keys_hostd_forwarded() {
    let answer = read(
        br#"{"v":1,"workspaces":{"unchanged":true},"workspace_keys":["known","limit","window"]}"#,
    )
    .unwrap();
    assert_eq!(answer.workspace_keys, Some(vec!["known".into(), "limit".into(), "window".into()]));
    assert_eq!(read(br#"{"v":1}"#).unwrap().workspace_keys, None, "an older hostd does not say");
}

/// WS-PAGE-24 (b): the recorded answer of the base commit's hostd (`recorded_from.commit`) to the
/// request a new phone makes with window keys, and to the same request without them. The phone
/// asks with the keys, is refused, logs once, asks again at once without them, applies that reply
/// with its chat pages, and never asks a third time.
#[test]
fn the_base_hostds_recorded_refusal_is_asked_again_once_without_the_keys() {
    let fixture: Value =
        serde_json::from_str(include_str!("fixtures/old-hostd-catch-up-window.json")).unwrap();
    let commit = fixture["recorded_from"]["commit"].as_str().unwrap();
    assert_eq!(commit.len(), 40, "the fixture names the commit it was recorded from");
    let exchanges = fixture["exchanges"].as_array().unwrap();
    let mut gate = WindowGate::default();
    let mut logs = Vec::new();
    let mut sent = Vec::new();
    let mut applied = None;
    // At most two attempts, as the app runs a round.
    for attempt in 0..2 {
        let args = request(&Cursors::default(), &ask(&gate, &host(true)));
        // Each request the phone sends is one the old hostd was recorded answering.
        let recorded =
            exchanges.get(attempt).unwrap_or_else(|| panic!("no recording for attempt {attempt}"));
        assert_eq!(args, recorded["request"], "attempt {attempt} sent what the fixture recorded");
        sent.push(args.clone());
        let frames = recorded["frames"].as_array().unwrap();
        let outcome = match frames.last().and_then(Value::as_str) {
            Some(frame) => Outcome::Reply(frame.as_bytes()),
            None => Outcome::Closed {
                code: recorded["close"]["code"].as_str().unwrap(),
                reason: recorded["close"]["reason"].as_str().unwrap(),
            },
        };
        match decide(&mut gate, MAC, &args, outcome) {
            Next::RetryWithoutWindowKeys { log, .. } => logs.push(log),
            Next::Apply => {
                let Outcome::Reply(bytes) = outcome else { unreachable!() };
                applied = Some(read(bytes).unwrap());
                break;
            }
            other => panic!("attempt {attempt}: {other:?}"),
        }
    }
    assert_eq!(sent.len(), 2, "asked twice: with the keys, then without");
    assert!(carries_window_keys(&sent[0]) && !carries_window_keys(&sent[1]));
    assert_eq!(
        logs,
        [
            "catch-up: mac-1 refused the window keys (workspaces.window is not understood); asking again without them"
        ]
    );
    assert_eq!(gate, WindowGate { refused: true, refusals: 1 });
    let answer = applied.expect("the retry's reply applied");
    assert_eq!(answer.chats.len(), 1, "the chat pages came in the retry");
    assert_eq!(answer.chats[0].session_id, S1);
    assert_eq!(answer.chats[0].through_seq, Some(12));
    assert!(matches!(answer.workspaces, Some(Workspaces::Tree(_))));
    assert_eq!(answer.workspace_keys, None, "the base hostd does not name its keys");
    // Never a third ask: the Mac stays refused, so the next round carries no keys and a refusal
    // of it takes today's error path.
    let next = request(&Cursors::default(), &ask(&gate, &host(true)));
    assert!(!carries_window_keys(&next));
    let first = &exchanges[0]["close"];
    let outcome = closed(first["code"].as_str().unwrap(), first["reason"].as_str().unwrap());
    assert!(matches!(decide(&mut gate, MAC, &next, outcome), Next::Fail { .. }));
}
