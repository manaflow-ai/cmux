use std::io::{Read, Write as _};
use std::net::TcpListener;
use std::sync::{Arc, Mutex};

use super::*;

const VM: &str = "vm_abcdefghij0123456789";
const TOKEN: &str = "fs-identity-token-0123456789";
const CREDENTIAL: &str = "cmux-credential-secret";
const T0: u64 = 1_800_000_000_000;

/// One request the fake saw.
#[derive(Debug, Clone)]
struct Seen {
    line: String,
    headers: String,
    body: Vec<u8>,
}

impl Seen {
    fn is_mint(&self) -> bool {
        self.line.starts_with(&format!("POST /v1/cloud/machines/{VM}/client-session "))
    }
    fn is_exec_await(&self) -> bool {
        self.line.starts_with("POST /v5/vms/fsvm-1/exec-await ")
    }
    fn is_proxy(&self) -> bool {
        self.line.contains(&format!("/v1/cloud/machines/{VM}/fs/"))
            || self.line.starts_with(&format!("POST /v1/cloud/machines/{VM}/exec "))
    }
    fn json(&self) -> Value {
        serde_json::from_slice(&self.body).unwrap_or(Value::Null)
    }
}

type Reply = (u16, String);

/// A fake cmux API and Freestyle on one local port. `handler` answers each request.
fn fake(
    handler: impl Fn(&Seen) -> Reply + Send + Sync + 'static,
) -> (String, Arc<Mutex<Vec<Seen>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let seen = Arc::new(Mutex::new(Vec::new()));
    let log = Arc::clone(&seen);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut buffer = Vec::new();
            let mut chunk = [0_u8; 65536];
            let (head, body) = loop {
                let n = stream.read(&mut chunk).unwrap_or(0);
                buffer.extend_from_slice(&chunk[..n]);
                if let Some(end) = buffer.windows(4).position(|w| w == b"\r\n\r\n") {
                    let head = String::from_utf8_lossy(&buffer[..end]).to_string();
                    let length = head
                        .lines()
                        .find_map(|l| {
                            l.to_ascii_lowercase()
                                .strip_prefix("content-length: ")
                                .map(|v| v.trim().parse::<usize>().unwrap())
                        })
                        .unwrap_or(0);
                    if buffer.len() >= end + 4 + length || n == 0 {
                        break (head, buffer[end + 4..].to_vec());
                    }
                } else if n == 0 {
                    break (String::from_utf8_lossy(&buffer).to_string(), Vec::new());
                }
            };
            let (line, headers) =
                head.split_once("\r\n").map_or((head.clone(), String::new()), |(l, h)| {
                    (l.to_owned(), h.to_ascii_lowercase())
                });
            let request = Seen { line, headers, body };
            let (status, reply) = handler(&request);
            log.lock().unwrap().push(request);
            let _ = stream.write_all(
                format!("HTTP/1.1 {status} X\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{reply}", reply.len())
                    .as_bytes(),
            );
        }
    });
    (origin, seen)
}

fn minted(origin: &str) -> Reply {
    (200, json!({ "ok": true, "value": { "machine": VM, "vm_id": "fsvm-1", "linux_user": "cmux", "token": TOKEN, "expires_at": T0 + 900_000, "api_base_url": origin, "ssh": null } }).to_string())
}

/// Runs an exec-await request's command here with bash, as the machine would.
fn run_here(seen: &Seen) -> Reply {
    let body = seen.json();
    let command = body["command"].as_str().unwrap().to_owned();
    let stdin = body
        .get("stdin")
        .and_then(Value::as_str)
        .map(|s| BASE64.decode(s).unwrap())
        .unwrap_or_default();
    let mut child = std::process::Command::new("bash")
        .args(["-c", &command])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(&stdin).unwrap();
    let out = child.wait_with_output().unwrap();
    (200, json!({ "statusCode": out.status.code(), "stdout": String::from_utf8_lossy(&out.stdout), "stderr": String::from_utf8_lossy(&out.stderr) }).to_string())
}

fn python_here() -> bool {
    std::process::Command::new("python3").arg("-c").arg("pass").status().is_ok_and(|s| s.success())
}

fn request(origin: &str, cache: &std::path::Path, op: Op) -> Request {
    Request {
        api: origin.to_owned(),
        credential: CREDENTIAL.to_owned(),
        team: Some("team_x".into()),
        machine: VM.into(),
        op,
        path: Some("/home/cmux/notes.txt".into()),
        data_base64: None,
        mode: None,
        command: None,
        timeout_ms: None,
        cache_dir: Some(cache.to_owned()),
        route: RouteChoice::Auto,
        app_version: None,
        local_only: false,
        max_bytes: None,
        answer_within_ms: None,
        cloud_backend: None,
    }
}

/// The production client (`http_client`): one built here without its rustls provider install panicked in
/// every test that runs alone in its process (nextest).
fn client() -> reqwest::Client {
    http_client().unwrap()
}

fn go(request: &Request, now: u64) -> (Route, Answer) {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    runtime.block_on(perform(&client(), request, move || now))
}

fn wire_body(route: Route, answer: &mut Answer) -> Value {
    let mut bytes = Vec::new();
    write_line(&mut bytes, route, answer).unwrap();
    let wire: Value = serde_json::from_slice(&bytes).unwrap();
    wire["body"].clone()
}

#[test]
fn an_empty_spooled_read_keeps_the_json_contract_and_output_errors_propagate() {
    let mut answer = Answer {
        status: 200,
        code: None,
        body: json!({ "path": "/empty", "size": 0 }),
        file: Some(Spool::Bytes(private_spool().unwrap())),
        backend_diagnostics: None,
    };
    assert_eq!(
        wire_body(Route::Direct, &mut answer),
        json!({ "path": "/empty", "size": 0, "dataBase64": "" })
    );
    struct Broken;
    impl std::io::Write for Broken {
        fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
            Err(std::io::ErrorKind::BrokenPipe.into())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    assert_eq!(
        write_line(&mut Broken, Route::Direct, &mut answer).unwrap_err().kind(),
        std::io::ErrorKind::BrokenPipe
    );
}

fn count(seen: &Arc<Mutex<Vec<Seen>>>, which: fn(&Seen) -> bool) -> usize {
    seen.lock().unwrap().iter().filter(|s| which(s)).count()
}

/// A stat answer from the machine, the same for every exec-await.
fn stat_reply() -> Reply {
    (200, json!({ "statusCode": 0, "stdout": "{\"path\":\"/home/cmux/notes.txt\",\"kind\":\"file\",\"size\":3,\"mode\":420,\"modifiedAt\":1}", "stderr": "" }).to_string())
}

fn proxy_reply() -> Reply {
    (200, json!({ "path": "/home/cmux/notes.txt", "kind": "file", "size": 3, "mode": 420, "modifiedAt": 1, "via": "proxy" }).to_string())
}

#[test]
fn mints_once_then_reuses_the_cached_session_with_only_the_identity_token() {
    let dir = tempfile::tempdir().unwrap();
    let origin_cell = Arc::new(Mutex::new(String::new()));
    let cell = Arc::clone(&origin_cell);
    let (origin, seen) =
        fake(move |s| if s.is_mint() { minted(&cell.lock().unwrap()) } else { stat_reply() });
    *origin_cell.lock().unwrap() = origin.clone();
    let req = request(&origin, dir.path(), Op::Stat);
    let (route, answer) = go(&req, T0);
    assert_eq!(route, Route::Direct);
    assert_eq!(answer.status, 200);
    assert_eq!(answer.body["kind"], "file");
    let (route, _) = go(&req, T0 + 60_000);
    assert_eq!(route, Route::Direct);
    assert_eq!(count(&seen, Seen::is_mint), 1, "the second call reuses the session");
    assert_eq!(count(&seen, Seen::is_exec_await), 2);
    let log = seen.lock().unwrap();
    let mint = log.iter().find(|s| s.is_mint()).unwrap();
    assert!(
        mint.headers.contains(&format!("authorization: bearer {CREDENTIAL}")),
        "{}",
        mint.headers
    );
    assert!(mint.headers.contains("x-cmux-team: team_x"));
    assert_eq!(mint.json(), json!({ "ttl_seconds": 900 }));
    for exec in log.iter().filter(|s| s.is_exec_await()) {
        assert!(exec.headers.contains(&format!("x-freestyle-identity-access-token: {TOKEN}")));
        assert!(
            !exec.headers.contains("authorization:"),
            "the cmux credential never goes to the provider"
        );
        assert_eq!(exec.json()["linuxUser"], "cmux");
    }
}

/// The daemon names no cache folder (`machine::worker` drops `cache_dir`), so before the memory
/// cache every exec on a Worker machine minted a client session first: a round trip to the cmux
/// API on each step of a chat start. With no folder the session now stays in the process.
#[test]
fn with_no_cache_folder_a_long_lived_process_still_mints_once() {
    let origin_cell = Arc::new(Mutex::new(String::new()));
    let cell = Arc::clone(&origin_cell);
    let (origin, seen) =
        fake(move |s| if s.is_mint() { minted(&cell.lock().unwrap()) } else { stat_reply() });
    *origin_cell.lock().unwrap() = origin.clone();
    let dir = tempfile::tempdir().unwrap();
    let mut req = request(&origin, dir.path(), Op::Stat);
    req.cache_dir = None;
    let (route, _) = go(&req, T0);
    assert_eq!(route, Route::Direct);
    let (route, _) = go(&req, T0 + 60_000);
    assert_eq!(route, Route::Direct);
    assert_eq!(count(&seen, Seen::is_mint), 1, "the second call reuses the session in memory");
    assert_eq!(count(&seen, Seen::is_exec_await), 2);
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0, "nothing is written to disk");
}

