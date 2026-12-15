use std::sync::{Arc, Mutex};

use serde_json::json;

use super::*;
use crate::side_completion::SideCompletion;

/// Runs `body` with hostd's log written to a buffer; the lines it wrote.
pub(crate) fn captured(body: impl FnOnce()) -> String {
    #[derive(Clone, Default)]
    struct Buffer(Arc<Mutex<Vec<u8>>>);
    impl std::io::Write for Buffer {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(bytes);
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let buffer = Buffer::default();
    let writer = buffer.clone();
    let subscriber = tracing_subscriber::fmt()
        .with_ansi(false)
        .with_max_level(tracing::Level::INFO)
        .with_writer(move || writer.clone())
        .finish();
    tracing::subscriber::with_default(subscriber, body);
    String::from_utf8(buffer.0.lock().unwrap().clone()).unwrap()
}

#[test]
fn a_host_refusal_names_the_command_the_code_and_the_reason() {
    let request = br#"{"id":"m3","cmd":"create-workspace","name":"web","cwd":"/etc"}"#;
    let answer = crate::policy::error_line(
        Some(&json!("m3")),
        "forbidden",
        "create-workspace does not take cwd from a phone",
    );
    let record = refused(request, answer.as_bytes());
    assert_eq!(record.outcome, Outcome::RefusedByHost);
    assert_eq!(record.cmd, "create-workspace");
    assert_eq!(record.code, "forbidden");
    assert_eq!(record.reason, "create-workspace does not take cwd from a phone");
}

#[test]
fn a_full_queue_and_a_v2_refusal_read_the_same_way() {
    // hostd's queue of a v12 line and of a cmux.protocol/2 line (side_busy's two shapes).
    let v12 = refused(
        br#"{"id":"m4","cmd":"new-conversation-tab","workspace":1}"#,
        crate::policy::error_line(Some(&json!("m4")), "busy", "too many pending side requests").as_bytes(),
    );
    assert_eq!((v12.cmd.as_str(), v12.code.as_str()), ("new-conversation-tab", "busy"));
    let v2 = refused(
        br#"{"protocol":"cmux.protocol/2","id":"r1","operation":"workspace.create"}"#,
        br#"{"id":"r1","ok":false,"error":{"code":"busy","message":"too many pending side requests"}}"#,
    );
    assert_eq!(v2.cmd, "workspace.create");
    assert_eq!(v2.reason, "too many pending side requests");
}

#[test]
fn the_daemons_refusal_of_a_creation_is_recorded_and_other_replies_are_not() {
    let locked = json!({"id":"m5","ok":false,"error":"database is locked"});
    let record = daemon_refusal("create-workspace", &locked).expect("a refused create is recorded");
    assert_eq!(record.outcome, Outcome::RefusedByDaemon);
    assert_eq!(record.code, "error");
    assert_eq!(record.reason, "database is locked");
    let coded =
        json!({"id":"m6","ok":false,"error":"workspace key already exists: k","error_code":"conflict"});
    assert_eq!(daemon_refusal("create-workspace", &coded).unwrap().code, "conflict");
    // A success, and a refusal of a read, are not creation failures.
    assert!(daemon_refusal("create-workspace", &json!({"id":"m7","ok":true,"data":{}})).is_none());
    assert!(daemon_refusal("list-workspaces", &locked).is_none());
}

#[test]
fn an_unanswered_creation_is_recorded_and_a_read_is_not() {
    let lost = unanswered("create-workspace", Outcome::ChannelEnded).unwrap();
    assert_eq!(lost.code, "channel_ended");
    assert_eq!(unanswered("new-conversation-tab", Outcome::NoAnswer).unwrap().code, "no_answer");
    assert!(unanswered("select-tab", Outcome::NoAnswer).is_none());
}

#[test]
fn a_reason_is_one_bounded_line() {
    let long = "x".repeat(1000) + "\nsecond line";
    let record = refused(
        br#"{"cmd":"create-workspace"}"#,
        crate::policy::error_line(None, "forbidden", &long).as_bytes(),
    );
    assert!(!record.reason.contains('\n'));
    assert!(record.reason.chars().count() <= MAX_REASON + 1);
}

#[test]
fn a_reason_carries_no_control_characters_into_the_log() {
    // A reason is written with Display (tracing's `%`): an escape or a tab would reach the log raw.
    let record = refused(
        br#"{"cmd":"create-workspace"}"#,
        crate::policy::error_line(None, "forbidden", "bad\u{1b}[31mred\tand\u{7}bell").as_bytes(),
    );
    assert!(!record.reason.chars().any(char::is_control), "{:?}", record.reason);
    assert!(record.reason.contains("bad [31mred and bell"));
}

#[test]
fn every_refusal_hostd_answers_is_written_to_its_log() {
    let request = br#"{"id":"m3","cmd":"create-workspace","name":"secret-project","cwd":"/etc"}"#;
    let answer = crate::policy::error_line(
        Some(&json!("m3")),
        "forbidden",
        "create-workspace does not take cwd from a phone",
    );
    let log = captured(|| log_refused(request, answer.as_bytes()));
    assert!(log.contains("phone request refused"), "{log}");
    assert!(log.contains("cmd=create-workspace"), "{log}");
    assert!(log.contains("code=forbidden"), "{log}");
    assert!(log.contains("does not take cwd"), "{log}");
    // Only the command, code and reason: never the request's own fields.
    assert!(!log.contains("secret-project"), "{log}");
}

#[test]
fn the_daemons_refusal_of_a_create_reaches_the_log_through_the_splice() {
    let completion = SideCompletion::default();
    let log = captured(|| {
        let (_, _wait) = completion
            .prepare(br#"{"id":"m9","cmd":"create-workspace","name":"web","key":"k"}"#.to_vec(), None)
            .unwrap();
        completion.answer(br#"{"id":"m9","ok":false,"error":"database is locked"}"#.to_vec());
    });
    assert!(log.contains("phone creation refused by the daemon"), "{log}");
    assert!(log.contains("cmd=create-workspace"), "{log}");
    assert!(log.contains("database is locked"), "{log}");
}

#[test]
fn a_create_still_in_flight_when_its_channel_ends_is_logged_once() {
    let completion = Arc::new(SideCompletion::default());
    let log = captured(|| {
        let scope = completion.scope();
        let (_, _wait) = completion
            .prepare(br#"{"id":"m10","cmd":"create-workspace","name":"web"}"#.to_vec(), None)
            .unwrap();
        drop(scope);
    });
    assert_eq!(log.matches("in flight when its channel ended").count(), 1, "{log}");
    assert!(log.contains("cmd=create-workspace"), "{log}");
}

#[test]
fn a_create_whose_wait_ran_out_is_logged_as_unanswered_not_twice() {
    let completion = Arc::new(SideCompletion::default());
    let log = captured(|| {
        let scope = completion.scope();
        let (_, _wait) = completion
            .prepare(br#"{"id":"m11","cmd":"new-conversation-tab","workspace":3}"#.to_vec(), None)
            .unwrap();
        completion.expired();
        drop(scope);
    });
    assert_eq!(log.matches("phone creation unanswered").count(), 1, "{log}");
    assert!(!log.contains("channel ended"), "{log}");
}

#[test]
fn an_answered_or_read_request_logs_nothing() {
    let completion = Arc::new(SideCompletion::default());
    let log = captured(|| {
        let scope = completion.scope();
        let (_, _wait) = completion
            .prepare(br#"{"id":"m12","cmd":"create-workspace","name":"web"}"#.to_vec(), None)
            .unwrap();
        completion.answer(br#"{"id":"m12","ok":true,"data":{"workspace":4,"key":"k"}}"#.to_vec());
        let (_, _wait) =
            completion.prepare(br#"{"id":"m13","cmd":"list-workspaces"}"#.to_vec(), None).unwrap();
        drop(scope);
    });
    assert!(log.is_empty(), "{log}");
}
