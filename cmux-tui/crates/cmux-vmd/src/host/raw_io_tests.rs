//! Raw guest I/O against a guest agent on a Unix socket: the real [`crate::proto::serve_one`]
//! for a current guest, and a hand-rolled older one that knows only base64.

use std::collections::HashMap as Map;
use std::io::{Read, Write};
use std::os::unix::net::UnixListener;

use super::*;
use crate::proto::{read_frame, serve_one, write_frame};

type Files = Arc<Mutex<Map<String, Vec<u8>>>>;

/// A guest as of this change: answers raw when asked, base64 when not.
fn current_guest(req: GuestRequest, body: Vec<u8>, files: &Files) -> (GuestResponse, Vec<u8>) {
    let mut files = files.lock().unwrap();
    match req {
        GuestRequest::ReadFile { path, raw } => {
            let data = files.get(&path).cloned().unwrap_or_default();
            if raw {
                (GuestResponse::FileRaw { len: data.len() as u64 }, data)
            } else {
                (GuestResponse::File { data: B64.encode(data) }, Vec::new())
            }
        }
        GuestRequest::WriteFileRaw { path, .. } => {
            files.insert(path, body);
            (GuestResponse::Ok, Vec::new())
        }
        GuestRequest::WriteFile { path, data, .. } => {
            files.insert(path, B64.decode(data).unwrap());
            (GuestResponse::Ok, Vec::new())
        }
        GuestRequest::Exec { args, raw_output, .. } => {
            let out = args.join(" ").into_bytes();
            let err = b"warn".to_vec();
            if raw_output {
                let head = GuestResponse::ExecRaw {
                    exit_code: 3,
                    stdout_len: out.len() as u64,
                    stderr_len: err.len() as u64,
                    signal: None,
                    oom_killed: false,
                    disk_full: false,
                };
                (head, [out, err].concat())
            } else {
                let head = GuestResponse::Exec {
                    exit_code: 3,
                    stdout: B64.encode(out),
                    stderr: B64.encode(err),
                    signal: None,
                    oom_killed: false,
                    disk_full: false,
                };
                (head, Vec::new())
            }
        }
        _ => (GuestResponse::Ok, Vec::new()),
    }
}

/// The guest from before raw bodies, as its request type parses: no `raw` fields, no
/// `write_file_raw`, every reply base64, an unparsed request refused unread.
#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum OldRequest {
    ReadFile { path: String },
    WriteFile { path: String, data: String },
    Exec { args: Vec<String> },
}

fn older_guest(conn: &mut std::os::unix::net::UnixStream, files: &Files) {
    let req = match read_frame::<_, OldRequest>(conn) {
        Ok(r) => r,
        Err(e) => {
            let message = format!("bad request: {e}");
            let _ = write_frame(conn, &GuestResponse::Error { message });
            return;
        }
    };
    let mut files = files.lock().unwrap();
    let reply = match req {
        OldRequest::ReadFile { path } => {
            GuestResponse::File { data: B64.encode(files.get(&path).cloned().unwrap_or_default()) }
        }
        OldRequest::WriteFile { path, data } => {
            files.insert(path, B64.decode(data).unwrap());
            GuestResponse::Ok
        }
        OldRequest::Exec { args } => GuestResponse::Exec {
            exit_code: 3,
            stdout: B64.encode(args.join(" ")),
            stderr: B64.encode("warn"),
            signal: None,
            oom_killed: false,
            disk_full: false,
        },
    };
    let _ = write_frame(conn, &reply);
}

struct Rig {
    host: Arc<Host>,
    id: String,
    files: Files,
}

