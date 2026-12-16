//! The Cloud VM lifecycle, start to end, as one person types it: `cmux vm new`, wait for it
//! to run, `pause`, `resume`, `rm`, and what each says when it fails (lifecycle-flows audit
//! part 4, docs/lifecycle/cloud-vm.md). Leo (2026-11-30 02:12Z): "there's prob a lot more
//! lifecycle flows we need to audit and just have down pat for everybody".
//!
//! The built `cmux` binary, no app and no CMUX_* environment, so every verb takes the VM API
//! route (cmux-vm linked in process). The VM API is a stand-in on loopback that keeps state
//! between calls, as vm.cmux.dev does: create answers `starting`, the first read after it
//! `running`, pause and resume move the state, delete drops the VM, and a missing VM is a 404.
//! A create named `provider-down` answers the provider's 503. No network, no account, no spend.
#![cfg(unix)]

use std::collections::BTreeMap;
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::symlink;
use std::path::PathBuf;
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};

const KEY: &str = "cmuxvm_sk_journey";
const NOT_FOUND: i32 = 14;
const SERVICE_UNAVAILABLE: i32 = 18;

/// The fake VM API's state: each VM's id, name and state, and the requests it saw.
#[derive(Default)]
struct World {
    vms: BTreeMap<String, (String, String)>,
    next: u32,
    seen: Vec<String>,
}

fn vm_json(id: &str, name: &str, state: &str) -> Value {
    json!({
        "id": id,
        "displayName": name,
        "labels": {},
        "state": state,
        "resources": { "vcpus": 2, "memoryMib": 4096, "diskMib": 16384 },
        "idleTimeoutSeconds": 300,
        "maxRunSeconds": null,
        "autoDeleteSeconds": null,
        "createdAt": "2026-11-30T00:00:00.000Z",
        "updatedAt": "2026-11-30T00:00:00.000Z"
    })
}

fn not_found() -> (u16, Value) {
    (404, json!({ "_tag": "NotFound", "message": "VM not found" }))
}

/// One request: the VM API's answer, and the state change it makes.
fn answer(world: &Mutex<World>, method: &str, path: &str, body: &[u8]) -> (u16, Value) {
    let mut world = world.lock().unwrap();
    world.seen.push(format!("{method} {path}"));
    let path = path.split('?').next().unwrap_or(path);
    let parts: Vec<&str> = path.trim_matches('/').split('/').collect();
    match (method, parts.as_slice()) {
        ("POST", ["v1", "vms"]) => {
            let request: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
            let name = request["displayName"].as_str().unwrap_or("").to_owned();
            if name == "provider-down" {
                return (
                    503,
                    json!({ "_tag": "ServiceUnavailable",
                            "message": "the VM provider is not answering; try again in a minute" }),
                );
            }
            world.next += 1;
            let id = format!("vm_journey{:018}", world.next);
            world.vms.insert(id.clone(), (name.clone(), "starting".to_owned()));
            (201, vm_json(&id, &name, "starting"))
        }
        ("GET", ["v1", "vms"]) => {
            let items: Vec<Value> =
                world.vms.iter().map(|(id, (name, state))| vm_json(id, name, state)).collect();
            (200, json!({ "items": items, "nextCursor": null }))
        }
        ("GET", ["v1", "vms", id]) => match world.vms.get_mut(*id) {
            Some((name, state)) => {
                // The machine boots between the create and the first read.
                if state == "starting" {
                    *state = "running".to_owned();
                }
                (200, vm_json(id, name, state))
            }
            None => not_found(),
        },
        ("POST", ["v1", "vms", id, verb]) => {
            let next = match *verb {
                "pause" => "paused",
                "resume" | "start" => "running",
                "stop" => "stopped",
                _ => return (404, json!({ "_tag": "NotFound", "message": "no such action" })),
            };
            match world.vms.get_mut(*id) {
                Some((name, state)) => {
                    *state = next.to_owned();
                    (200, vm_json(id, name, state))
                }
                None => not_found(),
            }
        }
        ("DELETE", ["v1", "vms", id]) => match world.vms.remove(*id) {
            Some(_) => (204, Value::Null),
            None => not_found(),
        },
        _ => (404, json!({ "_tag": "NotFound", "message": format!("no route {method} {path}") })),
    }
}