#[test]
fn renews_a_session_close_to_its_end_and_keeps_the_cache_private() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let cache_dir = dir.path().join("sessions");
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let (origin, seen) =
        fake(move |s| if s.is_mint() { minted(&c.lock().unwrap()) } else { stat_reply() });
    *cell.lock().unwrap() = origin.clone();
    let req = request(&origin, &cache_dir, Op::Stat);
    go(&req, T0);
    // Still more than the renew margin left: reused.
    go(&req, T0 + 900_000 - session::RENEW_MARGIN_MS - 1_000);
    assert_eq!(count(&seen, Seen::is_mint), 1);
    // Inside the margin: a new session before the call.
    go(&req, T0 + 900_000 - session::RENEW_MARGIN_MS + 1_000);
    assert_eq!(count(&seen, Seen::is_mint), 2);
    assert_eq!(std::fs::metadata(&cache_dir).unwrap().permissions().mode() & 0o777, 0o700);
    for entry in std::fs::read_dir(&cache_dir).unwrap() {
        let path = entry.unwrap().path();
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        assert!(!path.display().to_string().contains(TOKEN));
    }
}

#[test]
fn the_cache_trusts_the_shorter_of_the_servers_expiry_and_its_own_clock() {
    assert_eq!(session::use_until(T0 + 900_000, T0), T0 + 900_000);
    // A server clock far ahead of this one: still at most the asked lifetime from now.
    assert_eq!(session::use_until(T0 + 9_000_000, T0), T0 + 900_000);
    let grant = Grant {
        vm_id: "v".into(),
        linux_user: "cmux".into(),
        token: "t".into(),
        api_base_url: "u".into(),
    };
    let entry = Entry::Session {
        grant: grant.clone(),
        use_until_ms: T0 + 900_000,
        backend_diagnostics: None,
    };
    assert_eq!(session::decide(Some(&entry), T0), Use::Direct(grant, None));
    assert_eq!(session::decide(Some(&entry), T0 + 900_000 - session::RENEW_MARGIN_MS), Use::Mint);
    assert_eq!(session::decide(Some(&Entry::ProxyUntil { until_ms: T0 + 1 }), T0), Use::Proxy);
    assert_eq!(session::decide(Some(&Entry::ProxyUntil { until_ms: T0 }), T0), Use::Mint);
    assert_eq!(session::decide(None, T0), Use::Mint);
}

#[test]
fn a_refused_mint_takes_the_proxy_and_remembers_it_by_refusal() {
    for (status, code, held) in [
        (501, "cloud.provider.unsupported", true),
        (403, "auth.forbidden", true),
        (429, "cloud.rate_limited", true),
        (409, "cloud.machine.paused", false),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let (origin, seen) = fake(move |s| {
            if s.is_mint() {
                (
                    status,
                    json!({ "ok": false, "error": { "code": code, "message": "no" } }).to_string(),
                )
            } else {
                proxy_reply()
            }
        });
        let req = request(&origin, dir.path(), Op::Stat);
        let (route, answer) = go(&req, T0);
        assert_eq!((route, answer.status), (Route::Proxy, 200), "{status}");
        assert_eq!(answer.body["via"], "proxy");
        go(&req, T0 + 30_000);
        assert_eq!(count(&seen, Seen::is_mint), if held { 1 } else { 2 }, "{status}");
        assert_eq!(count(&seen, Seen::is_proxy), 2);
        assert_eq!(count(&seen, Seen::is_exec_await), 0);
        let proxied = seen.lock().unwrap().iter().find(|s| s.is_proxy()).cloned().unwrap();
        assert!(
            proxied.line.starts_with(&format!(
                "GET /v1/cloud/machines/{VM}/fs/stat?path=%2Fhome%2Fcmux%2Fnotes.txt "
            )),
            "{}",
            proxied.line
        );
        assert!(proxied.headers.contains(&format!("authorization: bearer {CREDENTIAL}")));
    }
    // The ten-minute hold ends: the next call mints again.
    let dir = tempfile::tempdir().unwrap();
    let (origin, seen) = fake(|s| if s.is_mint() { (501, "{}".into()) } else { proxy_reply() });
    let req = request(&origin, dir.path(), Op::Stat);
    go(&req, T0);
    go(&req, T0 + 10 * 60 * 1000 + 1);
    assert_eq!(count(&seen, Seen::is_mint), 2);
}

#[test]
fn a_cached_token_the_provider_refuses_is_minted_again_and_a_fresh_refused_one_takes_the_proxy() {
    let dir = tempfile::tempdir().unwrap();
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let refuse_next = Arc::new(Mutex::new(false));
    let r = Arc::clone(&refuse_next);
    let (origin, seen) = fake(move |s| {
        if s.is_mint() {
            minted(&c.lock().unwrap())
        } else if s.is_exec_await() && std::mem::take(&mut *r.lock().unwrap()) {
            (403, "{}".into())
        } else if s.is_exec_await() {
            stat_reply()
        } else {
            proxy_reply()
        }
    });
    *cell.lock().unwrap() = origin.clone();
    let req = request(&origin, dir.path(), Op::Stat);
    go(&req, T0);
    *refuse_next.lock().unwrap() = true;
    let (route, _) = go(&req, T0 + 1_000);
    assert_eq!(route, Route::Direct, "re-minted and ran directly");
    assert_eq!(count(&seen, Seen::is_mint), 2);

    // Every exec-await refused: the fresh token's refusal takes the proxy, and the proxy is held.
    let dir = tempfile::tempdir().unwrap();
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let (origin, seen) = fake(move |s| {
        if s.is_mint() {
            minted(&c.lock().unwrap())
        } else if s.is_exec_await() {
            (401, "{}".into())
        } else {
            proxy_reply()
        }
    });
    *cell.lock().unwrap() = origin.clone();
    let req = request(&origin, dir.path(), Op::Stat);
    let (route, answer) = go(&req, T0);
    assert_eq!((route, answer.body["via"].as_str()), (Route::Proxy, Some("proxy")));
    go(&req, T0 + 1_000);
    assert_eq!(count(&seen, Seen::is_mint), 1);
    assert_eq!(count(&seen, Seen::is_exec_await), 1);
}

