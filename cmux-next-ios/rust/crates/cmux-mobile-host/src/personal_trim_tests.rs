use super::*;
use serde_json::json;

fn line(v: Value) -> Vec<u8> {
    let mut out = serde_json::to_vec(&v).unwrap();
    out.push(b'\n');
    out
}

#[test]
fn drops_sessions_from_the_phones_list_personal_answer_only() {
    let trim = PersonalTrim::default();
    trim.observe_request(br#"{"id":7,"cmd":"list-personal"}"#);
    let answer = json!({"id":7,"ok":true,"data":{
        "sessions":[{"session_id":"s","capabilities":["a","b"]}],
        "workspaces":[{"session_id":"s","workspace_key":"k","index":0,"group":null}],
        "groups":[],"profiles":[],"pins":[]}});
    let out: Value = serde_json::from_slice(&trim.reply(line(answer.clone()))).unwrap();
    let mut want = answer;
    want["data"].as_object_mut().unwrap().remove("sessions");
    assert_eq!(out, want);
    // Answered once: the same id again (another request's answer) passes as it came.
    let again = line(json!({"id":7,"ok":true,"data":{"sessions":[]}}));
    assert_eq!(trim.reply(again.clone()), again);
}

#[test]
fn other_lines_pass_byte_for_byte() {
    let trim = PersonalTrim::default();
    trim.observe_request(br#"{"id":"a","cmd":"list-personal"}"#);
    let event = b"{\"event\":\"personal-changed\",\"sessions\":1}\n".to_vec();
    assert_eq!(trim.reply(event.clone()), event);
    let other = line(json!({"id":"b","ok":true,"data":{"sessions":[1]}}));
    assert_eq!(trim.reply(other.clone()), other);
    let workspaces = line(json!({"id":"a","ok":true,"data":{"workspaces":[]}}));
    assert_eq!(trim.reply(workspaces.clone()), workspaces);
}

#[test]
fn a_request_naming_list_personal_elsewhere_is_not_tracked() {
    let trim = PersonalTrim::default();
    trim.observe_request(br#"{"id":1,"cmd":"send","text":"list-personal"}"#);
    let answer = line(json!({"id":1,"ok":true,"data":{"sessions":[]}}));
    assert_eq!(trim.reply(answer.clone()), answer);
}