fn serve(stream: TcpStream, world: Arc<Mutex<World>>) {
    let mut reader = BufReader::new(stream.try_clone().unwrap());
    let mut writer = stream;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).unwrap_or(0) == 0 {
            return;
        }
        let mut words = line.split_whitespace();
        let method = words.next().unwrap_or("").to_owned();
        let path = words.next().unwrap_or("").to_owned();
        let mut length = 0usize;
        let mut authorized = false;
        loop {
            let mut header = String::new();
            if reader.read_line(&mut header).unwrap_or(0) == 0 {
                return;
            }
            let header = header.trim_end();
            if header.is_empty() {
                break;
            }
            let (name, value) = header.split_once(':').unwrap_or((header, ""));
            let value = value.trim();
            match name.to_ascii_lowercase().as_str() {
                "content-length" => length = value.parse().unwrap_or(0),
                "authorization" => authorized = value == format!("Bearer {KEY}"),
                _ => {}
            }
        }
        let mut body = vec![0; length];
        if reader.read_exact(&mut body).is_err() {
            return;
        }
        let (status, json) = if authorized {
            answer(&world, &method, &path, &body)
        } else {
            (401, json!({ "_tag": "Unauthorized", "message": "bad key" }))
        };
        let text = if status == 204 { String::new() } else { json.to_string() };
        let reason = match status {
            200 => "OK",
            201 => "Created",
            204 => "No Content",
            401 => "Unauthorized",
            404 => "Not Found",
            503 => "Service Unavailable",
            _ => "Other",
        };
        let head = format!(
            "HTTP/1.1 {status} {reason}\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n",
            text.len()
        );
        if writer.write_all(head.as_bytes()).is_err() || writer.write_all(text.as_bytes()).is_err()
        {
            return;
        }
    }
}

/// The fake VM API on loopback: its base URL and its state.
fn fake_vm_api() -> (String, Arc<Mutex<World>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let world = Arc::new(Mutex::new(World::default()));
    let shared = world.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let world = shared.clone();
            std::thread::spawn(move || serve(stream, world));
        }
    });
    (url, world)
}

struct Out {
    code: i32,
    stdout: String,
    stderr: String,
}

impl Out {
    fn json(&self) -> Value {
        serde_json::from_str(&self.stdout).unwrap_or_else(|e| {
            panic!("stdout is not JSON ({e}): {}\nstderr: {}", self.stdout, self.stderr)
        })
    }
}

/// `cmux ARGS` as the built binary, in an empty home with no app, against `base`.
fn cmux(base: &str, args: &[&str]) -> Out {
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = PathBuf::from("/tmp").join(format!("cvj-{}-{stamp}", std::process::id()));
    fs::create_dir_all(&dir).unwrap();
    symlink(env!("CARGO_BIN_EXE_cmux-tui"), dir.join("cmux")).unwrap();
    let mut command = Command::new(dir.join("cmux"));
    command.args(args).current_dir(&dir).env("HOME", &dir).env("TMPDIR", &dir);
    for (name, _) in std::env::vars() {
        if name.starts_with("CMUX") || name.starts_with("ACPMUX") {
            command.env_remove(name);
        }
    }
    command
        .env("XDG_CONFIG_HOME", dir.join("config"))
        .env("CMUX_VM_API_KEY", KEY)
        .env("CMUX_VM_BASE_URL", base);
    let out = command.output().unwrap();
    let _ = fs::remove_dir_all(&dir);
    Out {
        code: out.status.code().unwrap_or(-1),
        stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
    }
}