#[test]
fn what_needs_root_or_is_not_for_the_direct_route_goes_to_the_proxy() {
    // The program says the work user may not do it.
    let dir = tempfile::tempdir().unwrap();
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let (origin, seen) = fake(move |s| {
        if s.is_mint() {
            minted(&c.lock().unwrap())
        } else if s.is_exec_await() {
            (
                200,
                json!({ "statusCode": direct::NEEDS_ROOT, "stdout": "", "stderr": "" }).to_string(),
            )
        } else {
            proxy_reply()
        }
    });
    *cell.lock().unwrap() = origin.clone();
    let (route, _) = go(&request(&origin, dir.path(), Op::Stat), T0);
    assert_eq!(route, Route::Proxy);
    assert_eq!(count(&seen, Seen::is_exec_await), 1);

    // Requests the proxy answers itself, with no mint: a bad path, a remove of the root, a classic
    // machine id, bad base64, an empty command, or a request that asks for the proxy.
    let (origin, seen) = fake(|_| proxy_reply());
    let base = request(&origin, dir.path(), Op::Stat);
    let mut cases = Vec::new();
    for path in ["relative", "/a/../b", " /padded", "/nul\0"] {
        cases.push(Request { path: Some(path.into()), ..base.clone() });
    }
    cases.push(Request { op: Op::Remove, path: Some("/./".into()), ..base.clone() });
    cases.push(Request { machine: "vm-57a93abc9c2f4af3ba5c11845d991912".into(), ..base.clone() });
    cases.push(Request { op: Op::Write, data_base64: Some("not base64!".into()), ..base.clone() });
    cases.push(Request {
        op: Op::Write,
        data_base64: Some(String::new()),
        mode: Some(0o10000),
        ..base.clone()
    });
    cases.push(Request { op: Op::Exec, command: Some("  ".into()), ..base.clone() });
    cases.push(Request { route: RouteChoice::Proxy, ..base });
    for case in &cases {
        assert_eq!(go(case, T0).0, Route::Proxy, "{case:?}");
    }
    assert_eq!(count(&seen, Seen::is_mint), 0);
    assert_eq!(count(&seen, Seen::is_exec_await), 0);
    // Each went to the cmux API's own route (the classic id to its own machine path).
    assert_eq!(count(&seen, |s| s.line.contains(" /v1/cloud/machines/")), cases.len());
}

#[test]
fn an_exec_the_provider_may_have_run_is_not_run_again_through_the_proxy() {
    let dir = tempfile::tempdir().unwrap();
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let (origin, seen) = fake(move |s| {
        if s.is_mint() {
            minted(&c.lock().unwrap())
        } else if s.is_exec_await() {
            (500, "{}".into())
        } else {
            proxy_reply()
        }
    });
    *cell.lock().unwrap() = origin.clone();
    let req = Request {
        command: Some("touch /tmp/once".into()),
        timeout_ms: Some(999_999),
        ..request(&origin, dir.path(), Op::Exec)
    };
    let (route, answer) = go(&req, T0);
    assert_eq!(
        (route, answer.status, answer.code.as_deref()),
        (Route::Direct, 502, Some("vm_unavailable"))
    );
    assert_eq!(count(&seen, Seen::is_proxy), 0);
    let log = seen.lock().unwrap();
    let exec = log.iter().find(|s| s.is_exec_await()).unwrap().json();
    assert_eq!(exec["timeoutMs"], 300_000, "capped at the provider's inline limit");
    assert!(exec["command"].as_str().unwrap().ends_with(" 1048576 'touch /tmp/once'"));
}

#[test]
fn proxy_refusals_pass_through_as_the_route_gave_them_without_the_credential() {
    let dir = tempfile::tempdir().unwrap();
    let (origin, _seen) = fake(|_| {
        (
            402,
            json!({ "error": "upgrade", "upgradeRequired": true, "echo": CREDENTIAL }).to_string(),
        )
    });
    let req = Request { route: RouteChoice::Proxy, ..request(&origin, dir.path(), Op::Read) };
    let (route, answer) = go(&req, T0);
    let answer = scrub(answer, CREDENTIAL);
    assert_eq!((route, answer.status), (Route::Proxy, 402));
    assert_eq!(answer.body["upgradeRequired"], true);
    assert!(!answer.body.to_string().contains(CREDENTIAL));
}

#[test]
fn the_cache_key_follows_the_person_across_refreshed_tokens() {
    let jwt = |sub: &str, n: u32| {
        let claims = URL_SAFE.encode(json!({ "sub": sub, "iat": n }).to_string());
        format!("e30.{claims}.sig{n}")
    };
    use base64::engine::general_purpose::URL_SAFE_NO_PAD as URL_SAFE;
    assert_eq!(session::subject(&jwt("user-1", 1)), session::subject(&jwt("user-1", 2)));
    assert_ne!(session::subject(&jwt("user-1", 1)), session::subject(&jwt("user-2", 1)));
    assert!(session::subject("opaque").starts_with("credential:"));
    assert!(!session::subject("opaque").contains("opaque"));
}

