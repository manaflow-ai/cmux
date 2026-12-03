//! An idle acpmux daemon must not wake up (plans/cmux-next/idle-wakeups.md,
//! resource-efficiency-DESIGN.md): no agent, no request, no chat written, so
//! no periodic tick, poll or timed re-check. Every cmux app keeps one daemon
//! (and each tagged dev build its own) for hours, so a 1 Hz wake costs every
//! Mac all day. The daemon serves a chat root of real size (2000 chats) and
//! keeps the app's watch stream open, as the app does.
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
#[path = "support/thread_activity.rs"]
mod thread_activity;
// This process starts no agent.
const HERMETIC: daemon_env::Process = daemon_env::Process::deny();

use serde_json::{Value, json};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// Quiet window over which wakeups are counted.
const WINDOW: Duration = Duration::from_secs(10);
/// Windows measured; a process is judged by its median window, and its
/// threads by the windows they ran in: over 60 s any timer with a period up
/// to 30 s runs in 2 windows or more.
const WINDOWS: u32 = 6;
/// Windows a thread pool may run in: one, for a one-off event.
const MAX_WINDOWS_A_POOL_RUNS: usize = 1;
/// Time after startup for one-shot work (the first chat scan, the cache save).
const SETTLE: Duration = Duration::from_secs(5);
/// Context switches allowed per process in its median window: a 1 Hz wake gives 10.
const MAX_SWITCHES_PER_WINDOW: u64 = 5;
/// CPU allowed per process in its median window: 0.5% of one core.
const MAX_CPU_PER_WINDOW: Duration = Duration::from_millis(50);
const CHATS: usize = 2000;
/// The one wake an idle daemon keeps, on a thread of its own so it is named here: the worker-lag
/// canary's idle watch (`gauges::CANARY_THREAD`, linux comm names stop at 15 bytes), which reads
/// the runtime's metrics every 4 s (`gauges::CANARY_IDLE_PERIOD`) and wakes no runtime worker
/// while they all sleep. Without it a worker held by blocking work at idle goes unseen. Its
/// switches are not counted; any other thread that runs in more than one window still fails.
const CANARY_THREAD: &str = "lag-canary";
/// The canary watch's wakes in one window, where its switches cannot be told apart (macOS
/// counts switches per process only): one per 4 s, plus one for the window's edges.
#[cfg(target_os = "macos")]
const CANARY_WAKES_PER_WINDOW: u64 = WINDOW.as_secs() / 4 + 1;

#[derive(Clone, Copy, Debug)]
struct Usage {
    cpu: Duration,
    switches: u64,
    /// macOS package idle plus interrupt wakeups; 0 elsewhere. Read only
    /// through `Debug`, in a failure message.
    #[allow(dead_code)]
    wakeups: u64,
}

#[cfg(target_os = "macos")]
fn usage(pid: u32) -> Usage {
    use std::os::raw::{c_int, c_void};

    #[repr(C)]
    #[derive(Default)]
    struct TaskInfo {
        virtual_size: u64,
        resident_size: u64,
        total_user: u64,
        total_system: u64,
        threads_user: u64,
        threads_system: u64,
        policy: i32,
        faults: i32,
        pageins: i32,
        cow_faults: i32,
        messages_sent: i32,
        messages_received: i32,
        syscalls_mach: i32,
        syscalls_unix: i32,
        csw: i32,
        threadnum: i32,
        numrunning: i32,
        priority: i32,
    }

    #[repr(C)]
    #[derive(Default)]
    struct RusageV2 {
        uuid: [u8; 16],
        user_time: u64,
        system_time: u64,
        pkg_idle_wkups: u64,
        interrupt_wkups: u64,
        rest: [u64; 15],
    }

    #[repr(C)]
    #[derive(Default)]
    struct Timebase {
        numer: u32,
        denom: u32,
    }

    unsafe extern "C" {
        fn proc_pidinfo(
            pid: c_int,
            flavor: c_int,
            arg: u64,
            buffer: *mut c_void,
            size: c_int,
        ) -> c_int;
        fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *mut c_void) -> c_int;
        fn mach_timebase_info(info: *mut Timebase) -> c_int;
    }
    const PROC_PIDTASKINFO: c_int = 4;
    const RUSAGE_INFO_V2: c_int = 2;

    let mut task = TaskInfo::default();
    let mut rusage = RusageV2::default();
    let mut timebase = Timebase::default();
    // SAFETY: each buffer matches the flavor's C layout and size.
    unsafe {
        let size = size_of::<TaskInfo>() as c_int;
        assert_eq!(
            proc_pidinfo(pid as c_int, PROC_PIDTASKINFO, 0, (&raw mut task).cast(), size),
            size,
            "proc_pidinfo({pid})"
        );
        assert_eq!(proc_pid_rusage(pid as c_int, RUSAGE_INFO_V2, (&raw mut rusage).cast()), 0);
        mach_timebase_info(&raw mut timebase);
    }
    // Task times are Mach absolute ticks on Apple silicon.
    let ticks = task.total_user + task.total_system;
    let nanos = ticks as u128 * timebase.numer as u128 / timebase.denom.max(1) as u128;
    Usage {
        cpu: Duration::from_nanos(nanos as u64),
        switches: task.csw.max(0) as u64,
        wakeups: rusage.pkg_idle_wkups + rusage.interrupt_wkups,
    }
}

