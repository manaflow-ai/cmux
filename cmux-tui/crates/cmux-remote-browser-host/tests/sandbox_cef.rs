//! The remote browser host runs its Chromium helpers sandboxed, the way
//! Chrome does, and pages still load and paint (cmuxterm-hq
//! docs/security/chrome-parity.md, "Sandboxed remote/headless Chromium
//! processes"; before, rb_shim.mm set `settings.no_sandbox = true`).
//! macOS, on the fleet (scripts/ci/cmux-remote-browser-host-build.sh runs it
//! with CEF_PATH set):
//!
//! - an http page loads through the network service and its script runs in
//!   the renderer (the page server sees the script's request);
//! - a viewer gets frames of it (the GPU process paints);
//! - the renderer and GPU processes carry `--seatbelt-client` and no
//!   sandbox-weakening switch, and the kernel reports them sandboxed
//!   (`sandbox_check`), while the browser process itself is not.
#![cfg(target_os = "macos")]

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpListener};
use std::process::{Command, Stdio};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

#[path = "common/bundle.rs"]
mod common_bundle;
use common_bundle::bundle;

/// Switches that turn a helper's sandbox off (the shim's filter,
/// command_line_switches.h, has the full list).
const WEAKENING: &[&str] = &[
    "--no-sandbox",
    "--disable-gpu-sandbox",
    "--disable-renderer-sandbox",
    "--single-process",
    "--in-process-gpu",
    "--no-zygote",
];

unsafe extern "C" {
    /// libsystem_sandbox: 1 when `pid` runs under a Seatbelt profile.
    fn sandbox_check(
        pid: libc::pid_t,
        operation: *const libc::c_char,
        filter: libc::c_int,
        ...
    ) -> libc::c_int;
}

fn sandboxed(pid: u32) -> bool {
    // SAFETY: a null operation with SANDBOX_FILTER_NONE (0) asks only
    // whether the process is sandboxed.
    unsafe { sandbox_check(pid as libc::pid_t, std::ptr::null(), 0) == 1 }
}

type Seen = Arc<(Mutex<Vec<String>>, Condvar)>;

/// A loopback HTTP server: `/page` is a page whose script requests
/// `/script-ran`; it records every path it serves.
fn serve_pages(seen: Seen) -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for conn in listener.incoming() {
            let Ok(mut conn) = conn else { continue };
            let seen = seen.clone();
            std::thread::spawn(move || {
                let mut reader = BufReader::new(conn.try_clone().unwrap());
                let mut first = String::new();
                if reader.read_line(&mut first).is_err() {
                    return;
                }
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).unwrap_or(0) == 0 || line == "\r\n" {
                        break;
                    }
                }
                let path = first.split_whitespace().nth(1).unwrap_or("/").to_string();
                let body = "<html><body style='margin:0;background:#1f7a3a'>sandboxed\
                    <script>fetch('/script-ran').then(()=>{document.title='ready'})</script>\
                    </body></html>";
                let _ = write!(
                    conn,
                    "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\n\
                     Cache-Control: no-store\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                let (lock, cv) = &*seen;
                lock.lock().unwrap().push(path);
                cv.notify_all();
            });
        }
    });
    port
}

fn wait_seen(seen: &Seen, path: &str, within: Duration) {
    let (lock, cv) = &**seen;
    let until = Instant::now() + within;
    let mut guard = lock.lock().unwrap();
    while !guard.iter().any(|p| p == path) {
        let left = until.saturating_duration_since(Instant::now());
        assert!(!left.is_zero(), "the page server never saw {path}: {guard:?}");
        guard = cv.wait_timeout(guard, left).unwrap().0;
    }
}

/// (pid, command line) of `root` and every process below it (ps, read only).
fn tree(root: u32) -> Vec<(u32, String)> {
    let out = Command::new("/bin/ps").args(["-A", "-ww", "-o", "pid=,ppid=,args="]).output();
    let text = String::from_utf8_lossy(&out.expect("ps").stdout).into_owned();
    let rows: Vec<(u32, u32, String)> = text
        .lines()
        .filter_map(|l| {
            let l = l.trim_start();
            let (pid, rest) = l.split_once(char::is_whitespace)?;
            let rest = rest.trim_start();
            let (ppid, args) = rest.split_once(char::is_whitespace)?;
            Some((pid.parse().ok()?, ppid.parse().ok()?, args.trim_start().to_string()))
        })
        .collect();
    let mut pids = vec![root];
    let mut grew = true;
    while grew {
        grew = false;
        for (pid, ppid, _) in &rows {
            if pids.contains(ppid) && !pids.contains(pid) {
                pids.push(*pid);
                grew = true;
            }
        }
    }
    rows.into_iter().filter(|(pid, _, _)| pids.contains(pid)).map(|(p, _, a)| (p, a)).collect()
}