#[test]
fn a_cloud_vm_is_made_paused_resumed_and_deleted_and_each_failure_says_why() {
    let (base, world) = fake_vm_api();

    // 1. Create. `--idle-timeout` is a VM API flag: the headless route, no app needed.
    let made =
        cmux(&base, &["vm", "new", "--json", "--name", "journey-box", "--idle-timeout", "300"]);
    assert_eq!(made.code, 0, "vm new: {}{}", made.stdout, made.stderr);
    let vm = made.json();
    assert_eq!(vm["state"], "starting", "vm new: {vm}");
    let id = vm["id"].as_str().expect("vm new prints the id").to_owned();

    // 2. Ready: the next read finds it running.
    let shown = cmux(&base, &["vm", "show", "--json", &id]);
    assert_eq!(shown.code, 0, "vm show: {}", shown.stderr);
    assert_eq!(shown.json()["state"], "running");

    // 3. Pause, and it reads back paused.
    let paused = cmux(&base, &["vm", "pause", "--json", &id]);
    assert_eq!(paused.code, 0, "vm pause: {}{}", paused.stdout, paused.stderr);
    assert_eq!(paused.json()["state"], "paused");
    assert_eq!(cmux(&base, &["vm", "show", "--json", &id]).json()["state"], "paused");

    // 4. Resume, and it reads back running.
    let resumed = cmux(&base, &["vm", "resume", "--json", &id]);
    assert_eq!(resumed.code, 0, "vm resume: {}{}", resumed.stdout, resumed.stderr);
    assert_eq!(resumed.json()["state"], "running");
    assert_eq!(cmux(&base, &["vm", "show", "--json", &id]).json()["state"], "running");

    // 5. Delete, and `vm ls` no longer has it.
    let deleted = cmux(&base, &["vm", "rm", "--json", &id, "--yes"]);
    assert_eq!(deleted.code, 0, "vm rm: {}{}", deleted.stdout, deleted.stderr);
    assert_eq!(deleted.json(), json!({ "id": id, "deleted": true }));
    let listed = cmux(&base, &["vm", "ls", "--json"]);
    assert_eq!(listed.code, 0, "vm ls: {}", listed.stderr);
    let items = listed.json()["items"].as_array().cloned().unwrap_or_default();
    assert!(items.iter().all(|item| item["id"] != id.as_str()), "vm ls still has {id}: {items:?}");

    // 6. Failure: resume and delete of a VM that is gone say it is not found, with their own
    // exit code, and name the VM.
    for verb in ["resume", "rm"] {
        let mut args = vec!["vm", verb, id.as_str()];
        if verb == "rm" {
            args.push("--yes");
        }
        let gone = cmux(&base, &args);
        assert_eq!(gone.code, NOT_FOUND, "vm {verb} of a gone VM: {}{}", gone.stdout, gone.stderr);
        assert!(gone.stderr.contains("not found"), "vm {verb}: {}", gone.stderr);
    }

    // 7. Failure: the provider is down. Create says so, exits with its own code, and prints the
    // idempotency key to retry with (a retry must not make a second VM).
    let down = cmux(&base, &["vm", "new", "--name", "provider-down", "--idle-timeout", "300"]);
    assert_eq!(down.code, SERVICE_UNAVAILABLE, "provider down: {}{}", down.stdout, down.stderr);
    assert!(down.stderr.contains("not answering"), "provider down: {}", down.stderr);
    assert!(
        down.stderr.contains("--idempotency-key"),
        "provider down names no retry: {}",
        down.stderr
    );

    // Every step reached the VM API: none was answered by an app or a cache.
    let seen = world.lock().unwrap().seen.clone();
    for expected in [
        "POST /v1/vms",
        &format!("POST /v1/vms/{id}/pause"),
        &format!("POST /v1/vms/{id}/resume"),
        &format!("DELETE /v1/vms/{id}"),
    ] {
        assert!(
            seen.iter().any(|line| line == expected),
            "the VM API never saw {expected}: {seen:?}"
        );
    }
}
