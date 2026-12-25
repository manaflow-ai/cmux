use std::io::{Read as _, Write as _};
use std::net::TcpListener;
use std::sync::{Arc, Mutex};

use serde_json::{Map, Value, json};
use zeroize::Zeroizing;

use crate::{Auth, Failure, Request, perform_with_diagnostics};

const MOUNT: &str = "/v1/cloud/v2/v1/cloud-v3/gui/api/vm";

/// A stand-in API that answers every request the same way, and the requests' heads it got.
fn api(status: u16, backend: Option<&str>, body: &Value) -> (String, Arc<Mutex<Vec<String>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let seen = Arc::new(Mutex::new(Vec::new()));
    let named =
        backend.map_or(String::new(), |b| format!("X-Cmux-Resolved-Cloud-Backend: {b}\r\n"));
    let body = body.to_string();
    let answer = format!(
        "HTTP/1.1 {status} X\r\n{named}Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let heads = Arc::clone(&seen);
    std::thread::spawn(move || {
        for mut stream in listener.incoming().flatten() {
            let (mut head, mut byte) = (Vec::new(), [0_u8; 1]);
            while !head.ends_with(b"\r\n\r\n") && stream.read(&mut byte).unwrap_or(0) == 1 {
                head.push(byte[0]);
            }
            let text = String::from_utf8_lossy(&head).to_ascii_lowercase();
            let length =
                text.split("content-length: ").nth(1).and_then(|rest| rest.split('\r').next());
            let mut body = vec![0; length.map_or(0, |n| n.parse().unwrap())];
            stream.read_exact(&mut body).unwrap();
            head.extend(body);
            heads.lock().unwrap().push(String::from_utf8_lossy(&head).into_owned());
            let _ = stream.write_all(answer.as_bytes());
        }
    });
    (origin, seen)
}

fn ask(origin: &str, auth: Auth, chosen: Option<&str>, args: Value) -> Result<Value, Failure> {
    call("machine.personal_read", origin, auth, chosen, args)
}

fn change(origin: &str, args: Value) -> Result<Value, Failure> {
    call("machine.personal_change", origin, Auth::Owner, Some("v3"), args)
}

fn call(
    name: &str,
    origin: &str,
    auth: Auth,
    chosen: Option<&str>,
    args: Value,
) -> Result<Value, Failure> {
    let args: Map<String, Value> = args.as_object().unwrap().clone();
    let request = Request {
        call: name.into(),
        api: origin.into(),
        auth,
        credential: "person-token".into(),
        refresh: None,
        team: Some("team_1".into()),
        app_version: None,
        local_only: false,
        cloud_backend: chosen.map(str::to_owned),
        args,
    };
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    rt.block_on(perform_with_diagnostics(&request, Zeroizing::new(vec![]))).0
}

#[test]
fn the_list_is_asked_as_the_person_and_answers_their_v3_machines() {
    let vm = json!({"id": "m-1", "name": "one", "status": "running", "provider": "v3"});
    let limits = json!({"planId": "pro", "maxActiveVms": 5});
    let body = json!({"vms": [vm], "limits": limits, "backend": "v3"});
    let (origin, seen) = api(200, Some("v3"), &body);
    let list = ask(&origin, Auth::Owner, Some("v3"), json!({"action": "list"})).unwrap();
    assert_eq!(list, json!({"backend": "v3", "machines": [vm], "limits": limits}));
    let seen = seen.lock().unwrap();
    assert_eq!(seen.len(), 1);
    let head = seen[0].to_ascii_lowercase();
    assert!(head.starts_with(&format!("get {MOUNT} ")), "{head}");
    assert!(head.contains("authorization: bearer person-token\r\n"), "{head}");
    assert!(head.contains("x-cmux-team: team_1\r\n"), "{head}");
}

#[test]
fn a_status_names_its_machine() {
    let vm = json!({"id": "m-1", "status": "paused", "provider": "v3"});
    let (origin, seen) = api(200, Some("v3"), &vm);
    let args = json!({"action": "status", "id": "m-1"});
    let one = ask(&origin, Auth::Owner, None, args).unwrap();
    assert_eq!(one, json!({"backend": "v3", "machine": vm}));
    assert!(seen.lock().unwrap()[0].starts_with(&format!("GET {MOUNT}/m-1 ")));
}

/// Another backend's list must never pass for v3's.
#[test]
fn an_answer_that_does_not_name_v3_is_not_given_on() {
    let body = json!({"vms": [], "limits": {}, "backend": "v3"});
    for named in [None, Some("v1")] {
        let (origin, _) = api(200, named, &body);
        let answer = ask(&origin, Auth::Owner, Some("v3"), json!({"action": "list"}));
        assert!(matches!(answer, Err(Failure::Decoding(_))), "{named:?}: {answer:?}");
    }
}

/// The API's own words and code reach the person.
#[test]
fn a_refusal_keeps_its_code_and_words() {
    for (status, code) in [(404, "cloud_v3.cohort_v1_fallback"), (503, "cloud_v3.host_unreachable")]
    {
        let (origin, seen) = api(status, None, &json!({"error": "In words.", "code": code}));
        let answer = ask(&origin, Auth::Owner, Some("v3"), json!({"action": "list"}));
        let Err(Failure::Http { status: got, code: Some(said), message: Some(words), .. }) = answer
        else {
            panic!("{answer:?}")
        };
        assert_eq!((got, said.as_str(), words.as_str()), (status, code, "In words."));
        assert_eq!(seen.lock().unwrap().len(), 1, "asked once, and nobody else");
    }
}

#[test]
fn a_wrong_id_action_or_credential_sends_nothing() {
    let (origin, seen) = api(200, Some("v3"), &json!({}));
    let long = "a".repeat(65);
    for id in ["", "..", "a/b", "a..b", "-a", "a b", "a?b", long.as_str()] {
        let args = json!({"action": "status", "id": id});
        assert!(ask(&origin, Auth::Owner, None, args).is_err(), "{id:?}");
    }
    assert!(ask(&origin, Auth::Owner, None, json!({"action": "status"})).is_err());
    assert!(ask(&origin, Auth::Owner, None, json!({"action": "delete", "id": "m-1"})).is_err());
    assert!(ask(&origin, Auth::Stack, None, json!({"action": "list"})).is_err());
    assert!(seen.lock().unwrap().is_empty());
}

/// Method, path and body of the one request the stand-in got.
fn one_request(seen: &Mutex<Vec<String>>) -> (String, Value) {
    let seen = seen.lock().unwrap();
    assert_eq!(seen.len(), 1, "{seen:?}");
    let (head, body) = seen[0].split_once("\r\n\r\n").unwrap();
    let line = head.lines().next().unwrap().trim_end_matches(" HTTP/1.1").to_owned();
    (line, serde_json::from_str(body).unwrap_or(Value::Null))
}

#[test]
fn a_new_machine_is_asked_for_with_only_what_was_given() {
    let vm = json!({"id": "m-1", "name": "one", "status": "running", "provider": "v3"});
    let (origin, seen) = api(201, Some("v3"), &vm);
    let args = json!({"action": "create", "name": "one", "vcpus": 1, "other": true});
    assert_eq!(change(&origin, args).unwrap(), json!({"backend": "v3", "machine": vm}));
    let sent = one_request(&seen);
    assert_eq!(sent, (format!("POST {MOUNT}"), json!({"name": "one", "vcpus": 1})));
}

#[test]
fn a_machine_is_started_stopped_paused_and_resumed_by_its_id() {
    for action in ["start", "stop", "pause", "resume"] {
        let vm = json!({"id": "m-1", "status": "running", "action": action, "provider": "v3"});
        let (origin, seen) = api(200, Some("v3"), &vm);
        let answer = change(&origin, json!({"action": action, "id": "m-1"})).unwrap();
        assert_eq!(answer, json!({"backend": "v3", "machine": vm}));
        assert_eq!(one_request(&seen).0, format!("POST {MOUNT}/m-1/{action}"));
    }
}

/// A new machine may exist though its answer was lost, cannot be read or names no v3: the failure
/// says to look first, so that nobody makes a second one. A refusal, and a request that never
/// arrived, say nothing of the kind.
#[test]
fn a_change_without_a_clear_answer_says_it_may_have_happened() {
    let unclear = |origin: &str, args: Value| {
        change(origin, args).unwrap_err().to_string().contains("may have")
    };
    let create = || json!({"action": "create", "name": "one"});
    let vm = json!({"id": "m-1", "status": "running"});
    for (status, backend, body) in [
        (201, Some("v1"), vm.clone()),
        (201, None, vm.clone()),
        (201, Some("v3"), json!({"name": "one"})),
        (502, None, json!("bad gateway")),
    ] {
        let (origin, _) = api(status, backend, &body);
        let said = change(&origin, create()).unwrap_err().to_string();
        assert!(said.contains("look at the list of machines before you try again"), "{said}");
    }
    let (origin, _) = api(200, None, &json!({}));
    assert!(unclear(&origin, json!({"action": "delete", "id": "m-1"})));
    let said = change(&origin, json!({"action": "exec", "id": "m-1", "command": "true"}));
    assert!(said.unwrap_err().to_string().contains("The command may have run"));
    let read = ask(&origin, Auth::Owner, Some("v3"), json!({"action": "list"})).unwrap_err();
    assert!(!read.to_string().contains("may have"), "{read}");

    // The connection is taken, read, and closed without an answer.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let lost = format!("http://{}", listener.local_addr().unwrap());
    let server = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let _ = stream.read(&mut [0_u8; 4096]).unwrap();
    });
    assert!(unclear(&lost, create()));
    server.join().unwrap();
    // Nobody listens there any more: nothing arrived.
    assert!(!unclear(&lost, create()));

    let refusal = json!({"error": "no", "code": "cloud_v3.host_unreachable"});
    let (origin, _) = api(503, Some("v3"), &refusal);
    assert!(!unclear(&origin, create()));
    assert!(!unclear(&origin, json!({"action": "delete", "id": ".."})));
}