/// The file program end to end: the fake provider runs each exec here with bash and python3.
#[test]
fn files_round_trip_through_the_program_small_staged_and_ranged() {
    if !python_here() {
        eprintln!("skipped: no python3");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("machine");
    std::fs::create_dir(&root).unwrap();
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let (origin, seen) = fake(move |s| {
        if s.is_mint() {
            minted(&c.lock().unwrap())
        } else if s.is_exec_await() {
            run_here(s)
        } else {
            (599, "{}".into())
        }
    });
    *cell.lock().unwrap() = origin.clone();
    let cache = dir.path().join("cache");
    let at = |p: &str| format!("{}{p}", root.display());
    let base = request(&origin, &cache, Op::Stat);

    // Small (one exec), staged (over 1 MiB: chunks then a checked rename) and a ranged read back.
    for size in [1_000_000_usize, direct::STDIN_MAX * 5 + 17] {
        let data: Vec<u8> = (0..size).map(|i| (i * 31 % 251) as u8).collect();
        let path = at(&format!("/f{size}.bin"));
        let write = Request {
            op: Op::Write,
            path: Some(path.clone()),
            data_base64: Some(BASE64.encode(&data)),
            mode: Some(0o640),
            ..base.clone()
        };
        let (route, answer) = go(&write, T0);
        assert_eq!((route, answer.status), (Route::Direct, 200), "{answer:?}");
        assert_eq!(std::fs::read(&path).unwrap(), data);
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o640);
        let (route, mut answer) =
            go(&Request { op: Op::Read, path: Some(path.clone()), ..base.clone() }, T0);
        assert_eq!(answer.status, 200);
        let body = wire_body(route, &mut answer);
        assert_eq!(body["size"], size);
        assert_eq!(BASE64.decode(body["dataBase64"].as_str().unwrap()).unwrap(), data);
    }
    let leftovers: Vec<_> = std::fs::read_dir(&root)
        .unwrap()
        .filter_map(|e| e.ok())
        .filter(|e| e.file_name().to_string_lossy().starts_with(".cmux-write-"))
        .collect();
    assert!(leftovers.is_empty(), "no staging file is left behind");

    // A new file without a mode is 0600; an existing one keeps its mode.
    let path = at("/new.txt");
    go(
        &Request {
            op: Op::Write,
            path: Some(path.clone()),
            data_base64: Some(BASE64.encode("a")),
            ..base.clone()
        },
        T0,
    );
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
    go(
        &Request {
            op: Op::Write,
            path: Some(path.clone()),
            data_base64: Some(BASE64.encode("b")),
            ..base.clone()
        },
        T0,
    );
    assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o644);

    let (_, answer) = go(&Request { op: Op::Mkdir, path: Some(at("/d/e")), ..base.clone() }, T0);
    assert_eq!(answer.status, 200);
    if cfg!(target_os = "linux") {
        let (route, mut answer) =
            go(&Request { op: Op::Dir, path: Some(at("")), ..base.clone() }, T0);
        let body = wire_body(route, &mut answer);
        let names: Vec<&str> = body["entries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|e| e["name"].as_str().unwrap())
            .collect();
        assert!(names.contains(&"d") && names.contains(&"new.txt"), "{names:?}");
    }
    let (_, answer) = go(&Request { op: Op::Stat, path: Some(at("/d")), ..base.clone() }, T0);
    assert_eq!(answer.body["kind"], "directory");
    let (_, answer) = go(&Request { op: Op::Remove, path: Some(at("/d")), ..base.clone() }, T0);
    assert_eq!(answer.status, 200);
    let (route, answer) = go(&Request { op: Op::Read, path: Some(at("/d/e")), ..base.clone() }, T0);
    assert_eq!(
        (route, answer.status, answer.code.as_deref()),
        (Route::Direct, 404, Some("vm_file_not_found"))
    );
    let (_, answer) = go(&Request { op: Op::Read, path: Some(at("")), ..base.clone() }, T0);
    assert_eq!((answer.status, answer.code.as_deref()), (400, Some("vm_invalid_path")));

    let (route, answer) = go(
        &Request {
            op: Op::Exec,
            command: Some("printf hi; printf oops >&2; exit 3".into()),
            ..base
        },
        T0,
    );
    assert_eq!(route, Route::Direct);
    assert_eq!(answer.body, json!({ "exitCode": 3, "stdout": "hi", "stderr": "oops" }));
    assert_eq!(count(&seen, Seen::is_mint), 1, "one session for every call");
}

#[test]
fn a_path_the_work_user_may_not_write_goes_to_the_proxy() {
    if !python_here()
        || std::process::Command::new("id")
            .arg("-u")
            .output()
            .is_ok_and(|o| o.stdout.starts_with(b"0\n"))
    {
        eprintln!("skipped: no python3, or running as root");
        return;
    }
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let locked = dir.path().join("locked");
    std::fs::create_dir(&locked).unwrap();
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o500)).unwrap();
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let (origin, seen) = fake(move |s| {
        if s.is_mint() {
            minted(&c.lock().unwrap())
        } else if s.is_exec_await() {
            run_here(s)
        } else {
            proxy_reply()
        }
    });
    *cell.lock().unwrap() = origin.clone();
    let req = Request {
        op: Op::Write,
        path: Some(format!("{}/x", locked.display())),
        data_base64: Some(BASE64.encode("x")),
        ..request(&origin, &dir.path().join("cache"), Op::Write)
    };
    let (route, _) = go(&req, T0);
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o700)).unwrap();
    assert_eq!(route, Route::Proxy);
    let log = seen.lock().unwrap();
    let proxied = log.iter().find(|s| s.is_proxy()).unwrap();
    assert!(proxied.line.starts_with(&format!("POST /v1/cloud/machines/{VM}/fs/write ")));
    assert_eq!(proxied.json()["dataBase64"], BASE64.encode("x"));
}

#[test]
fn a_change_the_machine_may_have_made_is_not_made_again_through_the_proxy() {
    for (op, proxied) in [
        (Op::Write, false),
        (Op::Mkdir, false),
        (Op::Remove, false),
        (Op::Stat, true),
        (Op::Dir, true),
        (Op::Read, true),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let cell = Arc::new(Mutex::new(String::new()));
        let c = Arc::clone(&cell);
        let (origin, seen) = fake(move |s| {
            if s.is_mint() {
                minted(&c.lock().unwrap())
            } else if s.is_exec_await() {
                (500, "{}".into())
            } else {
                proxy_reply()
            }
        });
        *cell.lock().unwrap() = origin.clone();
        let req =
            Request { data_base64: Some(BASE64.encode("x")), ..request(&origin, dir.path(), op) };
        let (route, answer) = go(&req, T0);
        if proxied {
            assert_eq!((route, answer.status), (Route::Proxy, 200), "{op:?}");
        } else {
            assert_eq!(
                (route, answer.status, answer.code.as_deref()),
                (Route::Direct, 502, Some("vm_unavailable")),
                "{op:?}"
            );
            assert_eq!(count(&seen, Seen::is_proxy), 0, "{op:?}");
        }
    }
}

