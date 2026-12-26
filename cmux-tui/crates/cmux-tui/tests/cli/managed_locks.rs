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

/// Every way a folder goes to another machine or comes back from it runs through `cmux link`.
#[test]
fn copying_a_folder_to_or_from_a_machine_is_refused_by_policy() {
    let dir = unique_temp_dir("managed-link");
    fs::create_dir_all(dir.join("folder")).unwrap();
    let managed = forced(&dir, &["DisableFileTransfer"]);
    let folder = dir.join("folder").display().to_string();
    let socket = dir.join("no-link.sock").display().to_string();
    let run = |managed: Option<&std::path::Path>, args: &[&str]| {
        let mut command = command(&dir, managed);
        command.arg("link").args(args);
        said(&command.output().unwrap())
    };
    let code = "policy.file_transfer_disabled";
    for args in [
        &["seed", "push", "--socket", &socket, &folder, "/work"][..],
        &["seed", "pull", "--socket", &socket, &folder, "/work", "--or-copy"],
        &["sync", "push", "--socket", &socket, &folder, "/work"],
        &["live", "start", "--socket", &socket, "--at", "/work", &folder],
        &["project", "back", "--socket", &socket, "--at", "/work", &folder],
        &["access", "upload", "--socket", &socket, "--remote-root", "/work", &folder],
    ] {
        let refused = run(Some(&managed), args);
        assert!(refused.contains(code), "{args:?}: {refused}");
        let free = run(None, args);
        assert!(!free.contains(code), "{args:?}: {free}");
    }
    // Looking at what runs and stopping it stay possible.
    let status = run(Some(&managed), &["live", "status"]);
    assert!(!status.contains(code), "{status}");
}

#[test]
fn computers_on_the_network_are_not_offered_while_discovery_is_off() {
    use std::os::unix::fs::PermissionsExt;
    let dir = unique_temp_dir("managed-devices");
    fs::create_dir_all(&dir).unwrap();
    let managed = forced(&dir, &["DisableDeviceDiscovery"]);
    let status = json!({"BackendState": "Running",
        "Self": {"HostName": "box", "DNSName": "box.example.ts.net.", "OS": "linux", "UserID": 7,
                 "TailscaleIPs": ["100.64.0.9"], "Online": true},
        "User": {"7": {"ID": 7, "LoginName": "person@example.com"}},
        "Peer": {"k": {"HostName": "studio", "DNSName": "studio.example.ts.net.", "OS": "macOS",
                 "UserID": 7, "TailscaleIPs": ["100.64.0.10"], "Online": true}}});
    fs::write(dir.join("status.json"), status.to_string()).unwrap();
    let tailscale = dir.join("tailscale");
    fs::write(&tailscale, format!("#!/bin/sh\ncat '{}/status.json'\n", dir.display())).unwrap();
    fs::set_permissions(&tailscale, fs::Permissions::from_mode(0o755)).unwrap();
    let list = |managed: Option<&std::path::Path>| {
        let mut command = command(&dir, managed);
        command.env("CMUX_TAILSCALE_BIN", &tailscale).args(["device", "list", "--json"]);
        said(&command.output().unwrap())
    };
    let free = list(None);
    assert!(free.contains("studio"), "{free}");
    let hidden = list(Some(&managed));
    assert!(!hidden.contains("studio"), "{hidden}");
    assert!(hidden.contains("\"available\":[]"), "{hidden}");
}

#[test]
fn a_provider_key_is_not_kept_as_a_secret_and_other_secrets_are() {
    let dir = unique_temp_dir("managed-secrets");
    fs::create_dir_all(&dir).unwrap();
    let managed = forced(&dir, &["DisableAICredentialUpload"]);
    let code = "policy.credential_upload_disabled";
    let vault = |name: &str| {
        let mut command = command(&dir, Some(&managed));
        command.env("CMUX_CLOUD_ACCESS_TOKEN", "test-token");
        command.args(["--json", "vault", "set", name, "--api", "http://127.0.0.1:1"]);
        said(&command.output().unwrap())
    };
    let key = vault("ANTHROPIC_API_KEY");
    assert!(key.contains(code), "{key}");
    let other = vault("DATABASE_URL");
    assert!(!other.contains(code), "{other}");

    // Settings saves through the daemon.
    let env = [("CMUX_NEXT_MANAGED_PREFS_FILE", managed.to_str().unwrap())];
    let server = HeadlessServer::start_with_options("managed-secrets", None, None, &env);
    let send = |cmd: &str, action: &str, params: serde_json::Value| {
        let request = json!({"id": 1, "cmd": cmd, "action": action, "params": params,
            "platform_origin": "http://127.0.0.1:1", "access_token": "test-token"});
        let stream = transport::connect(&server.socket).unwrap();
        writeln!(stream.try_clone_box().unwrap(), "{request}").unwrap();
        let mut line = String::new();
        BufReader::new(stream).read_line(&mut line).unwrap();
        serde_json::from_str::<serde_json::Value>(&line).unwrap()
    };
    let secret = |name: &str| json!([{"name": name, "value": "s"}]);
    for name in ["OPENAI_API_KEY", "DATABASE_URL"] {
        let refused = name == "OPENAI_API_KEY";
        let kept = send("vault-env", "set", json!({"name": name, "value": "s"}));
        assert_eq!(kept["reason"] == code, refused, "{kept}");
        let patch = json!({"id": "env_1", "patch": {"set_secrets": secret(name)}});
        let saved = send("cloud-environment", "update", patch);
        assert_eq!(saved["reason"] == code, refused, "{saved}");
        let environment = json!({"environment": {"name": "x", "secrets": secret(name)}});
        let made = send("cloud-environment", "create", environment);
        assert_eq!(made["reason"] == code, refused, "{made}");
    }
}