/// v3 serves a stop as a pause. The answer says so, or the next list would contradict it.
#[test]
fn a_stop_that_paused_the_machine_says_so() {
    for (action, status, told) in
        [("stop", "paused", true), ("stop", "stopped", false), ("pause", "paused", false)]
    {
        let vm = json!({"id": "m-1", "status": status, "provider": "v3"});
        let (origin, _) = api(200, Some("v3"), &vm);
        let answer = change(&origin, json!({"action": action, "id": "m-1"})).unwrap();
        assert_eq!(answer["machine"], vm);
        let message = answer.get("message").and_then(Value::as_str);
        assert_eq!(message.is_some(), told, "{action} {status}: {answer}");
        assert!(message.is_none_or(|said| said.contains("paused, not stopped")), "{answer}");
    }
}

/// A delete is told as done only when the API says so.
#[test]
fn a_delete_names_the_machine_that_is_gone() {
    let args = json!({"action": "delete", "id": "m-1"});
    let (origin, seen) = api(200, Some("v3"), &json!({"ok": true, "deleted": true, "id": "m-1"}));
    assert_eq!(change(&origin, args.clone()).unwrap(), json!({"backend": "v3", "deleted": "m-1"}));
    assert_eq!(one_request(&seen).0, format!("DELETE {MOUNT}/m-1"));
    let (origin, _) = api(200, Some("v3"), &json!({"ok": true}));
    assert!(matches!(change(&origin, args), Err(Failure::Decoding(_))));
}