#[cfg(target_os = "linux")]
fn usage(pid: u32) -> Usage {
    let stat = fs::read_to_string(format!("/proc/{pid}/stat")).unwrap();
    // Fields after the parenthesized command name; utime and stime are 14 and 15.
    let fields: Vec<&str> = stat[stat.rfind(')').unwrap() + 2..].split(' ').collect();
    let ticks: u64 = fields[11].parse::<u64>().unwrap() + fields[12].parse::<u64>().unwrap();
    // SAFETY: sysconf has no preconditions.
    let hz = unsafe { libc::sysconf(libc::_SC_CLK_TCK) }.max(1) as u64;
    // Per-thread counters: /proc/<pid>/status only covers the main thread.
    let switches = fs::read_dir(format!("/proc/{pid}/task"))
        .unwrap()
        .filter_map(Result::ok)
        .filter_map(|task| fs::read_to_string(task.path().join("status")).ok())
        .flat_map(|status| {
            status
                .lines()
                .filter(|line| line.contains("ctxt_switches:"))
                .filter_map(|line| line.split_whitespace().nth(1)?.parse::<u64>().ok())
                .collect::<Vec<_>>()
        })
        .sum();
    Usage { cpu: Duration::from_millis(ticks * 1000 / hz), switches, wakeups: 0 }
}

fn delta(before: Usage, after: Usage) -> Usage {
    Usage {
        cpu: after.cpu.saturating_sub(before.cpu),
        switches: after.switches.saturating_sub(before.switches),
        wakeups: after.wakeups.saturating_sub(before.wakeups),
    }
}

fn woke(windows: &[Usage]) -> bool {
    let mut switches: Vec<u64> = windows.iter().map(|used| used.switches).collect();
    let mut cpu: Vec<Duration> = windows.iter().map(|used| used.cpu).collect();
    switches.sort_unstable();
    cpu.sort_unstable();
    switches[switches.len() / 2] > MAX_SWITCHES_PER_WINDOW
        || cpu[cpu.len() / 2] > MAX_CPU_PER_WINDOW
}

