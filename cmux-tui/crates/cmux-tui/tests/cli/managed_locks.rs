//! What an administrator forces (`DisableFileTransfer`, `DisableAICredentialUpload`) holds in the
//! real binary: the CLI commands and the daemon's `cloud.*` calls refuse with a policy code, before
//! anything is read or sent. The forced values come from CMUX_NEXT_MANAGED_PREFS_FILE, which only
//! debug builds read.
#![cfg(unix)]

use super::*;
use serde_json::json;

/// A managed preferences file that forces `keys` to true.
pub(super) fn forced(dir: &std::path::Path, keys: &[&str]) -> PathBuf {
    if cfg!(target_os = "macos") {
        let path = dir.join("managed.plist");
        let rows: String = keys.iter().map(|key| format!("<key>{key}</key><true/>")).collect();
        let head = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><dict>";
        fs::write(&path, format!("{head}{rows}</dict></plist>\n")).unwrap();
        path
    } else {
        let path = dir.join("managed.json");
        let map: serde_json::Map<_, _> =
            keys.iter().map(|key| (key.to_string(), json!(true))).collect();
        fs::write(&path, serde_json::to_vec(&map).unwrap()).unwrap();
        path
    }
}

fn said(output: &Output) -> String {
    let (out, err) = (&output.stdout, &output.stderr);
    format!("{}{}", String::from_utf8_lossy(out), String::from_utf8_lossy(err))
}

fn command(dir: &std::path::Path, managed: Option<&std::path::Path>) -> Command {
    let mut command = Command::new(bin());
    command.env("HOME", dir).env("LC_ALL", "C").env_remove("CMUX_TUI_SOCKET").stdin(Stdio::null());
    match managed {
        Some(path) => command.env("CMUX_NEXT_MANAGED_PREFS_FILE", path),
        None => command.env_remove("CMUX_NEXT_MANAGED_PREFS_FILE"),
    };
    command
}

#[test]
fn a_copy_to_another_machine_is_refused_by_policy() {
    let dir = unique_temp_dir("managed-cp");
    fs::create_dir_all(&dir).unwrap();
    let managed = forced(&dir, &["DisableFileTransfer"]);
    let source = dir.join("a.txt");
    fs::write(&source, "a").unwrap();
    // A route with nothing behind it: without the lock the copy fails to connect.
    let copy = |managed: Option<&std::path::Path>| {
        let mut command = command(&dir, managed);
        command.args(["remote", "cp", "ws://127.0.0.1:1"]).arg(&source).arg("remote:/tmp/a.txt");
        said(&command.output().unwrap())
    };
    let refused = copy(Some(&managed));
    assert!(refused.contains("turned off by your organization"), "{refused}");
    let free = copy(None);
    assert!(!free.contains("organization"), "{free}");
}

#[test]
fn saving_a_team_key_is_refused_by_policy_and_removing_one_is_not() {
    let dir = unique_temp_dir("managed-team-keys");
    fs::create_dir_all(&dir).unwrap();
    let managed = forced(&dir, &["DisableAICredentialUpload"]);
    let secret = dir.join("key");
    fs::write(&secret, "sk-ant-test").unwrap();
    let run = |args: &[&str]| {
        let mut command = command(&dir, Some(&managed));
        command.args(["--json", "cloud", "team-keys"]).args(args).args(["--team", "team_1"]);
        command.args(["--cloud-api", "http://127.0.0.1:1", "--cloud-token-file"]).arg(&secret);
        said(&command.output().unwrap())
    };
    let set = run(&["set", "claude", "--secret-file", secret.to_str().unwrap()]);
    assert!(set.contains("policy.credential_upload_disabled"), "{set}");
    assert!(!set.contains("sk-ant-test"), "{set}");
    // Taking a key away stays possible: it gets as far as the network.
    let removed = run(&["remove", "claude"]);
    assert!(!removed.contains("policy."), "{removed}");
}

#[test]
fn the_daemon_refuses_the_cloud_calls_that_copy_files_or_save_a_provider_key() {
    let dir = unique_temp_dir("managed-cloud-calls");
    fs::create_dir_all(&dir).unwrap();
    let managed = forced(&dir, &["DisableFileTransfer", "DisableAICredentialUpload"]);
    let env = [("CMUX_NEXT_MANAGED_PREFS_FILE", managed.to_str().unwrap())];
    let server = HeadlessServer::start_with_options("managed-cloud-calls", None, None, &env);
    let call = |operation: &str, args: serde_json::Value, mutation: bool| {
        let params = json!({"machine": "current", "session": "current", "api": "http://127.0.0.1:1",
            "auth": "owner", "access_token": "test-token", "team": "team_1", "args": args});
        let mut command = command(&server.dir, None);
        command.args(["--json", "--socket"]).arg(&server.socket);
        command.args(["raw", "operation", operation, "--params-json", &params.to_string()]);
        if mutation {
            command.arg("--mutation");
        }
        said(&command.output().unwrap())
    };
    let vm = json!({"id": "vm_abcdefghij0123456789"});
    let scp = [false, true].map(|m| call("cloud.vm.scp_endpoint", vm.clone(), m));
    assert!(scp.iter().any(|s| s.contains("policy.file_transfer_disabled")), "{scp:?}");
    let set = json!({"op": "team.agent_key.set", "params": {"agent": "claude", "secret": "s"}});
    // The same call as the app sends it, as an object and as text.
    for args in [json!({"body": set}), json!({"body_json": set.to_string()})] {
        let said = [false, true].map(|mutation| call("cloud.owner.op", args.clone(), mutation));
        assert!(said.iter().any(|s| s.contains("policy.credential_upload_disabled")), "{said:?}");
    }
    let status = json!({"op": "team.agent_key.status", "params": {}});
    let said = [false, true].map(|m| call("cloud.owner.op", json!({"body": status}), m));
    assert!(!said.iter().any(|s| s.contains("policy.")), "{said:?}");
}