/// The fake machine replaces the file once, between a read's first and second chunk.
#[test]
fn a_read_never_mixes_two_versions_of_the_file() {
    if !python_here() {
        eprintln!("skipped: no python3");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("big.bin");
    let old: Vec<u8> = vec![1; direct::READ_CHUNK as usize + 17];
    let new: Vec<u8> = vec![2; direct::READ_CHUNK as usize + 5];
    std::fs::write(&path, &old).unwrap();
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let reads = Arc::new(Mutex::new(0_usize));
    let r = Arc::clone(&reads);
    let (target, replacement) = (path.clone(), new.clone());
    let (origin, _seen) = fake(move |s| {
        if s.is_mint() {
            return minted(&c.lock().unwrap());
        }
        if s.json()["command"].as_str().is_some_and(|c| c.contains(" read ")) {
            let mut n = r.lock().unwrap();
            *n += 1;
            if *n == 2 {
                let staged = target.with_extension("next");
                std::fs::write(&staged, &replacement).unwrap();
                std::fs::rename(&staged, &target).unwrap();
            }
        }
        run_here(s)
    });
    *cell.lock().unwrap() = origin.clone();
    let req = Request {
        path: Some(path.display().to_string()),
        ..request(&origin, &dir.path().join("cache"), Op::Read)
    };
    let (route, mut answer) = go(&req, T0);
    assert_eq!((route, answer.status), (Route::Direct, 200));
    let got = BASE64.decode(wire_body(route, &mut answer)["dataBase64"].as_str().unwrap()).unwrap();
    assert_eq!(got, new, "read again from the start: all of the new file, none of the old");
    assert!(*reads.lock().unwrap() >= 3);
}

/// Exercise the entire direct read and stdout encoder without a file-sized test buffer.
#[test]
fn a_large_read_spools_to_disk_and_streams_the_existing_wire_format() {
    use sha2::{Digest, Sha256};
    use std::io::{Seek, SeekFrom, Write};
    use std::os::unix::fs::MetadataExt;

    if !python_here() {
        eprintln!("skipped: no python3");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("large-\"file.bin");
    let size = 12 * 1024 * 1024 + 17_usize;
    let block: Vec<u8> = (0..65536).map(|i| (i % 251) as u8).collect();
    let mut source = std::fs::File::create(&path).unwrap();
    let mut expected = Sha256::new();
    for offset in (0..size).step_by(block.len()) {
        let bytes = &block[..block.len().min(size - offset)];
        source.write_all(bytes).unwrap();
        expected.update(bytes);
    }
    drop(source);
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let (origin, seen) =
        fake(move |s| if s.is_mint() { minted(&c.lock().unwrap()) } else { run_here(s) });
    *cell.lock().unwrap() = origin.clone();
    let request = Request {
        path: Some(path.display().to_string()),
        ..request(&origin, &dir.path().join("cache"), Op::Read)
    };
    let (route, mut answer) = go(&request, T0);
    assert_eq!((route, answer.status), (Route::Direct, 200));
    let Some(Spool::Bytes(stored)) = answer.file.as_mut() else {
        panic!("read bytes stay spooled until stdout consumes them");
    };
    assert!(stored.is_rolled(), "a read past the in-memory bound moves to a temporary file");
    let meta = stored.disk_file().unwrap().metadata().unwrap();
    assert_eq!(meta.nlink(), 0, "no named temporary file survives cancellation or process exit");
    assert_eq!(meta.mode() & 0o777, 0o600);
    assert_eq!(stored.seek(SeekFrom::End(0)).unwrap(), size as u64);
    assert!(answer.body.get("dataBase64").is_none(), "metadata carries no file-sized string");
    assert_eq!(count(&seen, Seen::is_exec_await), 4, "four bounded ranged reads");

    struct BoundedWriter {
        file: std::fs::File,
        largest: usize,
    }
    impl Write for BoundedWriter {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            assert!(bytes.len() <= 65536, "stdout must never receive a whole-file write");
            self.largest = self.largest.max(bytes.len());
            self.file.write(bytes)
        }
        fn flush(&mut self) -> std::io::Result<()> {
            self.file.flush()
        }
    }
    let mut wire = BoundedWriter { file: tempfile::tempfile().unwrap(), largest: 0 };
    write_line(&mut wire, route, &mut answer).unwrap();
    let mut prefix = vec![0; 1024];
    wire.file.rewind().unwrap();
    let n = wire.file.read(&mut prefix).unwrap();
    prefix.truncate(n);
    let marker = b"\"dataBase64\":\"";
    let start = prefix.windows(marker.len()).position(|w| w == marker).unwrap() + marker.len();
    let encoded_size = (size as u64).div_ceil(3) * 4;
    wire.file.seek(SeekFrom::Start(start as u64)).unwrap();
    let mut decoder =
        base64::read::DecoderReader::new((&mut wire.file).take(encoded_size), &BASE64);
    let mut actual = Sha256::new();
    let mut buffer = [0_u8; 65536];
    let mut received = 0;
    loop {
        let n = decoder.read(&mut buffer).unwrap();
        if n == 0 {
            break;
        }
        actual.update(&buffer[..n]);
        received += n;
    }
    assert_eq!(received, size);
    assert_eq!(actual.finalize(), expected.finalize());
    // Parse the envelope after skipping the content to verify escaping and legacy field names.
    wire.file.seek(SeekFrom::Start(start as u64 + encoded_size)).unwrap();
    let mut envelope = prefix[..start].to_vec();
    wire.file.read_to_end(&mut envelope).unwrap();
    let envelope: Value = serde_json::from_slice(&envelope).unwrap();
    assert_eq!(envelope["route"], "direct");
    assert_eq!(envelope["body"]["path"], request.path.unwrap());
    assert_eq!(envelope["body"]["size"], size);
    assert_eq!(envelope["body"]["dataBase64"], "");
    eprintln!("payload_bytes={size}, largest_stdout_write={}", wire.largest);
}

#[test]
fn a_command_of_several_mib_runs_whole_through_the_direct_route() {
    if !python_here() {
        eprintln!("skipped: no python3");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    // Freestyle's limits as the machine has them: one argument of at most 128 KiB, a stdin of
    // at most 1 MiB.
    let (origin, seen) = fake(move |s| {
        if s.is_mint() {
            return minted(&c.lock().unwrap());
        }
        if !s.is_exec_await() {
            return (599, "{}".into());
        }
        let body = s.json();
        let stdin = body
            .get("stdin")
            .and_then(Value::as_str)
            .map_or(0, |b| BASE64.decode(b).unwrap().len());
        if body["command"].as_str().unwrap().len() > 128 * 1024 || stdin > direct::STDIN_MAX {
            return (400, json!({ "error": "too large" }).to_string());
        }
        run_here(s)
    });
    *cell.lock().unwrap() = origin.clone();
    let mut payload = String::new();
    let mut n: u64 = 3;
    while payload.len() < 5 * 1024 * 1024 {
        n = n.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        payload.push_str(&format!("word{} ", n % 1_000_003));
        if n.is_multiple_of(7) {
            payload.push('\n');
        }
    }
    let out = dir.path().join("got");
    let command = format!("printf '%s' '{payload}' > '{}' && echo done", out.display());
    let req =
        Request { command: Some(command), ..request(&origin, &dir.path().join("cache"), Op::Exec) };
    let (route, answer) = go(&req, T0);
    assert_eq!((route, answer.status), (Route::Direct, 200), "{:?}", answer.body);
    assert_eq!(answer.body["exitCode"], 0, "{:?}", answer.body);
    assert_eq!(answer.body["stdout"], "done\n");
    assert_eq!(std::fs::read(&out).unwrap(), payload.as_bytes());
    // Staged in pieces, then run from a file that is gone once the command started.
    let log = seen.lock().unwrap();
    let runs: Vec<String> = log
        .iter()
        .filter(|s| s.is_exec_await())
        .map(|s| s.json()["command"].as_str().unwrap().to_owned())
        .filter(|c| c.contains("exec bash /dev/fd/3"))
        .collect();
    assert_eq!(runs.len(), 1);
    let staged = runs[0].split("/tmp/.cmux-exec-").nth(1).unwrap();
    let staged: String = staged.chars().take_while(char::is_ascii_alphanumeric).collect();
    assert!(!std::path::Path::new(&format!("/tmp/.cmux-exec-{staged}")).exists());
    assert!(log.iter().filter(|s| s.is_exec_await()).count() > 6, "the command went in pieces");
}

#[test]
fn directories_beyond_count_and_byte_caps_keep_every_entry() {
    if !cfg!(target_os = "linux") || !python_here() {
        eprintln!("skipped: no python3");
        return;
    }
    for (count_entries, prefix) in [(10_257, String::new()), (11_050, "\u{1}".repeat(60))] {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("listing");
        std::fs::create_dir(&root).unwrap();
        let names: std::collections::BTreeSet<_> =
            (0..count_entries).map(|n| format!("{prefix}{n:06}")).collect();
        for name in &names {
            std::fs::write(root.join(name), []).unwrap();
        }
        let cell = Arc::new(Mutex::new(String::new()));
        let c = Arc::clone(&cell);
        let (origin, seen) =
            fake(move |s| if s.is_mint() { minted(&c.lock().unwrap()) } else { run_here(s) });
        *cell.lock().unwrap() = origin.clone();
        let request = Request {
            path: Some(root.display().to_string()),
            ..request(&origin, &dir.path().join("cache"), Op::Dir)
        };
        let (route, mut answer) = go(&request, T0);
        assert_eq!((route, answer.status), (Route::Direct, 200), "{answer:?}");
        let body = wire_body(route, &mut answer);
        let entries = body["entries"].as_array().unwrap();
        assert_eq!(entries.len(), count_entries);
        let actual: std::collections::BTreeSet<_> =
            entries.iter().map(|e| e["name"].as_str().unwrap().to_owned()).collect();
        assert_eq!(actual, names);
        if !prefix.is_empty() {
            assert!(body.to_string().len() > 4 * 1024 * 1024);
        }
        assert!(count(&seen, Seen::is_exec_await) > 1, "bounded provider pages");
        assert_eq!(count(&seen, Seen::is_proxy), 0);
        let page = |cursor: &str| {
            let command = direct::fs_command("dir", root.to_str().unwrap(), &[cursor.to_owned()]);
            assert!(command.len() < 64 * 1024);
            std::process::Command::new("bash").args(["-c", &command]).output().unwrap()
        };
        let first = page("");
        assert!(first.status.success());
        assert!(first.stdout.len() <= directory::PAGE_BYTES as usize + 4096);
        let first: Value = serde_json::from_slice(&first.stdout).unwrap();
        let cursor = first["nextCursor"].as_str().unwrap();
        assert_eq!(page(cursor).stdout, page(cursor).stdout, "a cursor replays the same page");
        std::fs::write(root.join("new-entry"), []).unwrap();
        assert_eq!(page(cursor).status.code(), Some(directory::CHANGED));
    }
}

#[test]
fn a_changed_directory_never_emits_a_partial_success() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let dir = tempfile::tempdir().unwrap();
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let pages = AtomicUsize::new(0);
    let (origin, seen) = fake(move |s| {
        if s.is_mint() {
            minted(&c.lock().unwrap())
        } else if s.is_exec_await() && pages.fetch_add(1, Ordering::SeqCst) == 0 {
            (
                200,
                json!({"statusCode": 0, "stderr": "", "stdout":
                    json!({"entries": [{"name": "first"}], "nextCursor": "resume"}).to_string()
                })
                .to_string(),
            )
        } else {
            (200, json!({"statusCode": 51, "stdout": "", "stderr": ""}).to_string())
        }
    });
    *cell.lock().unwrap() = origin.clone();
    let (route, mut answer) = go(&request(&origin, dir.path(), Op::Dir), T0);
    assert_eq!((route, answer.status), (Route::Direct, 409));
    assert_eq!(answer.code.as_deref(), Some("vm_directory_changed"));
    assert!(answer.file.is_none(), "discard the incomplete spool");
    let body = wire_body(route, &mut answer);
    assert!(body.get("entries").is_none());
    assert!(body["error"]["message"].as_str().unwrap().contains("restart"));
    assert_eq!(count(&seen, Seen::is_proxy), 0);
}

#[test]
fn directory_json_spools_preserve_empty_lists_and_bound_output_writes() {
    use std::io::{Seek as _, Write as _};
    struct Bounded(Vec<u8>);
    impl std::io::Write for Bounded {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            assert!(bytes.len() <= 65536);
            self.0.extend_from_slice(bytes);
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    for size in [0, 2 * 1024 * 1024] {
        let mut file = private_spool().unwrap();
        file.write_all(b"{\"entries\":[").unwrap();
        for n in 0..size / 16 {
            if n > 0 {
                file.write_all(b",").unwrap();
            }
            file.write_all(b"{\"name\":\"item\"}").unwrap();
        }
        file.write_all(b"]}").unwrap();
        file.rewind().unwrap();
        let mut answer = Answer {
            status: 200,
            code: None,
            body: Value::Null,
            file: Some(Spool::Json(file)),
            backend_diagnostics: None,
        };
        let mut output = Bounded(Vec::new());
        write_line(&mut output, Route::Direct, &mut answer).unwrap();
        let value: Value = serde_json::from_slice(&output.0).unwrap();
        assert_eq!(value["body"]["entries"].as_array().unwrap().len(), size / 16);
    }
}

// MARK: review follow-ups (#37350)

/// A server that answers every request with `head` and then `body`, then closes.
fn raw(head: &'static str, body: &'static str) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut chunk = [0_u8; 65536];
            let _ = stream.read(&mut chunk);
            let _ = stream.write_all(head.as_bytes());
            let _ = stream.write_all(body.as_bytes());
        }
    });
    origin
}