fn process_type(args: &str) -> Option<&str> {
    args.split_whitespace().find_map(|a| a.strip_prefix("--type="))
}

#[test]
fn the_hosts_renderer_and_gpu_run_sandboxed_and_pages_still_load_and_paint() {
    let dir = std::env::temp_dir().join(format!("rb-sandbox-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let host = bundle(&dir);

    let seen: Seen = Arc::default();
    let port = serve_pages(seen.clone());
    let url = format!("http://127.0.0.1:{port}/page");
    let secret = "rb-sandbox-test-secret-0123456789abcdef";
    let mut child = Command::new(&host)
        .args(["--serve", "--lifeline", "--listen", "127.0.0.1:0", "--url", &url])
        .env("CMUX_RB_CACHE_DIR", dir.join("cache"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("host");
    let mut stdin = child.stdin.take().unwrap();
    writeln!(stdin, "{secret}").unwrap();
    stdin.flush().unwrap();
    let mut stdout = BufReader::new(child.stdout.take().unwrap());
    let addr: SocketAddr = loop {
        let mut line = String::new();
        assert!(stdout.read_line(&mut line).unwrap_or(0) > 0, "the host quit before listening");
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&line)
            && let Some(a) = v["listening"].as_str()
        {
            break a.parse().expect("listening address");
        }
    };
    // Keep reading the host's stdout so it never blocks on a full pipe.
    std::thread::spawn(move || {
        let mut sink = Vec::new();
        let _ = stdout.read_to_end(&mut sink);
    });

    // The tab exists once a viewer opens it: frames prove the GPU process
    // paints under its sandbox.
    let plan = cmux_remote_browser_host::probe::Plan {
        keys: 0,
        idle_ms: 500,
        settle_ms: 1500,
        ..Default::default()
    };
    let probe_dir = dir.join("probe");
    let report = cmux_remote_browser_host::probe::run(addr, &probe_dir, plan, Some(secret));
    assert!(report.error.is_none(), "probe: {:?}", report.error);
    assert!(report.frames > 0, "the viewer got no frames of the page");
    // The page came over http (the network service works sandboxed) and its
    // script ran (the renderer works sandboxed).
    wait_seen(&seen, "/page", Duration::from_secs(30));
    wait_seen(&seen, "/script-ran", Duration::from_secs(30));

    let procs = tree(child.id());
    for (pid, args) in &procs {
        let kind = process_type(args).unwrap_or("browser");
        let seatbelt = args.contains("--seatbelt-client=");
        eprintln!(
            "pid {pid} type={kind} seatbelt_client={seatbelt} sandbox_check={}",
            sandboxed(*pid)
        );
        for weak in WEAKENING {
            assert!(
                !args.split_whitespace().any(|a| a == *weak || a.starts_with(&format!("{weak}="))),
                "pid {pid} ({kind}) runs with {weak}: {args}"
            );
        }
    }
    let browser = procs.iter().find(|(pid, _)| *pid == child.id()).expect("the host process");
    assert!(
        !sandboxed(browser.0),
        "sandbox_check calls the unsandboxed browser process sandboxed: it proves nothing"
    );
    for kind in ["renderer", "gpu-process"] {
        let of_kind: Vec<_> = procs.iter().filter(|(_, a)| process_type(a) == Some(kind)).collect();
        assert!(!of_kind.is_empty(), "no {kind} process under the host: {procs:#?}");
        for (pid, args) in of_kind {
            assert!(
                args.contains("--seatbelt-client="),
                "{kind} {pid} has no --seatbelt-client: {args}"
            );
            assert!(sandboxed(*pid), "{kind} {pid} is not sandboxed (sandbox_check)");
        }
    }

    // The lifeline: end of stdin quits the host and its helpers.
    drop(stdin);
    let pid = child.id();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(child.wait());
    });
    if rx.recv_timeout(Duration::from_secs(30)).is_err() {
        // SAFETY: our own child, still unreaped (its waiter has not returned).
        unsafe { libc::kill(pid as libc::pid_t, libc::SIGKILL) };
        panic!("the host did not quit at the lifeline's end");
    }
    let _ = std::fs::remove_dir_all(&dir);
}