fn scratch(name: &str) -> PathBuf {
    // Short: the socket path must stay under the macOS limit.
    let dir = std::env::temp_dir().join(format!("amx-idle-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

/// `CHATS` Claude Code transcripts under the daemon's home.
fn write_chats(home: &Path) {
    for i in 0..CHATS {
        let id = format!("00000000-0000-4000-8000-{i:012}");
        let folder = home.join(".claude/projects").join(format!("-work-p{}", i % 50));
        fs::create_dir_all(&folder).unwrap();
        let line = json!({"type":"user","isSidechain":false,"cwd":format!("/work/p{}", i % 50),
            "sessionId":id,"timestamp":"2026-10-01T01:00:00.000Z",
            "message":{"role":"user","content":format!("chat {i}")}});
        fs::write(folder.join(format!("{id}.jsonl")), format!("{line}\n")).unwrap();
    }
}

/// The daemon's direct children (the router), by `ps`.
fn children(pid: u32) -> Vec<u32> {
    let out = std::process::Command::new("ps").args(["-A", "-o", "pid=,ppid="]).output().unwrap();
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|line| {
            let mut fields = line.split_whitespace();
            let child: u32 = fields.next()?.parse().ok()?;
            let parent: u32 = fields.next()?.parse().ok()?;
            (parent == pid).then_some(child)
        })
        .collect()
}

/// Switches of the canary watch thread between two marks.
#[cfg(target_os = "linux")]
fn canary_switches(
    before: &std::collections::HashMap<u64, (String, u64)>,
    after: &std::collections::HashMap<u64, (String, u64)>,
) -> u64 {
    after
        .iter()
        .filter(|(_, (name, _))| name == CANARY_THREAD)
        .map(|(id, (_, now))| now.saturating_sub(before.get(id).map_or(0, |(_, was)| *was)))
        .sum()
}

/// macOS counts a thread's CPU time, not its switches: the watch's known wakes.
#[cfg(target_os = "macos")]
fn canary_switches(
    _before: &std::collections::HashMap<u64, (String, u64)>,
    after: &std::collections::HashMap<u64, (String, u64)>,
) -> u64 {
    if after.values().any(|(name, _)| name == CANARY_THREAD) { CANARY_WAKES_PER_WINDOW } else { 0 }
}

#[test]
fn acpmux_daemon_idle_has_no_periodic_wakeups() {
    idle_daemon("daemon", true);
}

/// The same idle daemon with its store on disk, as the app's and Chief's daemons run (no
/// `--memory`): its journal and the writers behind it. Both daemons of an idle app woke in a burst
/// every 30 s (cmux20-bench, 2026-12-01, 5 s windows: 11-19 wakes in each 6th window, 1-4 between)
/// while no client asked either anything (`_acpmux/callers`: none in 4 minutes), and the
/// in-memory daemon above never did.
#[test]
fn acpmux_daemon_idle_on_disk_has_no_periodic_wakeups() {
    idle_daemon("disk", false);
}

fn idle_daemon(name: &str, memory: bool) {
    let dir = scratch(name);
    write_chats(&daemon_env::home(&dir));
    let socket = dir.join("s.sock");
    let mut args = vec!["daemon", "run"];
    if memory {
        args.push("--memory");
    }
    args.extend(["--ready-fd", "1", "--log", "warn"]);
    let mut child = daemon_env::acpmux(&dir)
        .args(args)
        .env("ACPMUX_HOME", &dir)
        .env("ACPMUX_SOCKET", &socket)
        .env("ACPMUX_LOGIN_ENV", "0")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::inherit())
        .spawn()
        .unwrap();
    let pid = child.id();
    let stdout = child.stdout.take().unwrap();
    let ready = BufReader::new(stdout)
        .lines()
        .map_while(Result::ok)
        .find_map(|line| serde_json::from_str::<Value>(&line).ok().filter(|v| v["ready"] == true));
    if ready.is_none() {
        let _ = child.kill();
        panic!("the daemon exited without a readiness line: {:?}", child.wait());
    }
    // The app's connection: a watch stream it keeps open for its whole life.
    let mut stream = UnixStream::connect(&socket).unwrap();
    let call = json!({"jsonrpc":"2.0","id":1,"method":"_acpmux/watch","params":{"enabled":true}});
    stream.write_all(format!("{call}\n").as_bytes()).unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
    let mut reader = BufReader::new(stream.try_clone().unwrap());
    loop {
        let mut line = String::new();
        assert!(reader.read_line(&mut line).unwrap() > 0, "the daemon closed the watch stream");
        if serde_json::from_str::<Value>(&line).ok().is_some_and(|v| v["id"] == 1) {
            break;
        }
    }
    std::thread::sleep(SETTLE);

    let processes: Vec<(String, u32)> = std::iter::once(("daemon".to_string(), pid))
        .chain(children(pid).into_iter().map(|child| (format!("child {child}"), child)))
        .collect();
    let mut marks = vec![processes.iter().map(|(_, pid)| usage(*pid)).collect::<Vec<Usage>>()];
    let mut threads = vec![thread_activity::thread_activity(pid)];
    for _ in 0..WINDOWS {
        std::thread::sleep(WINDOW);
        marks.push(processes.iter().map(|(_, pid)| usage(*pid)).collect());
        threads.push(thread_activity::thread_activity(pid));
    }
    let mut failures = Vec::new();
    // The canary watch's own switches, per window, taken off the daemon's.
    let canary: Vec<u64> =
        threads.windows(2).map(|pair| canary_switches(&pair[0], &pair[1])).collect();
    for (at, (name, _)) in processes.iter().enumerate() {
        let mut windows: Vec<Usage> =
            marks.windows(2).map(|pair| delta(pair[0][at], pair[1][at])).collect();
        if at == 0 {
            for (used, canary) in windows.iter_mut().zip(&canary) {
                used.switches = used.switches.saturating_sub(*canary);
            }
        }
        // Not captured by libtest, so CI logs carry the numbers on success too.
        eprintln!("idle acpmux {name}: {windows:?} ({WINDOWS} windows of {WINDOW:?})");
        if woke(&windows) {
            failures.push(format!("{name}: {windows:?}"));
        }
    }
    // A thread pool that runs in more than one window is woken by a timer,
    // however little each wake costs and whichever of its threads takes it:
    // the desktop bridge's 15 s setting reread ran in 2 of each 3 windows and
    // the peer cache's 30 s tick in 1 of 3, on any runtime worker, so neither
    // ran in every window nor on one thread.
    let periodic: Vec<String> =
        thread_activity::names_in_windows(&threads, MAX_WINDOWS_A_POOL_RUNS + 1)
            .into_iter()
            .filter(|name| !name.starts_with(&format!("{CANARY_THREAD} ")))
            .collect();
    for name in &periodic {
        eprintln!("idle acpmux daemon thread pool woke in more than one window: {name}");
    }
    if !periodic.is_empty() {
        failures.push(format!(
            "daemon threads that ran in more than {MAX_WINDOWS_A_POOL_RUNS} window: {}",
            periodic.join(", ")
        ));
    }
    let _ = child.kill();
    let _ = child.wait();
    drop(reader);
    let _ = fs::remove_dir_all(&dir);
    assert!(
        failures.is_empty(),
        "an idle acpmux daemon woke up (per {WINDOW:?} window): {failures:#?}"
    );
}

/// Usage patterns (opt-in counters) are written some time after a count, so
/// an idle daemon does not wake for them: a count made just before the daemon
/// stops (an update's SIGTERM) must be on disk after the stop. The connection
/// comes after the first write of the 5-second loop the writer had before,
/// which then wrote again only 30 s later.
#[test]
fn acpmux_daemon_writes_its_usage_counts_when_it_stops() {
    let dir = scratch("usage");
    let counts = dir.join("usage-patterns");
    let socket = dir.join("s.sock");
    let mut child = daemon_env::acpmux(&dir)
        .args(["daemon", "run", "--memory", "--ready-fd", "1", "--log", "warn"])
        .env("ACPMUX_HOME", &dir)
        .env("ACPMUX_SOCKET", &socket)
        .env("ACPMUX_LOGIN_ENV", "0")
        .env("CMUX_USAGE_PATTERNS", "1")
        .env("CMUX_USAGE_PATTERNS_DIR", &counts)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::inherit())
        .spawn()
        .unwrap();
    let stdout = child.stdout.take().unwrap();
    let ready = BufReader::new(stdout)
        .lines()
        .map_while(Result::ok)
        .find_map(|line| serde_json::from_str::<Value>(&line).ok().filter(|v| v["ready"] == true));
    if ready.is_none() {
        let _ = child.kill();
        panic!("the daemon exited without a readiness line: {:?}", child.wait());
    }
    std::thread::sleep(Duration::from_secs(6));
    let mut stream = UnixStream::connect(&socket).unwrap();
    let call = json!({"jsonrpc":"2.0","id":1,"method":"_acpmux/watch","params":{"enabled":true}});
    stream.write_all(format!("{call}\n").as_bytes()).unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
    let mut reader = BufReader::new(stream.try_clone().unwrap());
    loop {
        let mut line = String::new();
        assert!(reader.read_line(&mut line).unwrap() > 0, "the daemon closed the stream");
        if serde_json::from_str::<Value>(&line).ok().is_some_and(|v| v["id"] == 1) {
            break;
        }
    }
    // SAFETY: the pid is this test's own daemon, still running.
    unsafe { libc::kill(child.id() as libc::pid_t, libc::SIGTERM) };
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    while child.try_wait().unwrap().is_none() {
        if std::time::Instant::now() > deadline {
            let _ = child.kill();
            panic!("the daemon did not stop on SIGTERM");
        }
        std::thread::sleep(Duration::from_millis(25));
    }
    drop(reader);
    let counted: u64 = fs::read_dir(&counts)
        .into_iter()
        .flatten()
        .filter_map(Result::ok)
        .filter(|entry| entry.path().extension().is_some_and(|ext| ext == "json"))
        .filter_map(|entry| fs::read(entry.path()).ok())
        .filter_map(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .flat_map(|rollup| {
            rollup["counts"]
                .as_object()
                .into_iter()
                .flat_map(|families| families.values())
                .flat_map(|keys| keys.as_object().into_iter().flat_map(|keys| keys.values()))
                .filter_map(Value::as_u64)
                .collect::<Vec<_>>()
        })
        .sum();
    let _ = fs::remove_dir_all(&dir);
    assert!(counted >= 1, "the connection counted before the stop was not written");
}

/// Waits up to 20 s for a daemon log line that holds each of `texts`, in any order.
fn log_lines(lines: &std::sync::mpsc::Receiver<String>, texts: &[&str], what: &str) {
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    let mut left: Vec<&str> = texts.to_vec();
    while !left.is_empty() {
        let wait = deadline.saturating_duration_since(std::time::Instant::now());
        match lines.recv_timeout(wait) {
            Ok(line) => left.retain(|text| !line.contains(text)),
            Err(_) => panic!("{what}: no log line for {left:?} within 20 s"),
        }
    }
}

/// Waits up to 20 s for a daemon log line that holds `text`.
fn log_line(lines: &std::sync::mpsc::Receiver<String>, text: &str, what: &str) {
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    loop {
        let left = deadline.saturating_duration_since(std::time::Instant::now());
        match lines.recv_timeout(left) {
            Ok(line) if line.contains(text) => return,
            Ok(_) => {}
            Err(_) => panic!("{what}: no log line '{text}' within 20 s"),
        }
    }
}

/// Desktop sessions are listed by default (`agents.desktopSessions.enabled`), and the loop that
/// lists them sets no timer, on or off (it used to stat two folders every 2 s while on, and
/// before that reread its setting every 15 s): the idle test above runs with it on. It follows
/// the setting through the settings watch with no restart: a settings file absent at start and
/// created later in a folder made later, a file replaced by rename (editors and the settings
/// writer save that way), and one written in place, each turn it off or on, and so does every
/// later replace (thirteen changes in all).
#[test]
fn acpmux_desktop_bridge_follows_its_setting_with_no_restart() {
    let dir = scratch("bridge");
    let home = daemon_env::home(&dir);
    fs::create_dir_all(&home).unwrap();
    let folder = home.join(".config").join("cmux");
    let settings = folder.join("cmux-next.json");
    let socket = dir.join("s.sock");
    let mut child = daemon_env::acpmux(&dir)
        .args(["daemon", "run", "--memory", "--ready-fd", "1", "--log", "info"])
        .env("ACPMUX_HOME", &dir)
        .env("ACPMUX_SOCKET", &socket)
        .env("ACPMUX_LOGIN_ENV", "0")
        // Every line: the log keeps five lines a call site (`log_repeats.rs`), and this test
        // reads that one line once per change. With the limit on, the sixth change read as a
        // change the watch had missed.
        .env("ACPMUX_LOG_REPEATS", "off")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::inherit())
        .spawn()
        .unwrap();
    let (sent, lines) = std::sync::mpsc::channel();
    let stdout = child.stdout.take().unwrap();
    std::thread::spawn(move || {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            // Shown when the test fails: what the daemon logged, in order.
            println!("daemon: {line}");
            if sent.send(line).is_err() {
                return;
            }
        }
    });
    let bridge = |on: bool| format!("{{\"agents\":{{\"desktopSessions\":{{\"enabled\":{on}}}}}}}");
    let replace = |on: bool| {
        let staged = folder.join("cmux-next.json.tmp");
        fs::write(&staged, bridge(on)).unwrap();
        fs::rename(&staged, &settings).unwrap();
    };
    // On with no settings file: the default. The two lines come in either order.
    log_lines(&lines, &["\"ready\"", "desktop bridge: on"], "start, no settings file");
    assert!(!folder.exists(), "the test home has a settings folder");
    // Absent at start, its folder too: created later.
    fs::create_dir_all(&folder).unwrap();
    fs::write(&settings, bridge(false)).unwrap();
    log_line(&lines, "desktop bridge: off", "a settings file created later");
    replace(true);
    log_line(&lines, "desktop bridge: on", "a settings file replaced by rename");
    fs::write(&settings, bridge(false)).unwrap();
    log_line(&lines, "desktop bridge: off", "a settings file written in place");
    // Listing off, the bridge setting on: listed, as before this setting.
    fs::write(
        &settings,
        r#"{"agents":{"desktopSessions":{"enabled":false},"desktopBridge":{"enabled":true}}}"#,
    )
    .unwrap();
    log_line(&lines, "desktop bridge: on", "the bridge setting with listing off");
    replace(false);
    log_line(&lines, "desktop bridge: off", "a second replace by rename");
    // The watch is on the folder, not the file: it outlives any number of replaced files.
    for round in 0..4 {
        replace(true);
        log_line(&lines, "desktop bridge: on", &format!("replace by rename, round {round}"));
        replace(false);
        log_line(&lines, "desktop bridge: off", &format!("replace by rename, round {round}"));
    }
    let _ = child.kill();
    let _ = child.wait();
    let _ = fs::remove_dir_all(&dir);
}