/// An environment's plain variables are saved as a whole list: a provider's key that is there
/// already does not stop another variable from changing, and only a new or changed one is refused.
#[test]
fn an_environment_that_holds_a_provider_key_can_still_be_edited() {
    let dir = unique_temp_dir("managed-environment");
    fs::create_dir_all(&dir).unwrap();
    let managed = forced(&dir, &["DisableAICredentialUpload"]);
    // cmux Cloud's side: every call answers the environment as it is stored.
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let key = json!({"name": "OPENAI_API_KEY", "value": "old"});
    let stored = json!({"id": "env_1", "name": "x", "env_vars": [key, {"name": "A", "value": "1"}]});
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut length = 0;
            let mut line = String::new();
            while reader.read_line(&mut line).unwrap_or(0) > 2 {
                if let Some(size) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                    length = size.trim().parse().unwrap();
                }
                line.clear();
            }
            std::io::copy(&mut reader.take(length), &mut std::io::sink()).unwrap();
            let body = stored.to_string();
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close";
            write!(stream, "{head}\r\nContent-Length: {}\r\n\r\n{body}", body.len()).unwrap();
        }
    });
    let env = [("CMUX_NEXT_MANAGED_PREFS_FILE", managed.to_str().unwrap())];
    let server = HeadlessServer::start_with_options("managed-environment", None, None, &env);
    let save = |vars: serde_json::Value| {
        let request = json!({"id": 1, "cmd": "cloud-environment", "action": "update",
            "params": {"id": "env_1", "patch": {"env_vars": vars}},
            "platform_origin": origin, "access_token": "test-token"});
        let stream = transport::connect(&server.socket).unwrap();
        writeln!(stream.try_clone_box().unwrap(), "{request}").unwrap();
        let mut line = String::new();
        BufReader::new(stream).read_line(&mut line).unwrap();
        serde_json::from_str::<serde_json::Value>(&line).unwrap()
    };
    let code = "policy.credential_upload_disabled";
    for vars in [json!([key]), json!([key, {"name": "A", "value": "2"}]), json!([])] {
        let saved = save(vars.clone());
        assert_eq!(saved["ok"], true, "{vars}: {saved}");
    }
    let changed = json!({"name": "OPENAI_API_KEY", "value": "new"});
    let added = json!({"name": "GOOGLE_API_KEY", "value": "new"});
    for vars in [json!([changed]), json!([key, added])] {
        let saved = save(vars.clone());
        assert_eq!(saved["reason"], code, "{vars}: {saved}");
    }
}

#[test]
fn an_automation_does_not_keep_a_provider_key_as_its_secret() {
    let dir = unique_temp_dir("managed-automation");
    fs::create_dir_all(&dir).unwrap();
    let managed = forced(&dir, &["DisableAICredentialUpload"]);
    let set = |name: &str| {
        let params = json!({"automation": "auto_1", "name": name, "value": "s"});
        let request = json!({"api": "http://127.0.0.1:1", "credential": "test-token",
            "request": {"op": "automation.secret.set", "params": params, "idempotency_key": "k"}});
        let mut command = command(&dir, Some(&managed));
        command.args(["cloud", "automation-relay"]).stdin(Stdio::piped()).stdout(Stdio::piped());
        let mut child = command.spawn().unwrap();
        child.stdin.take().unwrap().write_all(request.to_string().as_bytes()).unwrap();
        said(&child.wait_with_output().unwrap())
    };
    let code = "policy.credential_upload_disabled";
    let key = set("OPENAI_API_KEY");
    assert!(key.contains(code), "{key}");
    let other = set("DATABASE_URL");
    assert!(!other.contains(code), "{other}");
}