/// A command that ends with an error is an answer, not a failure of the call.
#[test]
fn a_command_answers_its_exit_code_and_output() {
    let said = json!({"exitCode": 3, "stdout": "", "stderr": "no\n"});
    let (origin, seen) = api(200, Some("v3"), &said);
    let args = json!({"action": "exec", "id": "m-1", "command": "echo no >&2; exit 3"});
    let answer = change(&origin, args).unwrap();
    let want = json!({"backend": "v3", "exitCode": 3, "stdout": "", "stderr": "no\n"});
    assert_eq!(answer, want);
    let body = json!({"command": "echo no >&2; exit 3", "timeoutMs": 30_000});
    assert_eq!(one_request(&seen), (format!("POST {MOUNT}/m-1/exec"), body));
}

#[test]
fn a_change_that_is_not_one_sends_nothing() {
    let (origin, seen) = api(200, Some("v3"), &json!({}));
    for args in [
        json!({"id": "m-1"}),
        json!({"action": "list"}),
        json!({"action": "delete"}),
        json!({"action": "delete", "id": ".."}),
        json!({"action": "stop", "id": "a/b"}),
        json!({"action": "exec", "id": "m-1"}),
        json!({"action": "exec", "id": "m-1", "command": "true", "timeoutMs": 99}),
        json!({"action": "exec", "id": "m-1", "command": "true", "timeoutMs": 300_001}),
        json!({"action": "exec", "id": "m-1", "command": "true", "timeoutMs": "5"}),
    ] {
        assert!(change(&origin, args.clone()).is_err(), "{args}");
    }
    assert!(seen.lock().unwrap().is_empty());
}

/// Another backend must never be the one that made, changed or deleted a machine unnoticed.
#[test]
fn a_change_answered_by_another_backend_is_a_failure() {
    for (args, body) in [
        (json!({"action": "create"}), json!({"id": "m-1"})),
        (json!({"action": "stop", "id": "m-1"}), json!({"id": "m-1"})),
        (json!({"action": "delete", "id": "m-1"}), json!({"deleted": true})),
    ] {
        let (origin, _) = api(200, Some("v1"), &body);
        assert!(matches!(change(&origin, args.clone()), Err(Failure::Decoding(_))), "{args}");
    }
}