#[test]
fn a_cut_off_or_malformed_2xx_proxy_answer_is_a_failure_not_a_null_body() {
    let dir = tempfile::tempdir().unwrap();
    let cut = raw(
        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 100\r\n\r\n",
        "{\"ok\"",
    );
    let req = Request { route: RouteChoice::Proxy, ..request(&cut, dir.path(), Op::Stat) };
    let (route, answer) = go(&req, T0);
    assert_eq!(
        (route, answer.status, answer.code.as_deref()),
        (Route::Proxy, 0, Some("transport"))
    );

    let (malformed, _seen) = fake(|_| (200, "not json".into()));
    let req = Request { route: RouteChoice::Proxy, ..request(&malformed, dir.path(), Op::Stat) };
    let (route, answer) = go(&req, T0);
    assert_eq!((route, answer.status, answer.code.as_deref()), (Route::Proxy, 0, Some("decoding")));

    let (empty, _seen) = fake(|_| (200, String::new()));
    let req = Request { route: RouteChoice::Proxy, ..request(&empty, dir.path(), Op::Remove) };
    let (_, answer) = go(&req, T0);
    assert_eq!((answer.status, answer.body), (200, Value::Null), "an empty 2xx stays one");

    let (refused, _seen) = fake(|_| (502, "<html>bad gateway</html>".into()));
    let req = Request { route: RouteChoice::Proxy, ..request(&refused, dir.path(), Op::Stat) };
    let (_, answer) = go(&req, T0);
    assert_eq!(answer.status, 502, "a refusal keeps its status whatever its body");
}

