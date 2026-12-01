use super::*;

const PARENT: &str = "6a5e1856-9698-45c6-9817-db6a54c37218";
const CHILD: &str = "d2f11c65-7424-4ffd-9dd0-1342b2efaaff";
const CALL: &str = "call_7172933609937302731";

/// The parent's `invoke_subagent` result step as agy 1.x stores it (trimmed from a real store):
/// protobuf bytes around the call's id and agy's JSON naming the child.
fn result_step() -> Vec<u8> {
    let mut step = b"\n\x18".to_vec();
    step.extend_from_slice(CALL.as_bytes());
    step.extend_from_slice(b"\x12\xe9\x0b\n\xba\x04Created At: 2026-11-30T16:07:08-08:00\nCreated the following subagent:\n{\n  \"conversationId\":  \"");
    step.extend_from_slice(CHILD.as_bytes());
    step.extend_from_slice(b"\",\n  \"logAbsoluteUri\":  \"file:///tmp/log\"\n}");
    step
}

fn store(dir: &Path, steps: &[Vec<u8>]) {
    let conn = rusqlite::Connection::open(dir.join(format!("{PARENT}.db"))).unwrap();
    conn.execute_batch("CREATE TABLE steps (idx integer PRIMARY KEY, step_payload blob)").unwrap();
    for (i, step) in steps.iter().enumerate() {
        conn.execute("INSERT INTO steps VALUES (?1, ?2)", rusqlite::params![i as i64, step])
            .unwrap();
    }
}

#[test]
fn the_child_of_an_invoke_subagent_call_is_read_from_the_parents_store() {
    let dir = tempfile::tempdir().unwrap();
    // Its call step names the call too, but no child; the result step names both.
    let mut call_step = b"\n\x18".to_vec();
    call_step.extend_from_slice(CALL.as_bytes());
    store(dir.path(), &[b"other step".to_vec(), call_step, result_step()]);
    assert_eq!(child_conversation(dir.path(), PARENT, CALL).as_deref(), Some(CHILD));
    assert_eq!(child_conversation(dir.path(), PARENT, "call_other"), None, "another call has none");
}

#[test]
fn no_store_or_no_conversation_id_names_no_child() {
    let dir = tempfile::tempdir().unwrap();
    assert_eq!(child_conversation(dir.path(), PARENT, CALL), None, "no store file");
    assert_eq!(
        child_conversation(dir.path(), "../etc/passwd", CALL),
        None,
        "not a conversation id"
    );
    let mut cut = b"\n\x18".to_vec();
    cut.extend_from_slice(CALL.as_bytes());
    cut.extend_from_slice(b"\"conversationId\":  \"d2f11c65-74");
    store(dir.path(), &[cut]);
    assert_eq!(child_conversation(dir.path(), PARENT, CALL), None, "a cut id is no id");
}

#[test]
fn conversation_ids_are_lowercase_uuids() {
    assert!(is_conversation_id(CHILD));
    assert!(!is_conversation_id("D2F11C65-7424-4FFD-9DD0-1342B2EFAAFF"));
    assert!(!is_conversation_id("d2f11c65-7424-4ffd-9dd0-1342b2efaaf"));
    assert!(!is_conversation_id("d2f11c65_7424-4ffd-9dd0-1342b2efaaff"));
}

/// A stand-in for `agy acp`: answers `initialize`, then replays a child's history for
/// `session/load` and answers it.
#[cfg(unix)]
fn fake_agy(dir: &Path) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let script = dir.join("agy");
    std::fs::write(
        &script,
        r#"#!/bin/sh
while IFS= read -r line; do
  case "$line" in
    *'"initialize"'*) echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"authMethods":[{"id":"gemini-api-key"}]}}' ;;
    *'"authenticate"'*) echo '{"jsonrpc":"2.0","id":2,"result":{}}' ; echo authed > "$(dirname "$0")/authed" ;;
    *'"session/load"'*)
      echo '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"c","update":{"sessionUpdate":"available_commands_update","availableCommands":[]}}}'
      echo '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"c","update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"List the folders"}}}}'
      echo '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"c","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"run_command","status":"completed","kind":"execute","title":"ls"}}}'
      echo '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"c","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"55 folders."}}}}'
      echo '{"jsonrpc":"2.0","id":3,"result":{"sessionId":"c"}}'
      ;;
  esac
done
"#,
    )
    .unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    script
}

#[cfg(unix)]
#[tokio::test]
async fn a_child_is_loaded_as_its_drawn_updates() {
    let dir = tempfile::tempdir().unwrap();
    let agy = fake_agy(dir.path());
    let updates = load_conversation(cmux_process::Command::new(&agy), |_| None, dir.path(), CHILD)
        .await
        .unwrap();
    let kinds: Vec<&str> = updates.iter().filter_map(|u| u["sessionUpdate"].as_str()).collect();
    assert_eq!(kinds, ["tool_call", "agent_message_chunk"], "commands and its prompt are left out");
    assert_eq!(updates[0]["toolCallId"], "call_1");
}

#[tokio::test]
async fn only_a_conversation_id_is_loaded() {
    let dir = tempfile::tempdir().unwrap();
    let command = cmux_process::Command::new("/bin/true");
    assert!(load_conversation(command, |_| None, dir.path(), "--help").await.is_err());
}

/// A launch on a key signs in (`authenticate`) before it loads, as the chat's own start does.
#[cfg(unix)]
#[tokio::test]
async fn a_launch_on_a_key_signs_in_before_it_loads() {
    let dir = tempfile::tempdir().unwrap();
    let agy = fake_agy(dir.path());
    let sign_in = |init: &Value| {
        crate::acp_key_auth::authenticate_params("antigravity", init, |_| Some("key".into()))
    };
    let updates = load_conversation(cmux_process::Command::new(&agy), sign_in, dir.path(), CHILD)
        .await
        .unwrap();
    assert_eq!(updates.len(), 2, "{updates:?}");
    assert!(dir.path().join("authed").exists(), "it signed in");
}

/// The call's id is matched whole, and only agy's own "Created the following subagent" line names
/// the child: a prompt quoting another conversation id names none.
#[test]
fn only_the_whole_calls_result_step_names_the_child() {
    let dir = tempfile::tempdir().unwrap();
    let mut longer = b"\n\x18".to_vec();
    longer.extend_from_slice(format!("{CALL}9").as_bytes());
    longer.extend_from_slice(b"Created the following subagent:\n{\"conversationId\": \"");
    longer.extend_from_slice(b"aaaaaaaa-7424-4ffd-9dd0-1342b2efaaff\"}");
    let mut quoted = b"\n\x18".to_vec();
    quoted.extend_from_slice(CALL.as_bytes());
    quoted.extend_from_slice(
        b" Prompt: reuse {\"conversationId\": \"bbbbbbbb-7424-4ffd-9dd0-1342b2efaaff\"}",
    );
    store(dir.path(), &[longer, quoted, result_step()]);
    assert_eq!(child_conversation(dir.path(), PARENT, CALL).as_deref(), Some(CHILD));
}
