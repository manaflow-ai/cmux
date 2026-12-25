//! `cmux chat --on cloud` in a bundled app: the real CLI, the signed-in stand-in app the move tests
//! use, and a stand-in for the bridge beside `cmux`.

use super::move_routing::fake_app;
use super::*;

/// Runs `cmux chat ARGS --json` beside a bridge that answers `says` and exits `code`; also the
/// words the bridge got, none when it was never run.
fn chat(says: &str, code: i32, args: &[&str]) -> (Output, Vec<String>) {
    let root = tempfile::tempdir().unwrap();
    let p = root.path();
    let app = p.join("app.sock");
    fake_app(&app, "owner");
    let exe = p.join("cmux");
    fs::copy(bin(), &exe).unwrap();
    fs::write(p.join("says"), says).unwrap();
    let bridge = p.join("cmux-cloud-v2-bridge");
    let script = format!(
        "#!/bin/sh\nhere=$(dirname \"$0\")\nprintf '%s\\n' \"$@\" > \"$here/words\"\ncat \"$here/says\"\nexit {code}\n"
    );
    fs::write(&bridge, script).unwrap();
    fs::set_permissions(&bridge, <fs::Permissions as PermissionsExt>::from_mode(0o700)).unwrap();
    let out = Command::new(&exe)
        .env("HOME", p)
        .env_remove("CMUX_TUI_SOCKET")
        .env_remove("CMUX_LAUNCH_CREDENTIAL")
        .env_remove("CMUX_AGENT_SESSION")
        .env_remove("CMUX_CHIEF_HOME")
        .env_remove("CMUX_CHIEF_OWNER_SOCKET")
        .arg("--app-socket")
        .arg(&app)
        .args(["--json", "chat"])
        .args(args)
        .output()
        .unwrap();
    let words = fs::read_to_string(p.join("words")).unwrap_or_default();
    (out, words.lines().map(str::to_owned).collect())
}

#[test]
fn a_cloud_chat_starts_on_the_bridge_and_answers_as_it_always_did() {
    let says = r#"{"session_id":"t_1","machine_id":"m_1","state":"idle","reply":"four","exit":0}"#;
    let (out, words) = chat(says, 0, &["--on", "cloud", "--wait", "--timeout", "90s", "2+2?"]);
    assert!(out.status.success(), "{out:?}");
    assert_eq!(words[..3], ["cloud", "start-chat", "--json"], "{words:?}");
    for word in ["--prompt=2+2?", "--wait", "--timeout=90"] {
        assert!(words.iter().any(|given| given == word), "{word}: {words:?}");
    }
    let answer: Value = serde_json::from_slice(&out.stdout).unwrap();
    let answer = answer.get("result").unwrap_or(&answer);
    for (key, value) in [("session_id", "t_1"), ("machine_id", "m_1"), ("reply", "four")] {
        assert_eq!(answer[key], value, "{answer}");
    }
}

#[test]
fn a_cloud_chat_that_fails_keeps_the_bridges_words_and_exit() {
    let says =
        r#"{"error":{"code":"cloud.pool.used","message":"this month's machine minutes are used"}}"#;
    let (out, _) = chat(says, 2, &["--on", "cloud", "hello"]);
    assert_eq!(out.status.code(), Some(2), "{out:?}");
    let said = [out.stdout, out.stderr].concat();
    let said = String::from_utf8_lossy(&said);
    assert!(
        said.contains("cloud.pool.used") && said.contains("machine minutes are used"),
        "{said}"
    );
}

#[test]
fn a_chat_on_a_named_vm_goes_to_the_machine_cloud_knows_it_by() {
    let says = r#"{"session_id":"t_1","machine_id":"m_dev","state":"idle","exit":0}"#;
    let (out, words) = chat(says, 0, &["--on", "vm:dev", "hello"]);
    assert!(out.status.success(), "{out:?}");
    assert!(words.iter().any(|word| word == "--machine=m_dev"), "{words:?}");
}

#[test]
fn an_option_a_cloud_chat_cannot_take_starts_nothing() {
    let (out, words) = chat("{}", 0, &["--on", "cloud", "--topic", "t", "hello"]);
    assert!(!out.status.success(), "{out:?}");
    assert!(words.is_empty(), "{words:?}");
}