#[test]
fn a_direct_read_past_max_bytes_stops_at_its_first_chunk() {
    if !python_here() {
        eprintln!("skipped: no python3");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("big.bin");
    std::fs::write(&path, vec![7_u8; direct::READ_CHUNK as usize * 2 + 3]).unwrap();
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let (origin, seen) =
        fake(move |s| if s.is_mint() { minted(&c.lock().unwrap()) } else { run_here(s) });
    *cell.lock().unwrap() = origin.clone();
    let req = Request {
        path: Some(path.display().to_string()),
        max_bytes: Some(1024),
        ..request(&origin, &dir.path().join("cache"), Op::Read)
    };
    let (route, answer) = go(&req, T0);
    assert_eq!((route, answer.code.as_deref()), (Route::Direct, Some("too_large")), "{answer:?}");
    assert!(answer.file.is_none());
    assert_eq!(count(&seen, Seen::is_exec_await), 1, "one chunk read, then refused");
    assert_eq!(count(&seen, Seen::is_proxy), 0);
}

#[test]
fn a_direct_listing_past_max_bytes_is_refused_while_it_is_listed() {
    if !cfg!(target_os = "linux") || !python_here() {
        eprintln!("skipped: no python3");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("listing");
    std::fs::create_dir(&root).unwrap();
    for n in 0..200 {
        std::fs::write(root.join(format!("{n:06}")), []).unwrap();
    }
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let (origin, seen) =
        fake(move |s| if s.is_mint() { minted(&c.lock().unwrap()) } else { run_here(s) });
    *cell.lock().unwrap() = origin.clone();
    let req = Request {
        path: Some(root.display().to_string()),
        max_bytes: Some(2048),
        ..request(&origin, &dir.path().join("cache"), Op::Dir)
    };
    let (route, answer) = go(&req, T0);
    assert_eq!((route, answer.code.as_deref()), (Route::Direct, Some("too_large")), "{answer:?}");
    assert!(answer.file.is_none());
    assert_eq!(count(&seen, Seen::is_proxy), 0);
    let whole = Request { max_bytes: None, ..req };
    let (_, answer) = go(&whole, T0);
    assert_eq!(answer.status, 200, "without a limit the same listing is whole");
}

// MARK: review follow-ups (#37526)

#[test]
fn a_listing_exactly_at_max_bytes_is_whole_and_one_byte_under_is_refused() {
    if !cfg!(target_os = "linux") || !python_here() {
        eprintln!("skipped: no python3");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("listing");
    std::fs::create_dir(&root).unwrap();
    for n in 0..40 {
        std::fs::write(root.join(format!("{n:06}")), []).unwrap();
    }
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let (origin, _seen) =
        fake(move |s| if s.is_mint() { minted(&c.lock().unwrap()) } else { run_here(s) });
    *cell.lock().unwrap() = origin.clone();
    let base = Request {
        path: Some(root.display().to_string()),
        ..request(&origin, &dir.path().join("cache"), Op::Dir)
    };
    let size = |answer: &mut Answer| match answer.file.as_mut() {
        Some(Spool::Json(file)) => file.seek(std::io::SeekFrom::End(0)).unwrap(),
        other => panic!("no listing: {other:?}"),
    };
    let (_, mut whole) = go(&base, T0);
    let exact = size(&mut whole);
    let (_, mut at) = go(&Request { max_bytes: Some(exact), ..base.clone() }, T0);
    assert_eq!((at.status, size(&mut at)), (200, exact), "exactly the limit is whole");
    let (_, under) = go(&Request { max_bytes: Some(exact - 1), ..base.clone() }, T0);
    assert_eq!(under.code.as_deref(), Some("too_large"));
    let (_, tiny) = go(&Request { max_bytes: Some(13), ..base }, T0);
    assert_eq!(tiny.code.as_deref(), Some("too_large"), "not even the wrapper fits");
}

/// Freestyle as it answers an exec that outlives its edge: held open with no background header,
/// the edge cuts it (524; production 2026-11-21 cut a 290 s exec-await after about 125 s); with
/// `x-freestyle-background-after-secs` it answers 202 and the stored answer is polled.
fn long_exec(origin: &Arc<Mutex<String>>, polls: &Arc<Mutex<usize>>, s: &Seen) -> Reply {
    if s.is_mint() {
        return minted(&origin.lock().unwrap());
    }
    if s.is_exec_await() {
        if !s.headers.contains("x-freestyle-background-after-secs: 60") {
            return (524, "error code: 524".into());
        }
        return (202, json!({ "requestId": "bg-1", "status": "pending" }).to_string());
    }
    if s.line.starts_with("GET /v5/background-requests/bg-1 ") {
        let mut n = polls.lock().unwrap();
        *n += 1;
        return if *n < 2 {
            (202, json!({ "requestId": "bg-1", "status": "pending" }).to_string())
        } else {
            (200, json!({ "statusCode": 0, "stdout": "done\n", "stderr": "" }).to_string())
        };
    }
    proxy_reply()
}

#[test]
fn a_command_longer_than_the_provider_edge_holds_a_request_runs_as_a_background_request() {
    let dir = tempfile::tempdir().unwrap();
    let cell = Arc::new(Mutex::new(String::new()));
    let polls = Arc::new(Mutex::new(0));
    let (c, p) = (Arc::clone(&cell), Arc::clone(&polls));
    let (origin, seen) = fake(move |s| long_exec(&c, &p, s));
    *cell.lock().unwrap() = origin.clone();
    let req = Request {
        command: Some("sleep 200; echo done".into()),
        timeout_ms: Some(290_000),
        ..request(&origin, dir.path(), Op::Exec)
    };
    let (route, mut answer) = go(&req, T0);
    assert_eq!((route, answer.status), (Route::Direct, 200));
    let body = wire_body(route, &mut answer);
    assert_eq!((body["exitCode"].clone(), body["stdout"].clone()), (json!(0), json!("done\n")));
    assert_eq!(count(&seen, Seen::is_proxy), 0, "a command that may have run never goes twice");
    let log = seen.lock().unwrap();
    let polled: Vec<&Seen> =
        log.iter().filter(|s| s.line.starts_with("GET /v5/background-requests/")).collect();
    assert_eq!(polled.len(), 2);
    assert!(
        polled
            .iter()
            .all(|s| s.headers.contains(&format!("x-freestyle-identity-access-token: {TOKEN}")))
    );
    assert!(
        polled.iter().all(|s| !s.headers.contains("authorization:")),
        "never the cmux credential"
    );
}

/// Rebake 45960390204 (2026-11-27): Freestyle answered 503 to every poll for 9 min while the
/// command ran on. Five failed polls in a row lost it; failures now back off and keep polling.
#[test]
fn a_provider_overload_is_waited_out_and_the_stored_answer_read() {
    let dir = tempfile::tempdir().unwrap();
    let cell = Arc::new(Mutex::new(String::new()));
    let polls = Arc::new(Mutex::new(0usize));
    let (c, p) = (Arc::clone(&cell), Arc::clone(&polls));
    let (origin, seen) = fake(move |s| {
        if s.is_mint() {
            minted(&c.lock().unwrap())
        } else if s.is_exec_await() {
            (202, json!({ "requestId": "bg-3" }).to_string())
        } else if s.line.starts_with("GET /v5/background-requests/bg-3 ") {
            let mut n = p.lock().unwrap();
            *n += 1;
            if *n <= 9 {
                (503, "{}".into())
            } else {
                (200, json!({ "statusCode": 0, "stdout": "ran\n", "stderr": "" }).to_string())
            }
        } else {
            proxy_reply()
        }
    });
    *cell.lock().unwrap() = origin.clone();
    let req = Request {
        command: Some("sleep 200; echo ran".into()),
        timeout_ms: Some(290_000),
        ..request(&origin, dir.path(), Op::Exec)
    };
    let (route, mut answer) = go(&req, T0);
    assert_eq!((route, answer.status), (Route::Direct, 200));
    let body = wire_body(route, &mut answer);
    assert_eq!(body["stdout"], json!("ran\n"));
    assert_eq!(*polls.lock().unwrap(), 10);
    assert_eq!(count(&seen, Seen::is_proxy), 0, "a command that may have run never goes twice");
}

#[test]
fn a_background_exec_whose_answer_never_comes_is_reported_as_maybe_run() {
    let dir = tempfile::tempdir().unwrap();
    let cell = Arc::new(Mutex::new(String::new()));
    let c = Arc::clone(&cell);
    let (origin, seen) = fake(move |s| {
        if s.is_mint() {
            minted(&c.lock().unwrap())
        } else if s.is_exec_await() {
            (202, json!({ "requestId": "bg-2" }).to_string())
        } else if s.line.starts_with("GET /v5/background-requests/") {
            (503, "{}".into())
        } else {
            proxy_reply()
        }
    });
    *cell.lock().unwrap() = origin.clone();
    let req = Request {
        // The shortest exec: polls past its deadline (1 s + 15 s) only while within the outage window.
        command: Some("touch /tmp/once".into()),
        timeout_ms: Some(1_000),
        ..request(&origin, dir.path(), Op::Exec)
    };
    let (route, answer) = go(&req, T0);
    assert_eq!(
        (route, answer.status, answer.code.as_deref()),
        (Route::Direct, 502, Some("vm_unavailable"))
    );
    assert_eq!(count(&seen, Seen::is_proxy), 0);
}

/// A paused machine: every read and send first answers "not running; start it first". The resume
/// wakes it, and the same operation then answers, so no caller sees the refusal.
#[test]
fn a_paused_machine_is_resumed_and_the_read_and_the_send_then_answer() {
    let dir = tempfile::tempdir().unwrap();
    let awake = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let polls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let (flag, count) = (Arc::clone(&awake), Arc::clone(&polls));
    let (origin, seen) = fake(move |s| {
        use std::sync::atomic::Ordering::SeqCst;
        if s.line.starts_with(&format!("POST /v1/machines/{VM}/resume ")) {
            return (200, json!({"id": VM, "status": "running"}).to_string());
        }
        // The machine needs two asks after the resume to come up.
        if flag.load(SeqCst) || count.fetch_add(1, SeqCst) >= 3 {
            flag.store(true, SeqCst);
            return proxy_reply();
        }
        (
            409,
            json!({"ok": false, "error": {"code": "vm_not_running",
                "message": "the machine is not running; start it first"}})
            .to_string(),
        )
    });
    let steps = Arc::new(Mutex::new(Vec::<String>::new()));
    for op in [Op::Read, Op::Exec] {
        awake.store(false, std::sync::atomic::Ordering::SeqCst);
        polls.store(0, std::sync::atomic::Ordering::SeqCst);
        let req = Request {
            route: RouteChoice::Proxy,
            command: Some("echo hi".into()),
            ..request(&origin, dir.path(), op)
        };
        let log = Arc::clone(&steps);
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let policy = Resume {
            budget: std::time::Duration::from_secs(20),
            poll: std::time::Duration::from_millis(20),
        };
        let started = std::time::Instant::now();
        let (route, answer) =
            runtime.block_on(perform_with(&client(), &req, || T0, policy, &move |step| {
                log.lock().unwrap().push(step.to_owned());
            }));
        assert_eq!((route, answer.status), (Route::Proxy, 200), "{op:?}: {answer:?}");
        assert!(started.elapsed() < std::time::Duration::from_secs(20));
    }
    let steps = steps.lock().unwrap();
    assert_eq!(steps.iter().filter(|s| s.contains("resuming")).count(), 2);
    assert_eq!(steps.iter().filter(|s| s.contains("running again")).count(), 2);
    let resumes = seen.lock().unwrap().iter().filter(|s| s.line.contains("/resume ")).count();
    assert_eq!(resumes, 2, "one resume per paused operation, not one per ask");
}

/// A machine that never wakes ends as the refusal after the budget, not a hang.
#[test]
fn a_machine_that_stays_paused_ends_as_the_refusal_after_the_budget() {
    let dir = tempfile::tempdir().unwrap();
    let (origin, _seen) = fake(|s| {
        if s.line.contains("/resume ") {
            return (200, "{}".into());
        }
        (409, json!({"error": {"code": "cloud.machine.paused", "message": "paused"}}).to_string())
    });
    let req = Request { route: RouteChoice::Proxy, ..request(&origin, dir.path(), Op::Read) };
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let policy = Resume {
        budget: std::time::Duration::from_millis(200),
        poll: std::time::Duration::from_millis(20),
    };
    let (_, answer) = runtime.block_on(perform_with(&client(), &req, || T0, policy, &|_| {}));
    assert_eq!(answer.status, 409);
}

/// A machine still waking when the caller's wait ends: the platform's exec route holds the ask
/// for the wake, then refuses "not running". The resume and its asks again stop when the next ask
/// could not answer inside `answer_within_ms`, so the app gets that refusal (which its callers
/// resume on) before its own bound, never "cmux did not answer" ("Couldn't reach cmux Cloud",
/// `chat.settings_refused`, hq#39915).
#[test]
fn a_machine_still_waking_answers_its_refusal_inside_the_callers_wait() {
    let dir = tempfile::tempdir().unwrap();
    let (origin, seen) = fake(|s| {
        if s.line.contains("/resume ") {
            return (200, json!({"id": VM, "status": "starting"}).to_string());
        }
        // The route's wake hold.
        std::thread::sleep(std::time::Duration::from_millis(300));
        (
            409,
            json!({"ok": false, "error": {"code": "vm_not_running",
                "message": "the machine is not running; start it first"}})
            .to_string(),
        )
    });
    let req = Request {
        route: RouteChoice::Proxy,
        command: Some("echo hi".into()),
        answer_within_ms: Some(1_000),
        ..request(&origin, dir.path(), Op::Exec)
    };
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let policy = Resume {
        budget: std::time::Duration::from_secs(150),
        poll: std::time::Duration::from_millis(100),
    };
    let started = std::time::Instant::now();
    let (_, answer) = runtime.block_on(perform_with(&client(), &req, || T0, policy, &|_| {}));
    assert_eq!(answer.status, 409, "{answer:?}");
    assert!(machine_asleep(&answer), "the machine's own refusal: {answer:?}");
    // Well inside the app's own bound past `answer_within_ms` (its 30 s margin; 2 s here).
    assert!(started.elapsed() < std::time::Duration::from_secs(2), "{:?}", started.elapsed());
    let seen = seen.lock().unwrap();
    assert_eq!(seen.iter().filter(|s| s.line.contains("/resume ")).count(), 1);
    // The first ask (300 ms), one more that fits (100 ms + 300 ms), none that would end past 1 s.
    assert_eq!(seen.iter().filter(|s| !s.line.contains("/resume ")).count(), 2);
}

/// With room in the caller's wait, a paused machine is still woken and the exec answers.
#[test]
fn a_machine_that_wakes_inside_the_callers_wait_answers() {
    let dir = tempfile::tempdir().unwrap();
    let asks = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let count = Arc::clone(&asks);
    let (origin, _seen) = fake(move |s| {
        if s.line.contains("/resume ") {
            return (200, json!({"id": VM, "status": "starting"}).to_string());
        }
        if count.fetch_add(1, std::sync::atomic::Ordering::SeqCst) >= 2 {
            return proxy_reply();
        }
        (409, json!({"error": {"code": "vm_not_running", "message": "start it first"}}).to_string())
    });
    let req = Request {
        route: RouteChoice::Proxy,
        command: Some("echo hi".into()),
        answer_within_ms: Some(10_000),
        ..request(&origin, dir.path(), Op::Exec)
    };
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let policy = Resume {
        budget: std::time::Duration::from_secs(150),
        poll: std::time::Duration::from_millis(20),
    };
    let (_, answer) = runtime.block_on(perform_with(&client(), &req, || T0, policy, &|_| {}));
    assert_eq!(answer.status, 200, "{answer:?}");
}

#[test]
fn a_small_spool_stays_in_memory_and_a_large_one_is_an_unnamed_private_file() {
    use std::io::{Read as _, Seek as _, SeekFrom, Write as _};
    use std::os::unix::fs::MetadataExt as _;
    let mut small = private_spool().unwrap();
    small.write_all(&[7; 64 * 1024]).unwrap();
    assert!(!small.is_rolled(), "a 64 KiB read makes no temporary file");
    small.set_len(10).unwrap();
    small.rewind().unwrap();
    let mut back = Vec::new();
    small.read_to_end(&mut back).unwrap();
    assert_eq!(back, vec![7; 10]);

    let mut large = private_spool().unwrap();
    large.write_all(b"head").unwrap();
    large.write_all(&vec![7; SPOOL_IN_MEMORY]).unwrap();
    assert!(large.is_rolled());
    let meta = large.disk_file().unwrap().metadata().unwrap();
    assert_eq!(meta.len(), SPOOL_IN_MEMORY as u64 + 4);
    assert_eq!(meta.nlink(), 0, "no named temporary file survives cancellation or process exit");
    assert_eq!(meta.mode() & 0o777, 0o600);
    large.seek(SeekFrom::Start(0)).unwrap();
    let mut head = [0; 4];
    large.read_exact(&mut head).unwrap();
    assert_eq!(&head, b"head", "what was in memory moved with it");

    let mut disk = SpoolFile::new(0).unwrap();
    assert!(disk.is_rolled(), "a bound of 0 always spools to disk");
    disk.write_all(b"x").unwrap();
}
