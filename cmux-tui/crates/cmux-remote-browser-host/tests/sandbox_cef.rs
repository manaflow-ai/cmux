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
//!
//! Both layouts the host ships in: a standalone app with its own CEF copy,
//! whose helpers are copies of the host binary (rb_shim_run), and the DEV
//! app's embed, whose helpers run the small cmux-rb-host-helper
//! (rb_host_helper_main.mm) and whose framework is a symlink to the outer
//! app's (embed-remote-browser-host.sh). A helper enters the sandbox before
//! it loads the framework, so the symlinked one must load from inside it.
#![cfg(target_os = "macos")]

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpListener};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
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

/// Returns `sandbox_check` raw status: 1 = sandboxed, 0 = unsandboxed, -1 = error.
fn sandbox_status(pid: u32) -> libc::c_int {
    // SAFETY: a null operation with SANDBOX_FILTER_NONE (0) asks only
    // whether the process is sandboxed.
    unsafe { sandbox_check(pid as libc::pid_t, std::ptr::null(), 0) }
}

struct TempDirGuard(PathBuf);

impl TempDirGuard {
    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

struct ChildGuard {
    child: Option<Child>,
}

impl ChildGuard {
    fn new(child: Child) -> Self {
        Self { child: Some(child) }
    }

    fn id(&self) -> u32 {
        self.child.as_ref().expect("child already taken").id()
    }