fn rig(name: &str, raw: bool, older: bool) -> Rig {
    let root =
        std::env::temp_dir().join(format!("cmux-vmd-raw-test-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let id = format!("vm-{name}");
    let dir = root.join("machines").join(&id);
    std::fs::create_dir_all(&dir).unwrap();
    let files: Files = Arc::default();
    let listener = UnixListener::bind(dir.join("v.sock")).unwrap();
    let guest_files = files.clone();
    std::thread::spawn(move || {
        for conn in listener.incoming() {
            let Ok(mut conn) = conn else { return };
            let files = guest_files.clone();
            std::thread::spawn(move || {
                // Firecracker's vsock bridge: CONNECT <port>\n, then OK <n>\n.
                let mut line = Vec::new();
                let mut b = [0u8; 1];
                while conn.read_exact(&mut b).is_ok() && b[0] != b'\n' {
                    line.push(b[0]);
                }
                conn.write_all(b"OK 1073741824\n").unwrap();
                if older {
                    older_guest(&mut conn, &files);
                } else {
                    let _ = serve_one(&mut conn, |r, body| current_guest(r, body, &files));
                }
            });
        }
    });
    let host = Arc::new(Host {
        cfg: Config { root, raw_guest_io: raw, ..Config::default() },
        state: Mutex::new(State::default()),
        scope: cmux_scope::Scope::new("cmux-vmd raw io test"),
        warm_wanted: Arc::new(tokio::sync::Notify::new()),
    });
    let meta = MachineMeta {
        id: id.clone(),
        name: id.clone(),
        image: "default".into(),
        vcpus: 2,
        mem_mib: 1024,
        labels: BTreeMap::new(),
        egress: Egress::None,
        slot: 0,
        pid: 1,
        state: RunState::Running,
        from_snapshot: None,
        created_unix_ms: now_ms(),
        on_disk: false,
        state_since_ms: now_ms(),
        shared_base: false,
        dirty_base: false,
        own_mem: false,
        lost: None,
    };
    host.lock_state().machines.insert(id.clone(), meta);
    Rig { host, id, files }
}

fn exec_args(args: &[&str]) -> ExecRequest {
    ExecRequest {
        program: "echo".into(),
        args: args.iter().map(|a| (*a).to_owned()).collect(),
        timeout_ms: 5000,
        ..Default::default()
    }
}

/// Every byte value, so a lost or re-encoded byte shows.
fn payload(n: usize) -> Vec<u8> {
    (0..n).map(|i| (i * 7 + i / 251) as u8).collect()
}

/// Every combination: raw on or off, against a current guest and an older one. The bytes
/// that come back are the bytes that went in, every time.
#[tokio::test]
async fn files_and_exec_round_trip_raw_or_not_against_either_guest() {
    for (raw, older) in [(true, false), (true, true), (false, false), (false, true)] {
        let r = rig(&format!("combo-{raw}-{older}"), raw, older);
        let data = payload(300_000);
        r.host.write_file(&r.id, "/w/a.bin", &data, Some(0o600)).await.unwrap();
        assert_eq!(r.files.lock().unwrap()["/w/a.bin"], data, "raw={raw} older={older}");
        assert_eq!(r.host.read_file(&r.id, "/w/a.bin").await.unwrap(), data);
        let empty: Vec<u8> = Vec::new();
        r.host.write_file(&r.id, "/w/empty", &empty, None).await.unwrap();
        assert_eq!(r.host.read_file(&r.id, "/w/empty").await.unwrap(), empty);
        let (code, out, err, _) = r.host.exec(&r.id, exec_args(&["hi", "there"])).await.unwrap();
        assert_eq!((code, out.as_slice(), err.as_slice()), (3, &b"hi there"[..], &b"warn"[..]));
    }
}

/// The done-when's size: 5 MB back from the guest. Over a Unix socket here (Firecracker's
/// vsock is measured on a host; see the PR), raw has to stay well inside its 100 ms budget.
#[tokio::test]
async fn a_5_mb_read_comes_back_whole() {
    let r = rig("five-mb", true, false);
    let data = payload(5 * 1024 * 1024);
    r.files.lock().unwrap().insert("/out/rg".into(), data.clone());
    let t = Instant::now();
    let got = r.host.read_file(&r.id, "/out/rg").await.unwrap();
    let took = t.elapsed();
    assert_eq!(got, data);
    eprintln!("5 MiB raw read over a unix socket: {took:?}");
}

#[test]
fn only_the_older_guests_unknown_op_refusal_falls_back() {
    assert!(older_guest_refusal(
        "bad request: unknown variant `write_file_raw`, expected one of `ping`, `exec`"
    ));
    assert!(!older_guest_refusal("/w/a: Permission denied (os error 13)"));
    assert!(!older_guest_refusal("bad request body: raw body too large"));
}