    fn take(&mut self) -> Child {
        self.child.take().expect("child already taken")
    }
}

impl Drop for ChildGuard {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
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

fn fresh_dir(name: &str) -> TempDirGuard {
    let dir = std::env::temp_dir().join(format!("rb-sandbox-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    TempDirGuard(dir)
}

#[test]
fn the_standalone_hosts_helpers_run_sandboxed_and_pages_still_load_and_paint() {
    let dir = fresh_dir("standalone");
    let host = bundle(dir.path());
    check_sandboxed_host(&host, dir.path());
}

#[test]
fn the_embedded_hosts_small_helper_runs_sandboxed_through_the_shared_framework() {
    let dir = fresh_dir("embedded");
    let repo = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    // The small helper as the app build makes it (build-cef-shim.sh from the
    // dist root, cached by its inputs under the CEF cache root the fleet
    // shares).
    let cef = PathBuf::from(std::env::var("CEF_PATH").expect("CEF_PATH (the fleet build sets it)"));
    // affected-reads: scripts/cmux-next/build-cef-shim.sh scripts/cmux-next/cef-cache-root.sh
    let root = Command::new("/bin/bash")
        .arg(repo.join("scripts/cmux-next/cef-cache-root.sh"))
        .output()
        .expect("cef-cache-root.sh");
    assert!(
        root.status.success(),
        "cef-cache-root.sh failed: {}",
        String::from_utf8_lossy(&root.stderr)
    );
    let root_path = String::from_utf8_lossy(&root.stdout).trim().to_string();
    assert!(!root_path.is_empty(), "cef-cache-root.sh returned an empty cache root");
    let cache = PathBuf::from(root_path).join("shim");
    let arch = if cfg!(target_arch = "x86_64") { "x86_64" } else { "arm64" };
    let built = Command::new("/bin/bash")
        .arg(repo.join("scripts/cmux-next/build-cef-shim.sh"))
        .arg(&cef)
        .arg(&cache)
        .env("CMUX_CEF_ARCH", arch)
        .output()
        .expect("build-cef-shim.sh");
    assert!(
        built.status.success(),
        "build-cef-shim.sh failed: {}",
        String::from_utf8_lossy(&built.stderr)
    );
    let shim = String::from_utf8_lossy(&built.stdout).lines().last().unwrap_or("").to_string();
    let helper = Path::new(&shim).join("cmux-rb-host-helper");
    assert!(helper.is_file(), "no cmux-rb-host-helper in {shim}");

    // A re-signed framework copy (bundle() makes one), moved to the outer
    // app; the host app links it as embed-remote-browser-host.sh does.
    let standalone = bundle(dir.path());
    let fw = "Chromium Embedded Framework.framework";
    let standalone_fw = standalone.parent().unwrap().parent().unwrap().join("Frameworks").join(fw);
    let outer = dir.path().join("Outer.app");
    // affected-reads: scripts/cmux-next/remote-browser-host-layout.sh
    let script = r#"set -euo pipefail
source "$1/scripts/cmux-next/remote-browser-host-layout.sh"
outer="$2" bin="$3" helper="$4" fw_src="$5" fw="Chromium Embedded Framework.framework"
mkdir -p "$outer/Contents/Frameworks" "$outer/Contents/Helpers"
mv "$fw_src" "$outer/Contents/Frameworks/$fw"
host="$outer/Contents/Helpers/$RBH_NAME.app"
rbh_write_bundle "$bin" "$host" "$helper"
ln -s "../../../../Frameworks/$fw" "$host/Contents/Frameworks/$fw"
rbh_sign "$host" - 2>/dev/null
"#;
    let laid = Command::new("/bin/bash")
        .args(["-c", script, "layout"])
        .arg(&repo)
        .arg(&outer)
        .arg(env!("CARGO_BIN_EXE_cmux-remote-browser-host"))
        .arg(&helper)
        .arg(&standalone_fw)
        .output()
        .expect("embed layout");
    assert!(laid.status.success(), "embed layout: {}", String::from_utf8_lossy(&laid.stderr));
    let host = outer.join(
        "Contents/Helpers/cmux-remote-browser-host.app/Contents/MacOS/cmux-remote-browser-host",
    );
    let procs = check_sandboxed_host(&host, dir.path());
    // The renderer ran the small helper, not a copy of the host.
    let name = "cmux-remote-browser-host Helper (Renderer)";
    let renderer = procs.iter().find(|(_, a)| process_type(a) == Some("renderer")).unwrap();
    assert!(renderer.1.contains(name), "the renderer is not the embedded helper: {}", renderer.1);
    let ran = std::fs::read(
        outer.join(format!("Contents/Helpers/cmux-remote-browser-host.app/Contents/Frameworks/{name}.app/Contents/MacOS/{name}")),
    )
    .unwrap();
    // Signing rewrites the helper's bytes; the host's own class is the tell.
    let has = |bytes: &[u8]| bytes.windows(17).any(|w| w == b"RbShimApplication");
    assert!(has(&std::fs::read(env!("CARGO_BIN_EXE_cmux-remote-browser-host")).unwrap()));
    assert!(!has(&ran), "{name} is a copy of the host binary, not cmux-rb-host-helper");
}

/// Serves a page from `host`, checks it loads, runs and paints, and that its
/// renderer and GPU processes are sandboxed. Returns the process tree.
fn check_sandboxed_host(host: &Path, dir: &Path) -> Vec<(u32, String)> {
    let seen: Seen = Arc::default();
    let port = serve_pages(seen.clone());
    let url = format!("http://127.0.0.1:{port}/page");
    let secret = "rb-sandbox-test-secret-0123456789abcdef";
    let mut raw_child = Command::new(host)
        .args(["--serve", "--lifeline", "--listen", "127.0.0.1:0", "--url", &url])
        .env("CMUX_RB_CACHE_DIR", dir.join("cache"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("host");
    let mut stdin = raw_child.stdin.take().unwrap();
    let mut stdout = BufReader::new(raw_child.stdout.take().unwrap());
    let mut child = ChildGuard::new(raw_child);
    writeln!(stdin, "{secret}").unwrap();
    stdin.flush().unwrap();
    let (addr_tx, addr_rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        loop {
            let mut line = String::new();
            if stdout.read_line(&mut line).unwrap_or(0) == 0 {
                let _ = addr_tx.send(Err("the host quit before listening".to_string()));
                return;
            }
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&line)
                && let Some(a) = v["listening"].as_str()
            {
                let _ = addr_tx.send(
                    a.parse::<SocketAddr>().map_err(|e| format!("bad listening address {a}: {e}")),
                );
                // Keep draining stdout so the host never blocks on a full pipe.
                let mut sink = Vec::new();
                let _ = stdout.read_to_end(&mut sink);
                return;
            }
        }
    });
    let addr: SocketAddr = addr_rx
        .recv_timeout(Duration::from_secs(30))
        .expect("timed out waiting 30s for the host to print its listening address")
        .expect("host listening address");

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
        let status = sandbox_status(*pid);
        eprintln!("pid {pid} type={kind} seatbelt_client={seatbelt} sandbox_check={status}");
        for weak in WEAKENING {
            assert!(
                !args.split_whitespace().any(|a| a == *weak || a.starts_with(&format!("{weak}="))),
                "pid {pid} ({kind}) runs with {weak}: {args}"
            );
        }
    }
    let browser = procs.iter().find(|(pid, _)| *pid == child.id()).expect("the host process");
    assert_eq!(
        sandbox_status(browser.0),
        0,
        "sandbox_check did not report 0 for the unsandboxed browser process: it proves nothing"
    );
    for kind in ["renderer", "gpu-process"] {
        let of_kind: Vec<_> = procs.iter().filter(|(_, a)| process_type(a) == Some(kind)).collect();
        assert!(!of_kind.is_empty(), "no {kind} process under the host: {procs:#?}");
        for (pid, args) in of_kind {
            assert!(
                args.contains("--seatbelt-client="),
                "{kind} {pid} has no --seatbelt-client: {args}"
            );
            assert_eq!(
                sandbox_status(*pid),
                1,
                "{kind} {pid} is not sandboxed (sandbox_check != 1)"
            );
        }
    }
    for (pid, args) in &procs {
        if process_type(args) == Some("utility") && args.contains("--seatbelt-client=") {
            assert_eq!(
                sandbox_status(*pid),
                1,
                "utility {pid} with --seatbelt-client is not sandboxed (sandbox_check != 1): {args}"
            );
        }
    }

    // The lifeline: end of stdin quits the host and its helpers.
    drop(stdin);
    let mut raw = child.take();
    let pid = raw.id();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(raw.wait());
    });
    if rx.recv_timeout(Duration::from_secs(30)).is_err() {
        // SAFETY: our own child, still unreaped (its waiter has not returned).
        unsafe { libc::kill(pid as libc::pid_t, libc::SIGKILL) };
        panic!("the host did not quit at the lifeline's end");
    }
    procs
}
