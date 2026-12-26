use super::*;

fn proc(pid: u32, comm: &str, ticks: u64) -> ProcStat {
    ProcStat {
        pid,
        ppid: 1,
        comm: comm.to_owned(),
        start: 1_000 + u64::from(pid),
        ticks,
        kthread: false,
    }
}

fn child(pid: u32, ppid: u32, comm: &str, ticks: u64) -> ProcStat {
    ProcStat { ppid, ..proc(pid, comm, ticks) }
}

fn snap(mono_ms: u64, procs: Vec<ProcStat>) -> Snapshot {
    Snapshot {
        mono_ms,
        clk_tck: 100,
        procs,
        listeners: Vec::new(),
        timers: Vec::new(),
        net_bytes: None,
        bridge_bytes: None,
        net_users: None,
        cloud_v2_agents: BTreeSet::new(),
    }
}

#[test]
fn stat_reads_comm_with_spaces_and_parens_ticks_and_kernel_threads() {
    // pid (comm) state ppid pgrp session tty tpgid flags minflt cminflt majflt cmajflt
    // utime stime cutime cstime prio nice threads itreal starttime ...
    let text = "42 (a (b) c) S 1 42 42 0 -1 4194560 10 0 0 0 7 3 20 10 20 0 1 0 5555 0 0";
    let p = parse_stat(42, text).unwrap();
    assert_eq!(p.comm, "a (b) c");
    assert_eq!(p.ticks, 40, "utime + stime + reaped children's");
    assert_eq!(p.start, 5555);
    assert_eq!(p.ppid, 1);
    assert!(!p.kthread);
    let kthread = "2 (kthreadd) S 0 0 0 0 -1 2129984 0 0 0 0 0 0 0 0 20 0 1 0 1 0 0";
    assert!(parse_stat(2, kthread).unwrap().kthread);
    assert!(parse_stat(3, "3 (x) S").is_none(), "a short line does not read");
}

#[test]
fn listeners_are_listen_state_sockets_by_port() {
    let tcp = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n\
   0: 0100007F:0BB8 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 111 1 0\n\
   1: 00000000:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 222 1 0\n\
   2: 0100007F:0BB8 0100007F:D431 01 00000000:00000000 00:00000000 00000000  1000        0 333 1 0\n";
    assert_eq!(
        parse_listeners(tcp),
        Some(vec![(3000, 111), (22, 222)]),
        "an established socket is not one"
    );
}

#[test]
fn crontab_jobs_skip_comments_blanks_and_assignments() {
    assert!(!crontab_has_jobs("# m h dom mon dow command\n\nSHELL=/bin/sh\nMAILTO=\"\"\n"));
    assert!(crontab_has_jobs("SHELL=/bin/sh\n*/5 * * * * /home/cmux/backup.sh\n"));
    assert!(crontab_has_jobs("@reboot cd /srv && ./run\n"));
}

#[test]
fn the_first_probe_is_unknown_and_cpu_above_two_percent_is_busy() {
    let mut t = Tracker::default();
    assert!(
        t.observe(&snap(0, vec![proc(10, "node", 0)]), 1).is_none(),
        "CPU use needs two probes"
    );
    // 30 s at 100 ticks/s: 2% is 60 ticks. 61 is busy, 60 is not.
    let w = t.observe(&snap(30_000, vec![proc(10, "node", 61), proc(11, "cargo", 0)]), 2).unwrap();
    assert_eq!(w.busy_processes, ["node"]);
    assert_eq!(w.last_busy_at, Some(2));
    let w = t.observe(&snap(60_000, vec![proc(10, "node", 121)]), 3).unwrap();
    assert!(!w.busy(), "60 ticks in 30 s is 2%, not above it");
    assert_eq!(w.last_busy_at, Some(2), "the idle period starts at the last busy probe");
}

#[test]
fn a_clock_stepped_back_never_moves_the_last_busy_time_earlier() {
    let mut t = Tracker::default();
    t.observe(&snap(0, vec![proc(10, "node", 0)]), 1);
    t.observe(&snap(30_000, vec![proc(10, "node", 100)]), 5_000);
    let w = t.observe(&snap(60_000, vec![proc(10, "node", 200)]), 4_000).unwrap();
    assert_eq!(w.last_busy_at, Some(5_000));
}

#[test]
fn a_process_new_since_the_last_probe_counts_all_its_ticks_and_a_reused_pid_is_new() {
    let mut t = Tracker::default();
    t.observe(&snap(0, vec![proc(10, "sh", 500)]), 1);
    // pid 10 again, but a different process (another start time) with 100 ticks of its own.
    let reused = ProcStat { start: 9_999, ..proc(10, "rustc", 100) };
    let w = t.observe(&snap(30_000, vec![reused, proc(12, "cc1", 100)]), 2).unwrap();
    assert_eq!(w.busy_processes, ["cc1", "rustc"]);
}

#[test]
fn system_processes_and_kernel_threads_never_count() {
    let mut t = Tracker::default();
    let busy = |pid, comm: &str| proc(pid, comm, 10_000);
    t.observe(&snap(0, vec![]), 1);
    let mut kworker = busy(5, "kworker/0:1");
    kworker.kthread = true;
    let procs = vec![
        busy(1, "systemd"),
        busy(2, "systemd-journal"),
        busy(3, "sshd"),
        busy(4, "cmux-host"),
        kworker,
        busy(6, "acpmux"),
        busy(7, "cmux-tui"),
        busy(8, "__terminal-host"),
        busy(9, "cron"),
        busy(10, "Xtigervnc"),
    ];
    let w = t.observe(&snap(30_000, procs), 2).unwrap();
    assert!(!w.busy(), "{w:?}");
    assert_eq!(w.last_busy_at, None);
}

#[test]
fn a_user_listener_or_an_unowned_one_counts_a_system_one_does_not() {
    let mut t = Tracker::default();
    let mut s = snap(0, vec![]);
    t.observe(&s, 1);
    s.mono_ms = 30_000;
    s.listeners = vec![
        (22, Some("sshd".into())),
        (6080, Some("websockify".into())),
        (3000, Some("node".into())),
        (5432, None),
        (3000, Some("node".into())),
    ];
    let w = t.observe(&s, 2).unwrap();
    assert_eq!(w.listening_ports, [3000, 5432]);
    assert!(w.busy());
}

#[test]
fn user_timers_count_and_the_systems_do_not() {
    let mut t = Tracker::default();
    let mut s = snap(0, vec![]);
    t.observe(&s, 1);
    s.mono_ms = 30_000;
    s.timers = [
        "systemd:apt-daily.timer",
        "systemd:cmux-machine-health.timer",
        "systemd:cmux-chief-update.timer",
        "cron.d:e2scrub_all",
        "cron:cmux",
        "cron.d:nightly-backup",
        "at:a00001019abc",
        "transient:run-u42.timer",
        "user:sync.timer",
        "systemd:deploy.timer",
    ]
    .map(String::from)
    .to_vec();
    let w = t.observe(&s, 2).unwrap();
    assert_eq!(
        w.timers,
        [
            "at:a00001019abc",
            "cron.d:nightly-backup",
            "cron:cmux",
            "systemd:deploy.timer",
            "transient:run-u42.timer",
            "user:sync.timer"
        ]
    );
}

#[test]
fn the_report_block_has_counts_and_at_most_eight_names() {
    let w = Workload {
        busy_processes: (0..10).map(|i| format!("p{i}")).collect(),
        listening_ports: vec![3000],
        timers: vec![],
        last_busy_at: Some(7),
    };
    let j = w.to_json();
    assert_eq!(j["busy_processes"], 10);
    assert_eq!(j["process_names"].as_array().unwrap().len(), NAMES_MAX);
    assert_eq!(j["listening_ports"], 1);
    assert_eq!(j["ports"], json!([3000]));
    assert_eq!(j["timers"], 0);
    assert_eq!(j["last_busy_at"], 7);
}

#[test]
fn the_key_ignores_which_processes_while_busy_and_holds_the_quiet_time() {
    let a = Workload {
        busy_processes: vec!["node".into()],
        last_busy_at: Some(1),
        ..Workload::default()
    };
    let b = Workload {
        busy_processes: vec!["cargo".into()],
        last_busy_at: Some(2),
        ..Workload::default()
    };
    assert_eq!(a.key(), b.key(), "busy either way: no new report");
    let quiet = Workload { last_busy_at: Some(2), ..Workload::default() };
    assert_ne!(quiet.key(), b.key());
    let later = Workload { last_busy_at: Some(3), ..Workload::default() };
    assert_ne!(quiet.key(), later.key(), "a new quiet period is a new report");
}

#[cfg(unix)]
#[test]
fn the_reader_finds_processes_listener_owners_and_timers_under_a_root() {
    use std::fs;
    use std::os::unix::fs::symlink;
    let root = tempfile::tempdir().unwrap();
    let r = root.path();
    let stat = |pid: u32, comm: &str| {
        let dir = r.join(format!("proc/{pid}/fd"));
        fs::create_dir_all(&dir).unwrap();
        fs::write(
            r.join(format!("proc/{pid}/stat")),
            format!("{pid} ({comm}) S 1 1 1 0 -1 4194560 0 0 0 0 5 5 0 0 20 0 1 0 77 0 0"),
        )
        .unwrap();
        dir
    };
    stat(1, "systemd");
    symlink("socket:[222]", stat(100, "sshd").join("3")).unwrap();
    symlink("socket:[111]", stat(200, "node").join("19")).unwrap();
    symlink("/dev/pts/0", stat(200, "node").join("0")).unwrap();
    fs::create_dir_all(r.join("proc/net")).unwrap();
    fs::write(
        r.join("proc/net/tcp"),
        "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n\
   0: 0100007F:0BB8 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 111 1 0\n\
   1: 00000000:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 222 1 0\n\
   2: 00000000:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 333 1 0\n",
    )
    .unwrap();
    fs::create_dir_all(r.join("var/spool/cron/crontabs")).unwrap();
    fs::write(r.join("var/spool/cron/crontabs/cmux"), "*/5 * * * * true\n").unwrap();
    fs::write(r.join("var/spool/cron/crontabs/root"), "# nothing\n").unwrap();
    fs::create_dir_all(r.join("etc/systemd/system/timers.target.wants")).unwrap();
    fs::write(r.join("etc/systemd/system/cmux-machine-health.timer"), "").unwrap();
    symlink(
        "/lib/systemd/system/apt-daily.timer",
        r.join("etc/systemd/system/timers.target.wants/apt-daily.timer"),
    )
    .unwrap();
    symlink("/dev/null", r.join("etc/systemd/system/masked.timer")).unwrap();
    fs::create_dir_all(r.join("home/cmux/.config/systemd/user")).unwrap();
    fs::write(r.join("home/cmux/.config/systemd/user/sync.timer"), "").unwrap();
    fs::create_dir_all(r.join("run/user/1000/systemd/transient")).unwrap();
    fs::write(r.join("run/user/1000/systemd/transient/run-r9.timer"), "").unwrap();
    fs::create_dir_all(r.join("var/spool/cron/atjobs")).unwrap();
    fs::write(r.join("var/spool/cron/atjobs/.SEQ"), "1").unwrap();
    fs::write(r.join("var/spool/cron/atjobs/a0000101"), "").unwrap();

    let s = read_snapshot(r, 5).unwrap();
    assert_eq!(s.procs.len(), 3);
    let mut listeners = s.listeners.clone();
    listeners.sort();
    assert_eq!(
        listeners,
        [(22, Some("sshd".to_owned())), (3000, Some("node".to_owned())), (8080, None)]
    );
    assert_eq!(
        s.timers,
        [
            "at:a0000101",
            "cron:cmux",
            "systemd:apt-daily.timer",
            "systemd:cmux-machine-health.timer",
            "transient:run-r9.timer",
            "user:sync.timer"
        ]
    );
    let mut t = Tracker::default();
    t.observe(&s, 1);
    let w = t.observe(&Snapshot { mono_ms: 30_005, ..s }, 2).unwrap();
    assert_eq!(w.listening_ports, [3000, 8080]);
    assert_eq!(w.timers, ["at:a0000101", "cron:cmux", "transient:run-r9.timer", "user:sync.timer"]);
    assert!(w.busy_processes.is_empty());

    assert!(read_snapshot(&r.join("nowhere"), 5).is_none(), "no /proc: unknown");

    // A missing IPv6 table is no listener; a table that exists but does not read is unknown.
    assert!(!r.join("proc/net/tcp6").exists());
    fs::create_dir_all(r.join("proc/net/tcp6")).unwrap();
    assert!(read_snapshot(r, 5).is_none(), "an unreadable listener table: unknown");
    fs::remove_dir(r.join("proc/net/tcp6")).unwrap();
    // IPv4's table is required: without it a listener could hide.
    let tcp = fs::read_to_string(r.join("proc/net/tcp")).unwrap();
    fs::rename(r.join("proc/net/tcp"), r.join("proc/net/tcp6")).unwrap();
    assert!(read_snapshot(r, 5).is_none(), "no IPv4 table: unknown");
    fs::remove_file(r.join("proc/net/tcp6")).unwrap();
    // A row that does not read could be a listener: unknown, never fewer listeners.
    for garbled in [
        "   3: 00000000:ZZZZ 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 444 1 0\n",
        "   3: 00000000:1F91 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 x 1 0\n",
        "   3: 00000000:1F91 00000000:0000\n",
    ] {
        fs::write(r.join("proc/net/tcp"), format!("{tcp}{garbled}")).unwrap();
        assert!(read_snapshot(r, 5).is_none(), "a garbled row: unknown ({garbled:?})");
    }
    fs::write(r.join("proc/net/tcp"), format!("{tcp}\n")).unwrap();
    assert!(read_snapshot(r, 5).is_some(), "a blank line is no row");
    fs::write(r.join("proc/net/tcp"), tcp).unwrap();
    // A process whose stat exists but does not read is unknown, not gone.
    fs::create_dir_all(r.join("proc/300/stat")).unwrap();
    assert!(read_snapshot(r, 5).is_none(), "an unreadable process: unknown");
}

/// The Cloud agent's acpmux-absent fact (session.rs `acpmux_running`) reads the probe's process
/// list: any `acpmux` process counts, a kernel thread of that name does not.
#[test]
fn acpmux_running_reads_the_process_list() {
    assert!(!snap(0, vec![proc(1, "systemd", 0), proc(2, "bash", 0)]).acpmux_running());
    assert!(snap(0, vec![proc(1, "systemd", 0), proc(7, "acpmux", 0)]).acpmux_running());
    let kthread = ProcStat { kthread: true, ..proc(9, "acpmux", 0) };
    assert!(!snap(0, vec![kthread]).acpmux_running());
}

const NET_DEV: &str = "Inter-|   Receive                                                |  Transmit
 face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
    lo: 9000000    100    0    0    0     0          0         0  9000000     100    0    0    0     0       0          0
  eth0: 1000    10    0    0    0     0          0         0     200      2    0    0    0     0       0          0
tailscale0: 30    1    0    0    0     0          0         0     40      1    0    0    0     0       0          0
";

#[test]
fn net_dev_sums_every_interface_but_loopback() {
    assert_eq!(parse_net_dev(NET_DEV), Some(1000 + 200 + 30 + 40));
    assert_eq!(parse_net_dev("Inter-|\n face |\n"), None);
}

#[test]
fn a_download_reads_busy_and_a_trickle_does_not() {
    let quiet = |ms, bytes| Snapshot { net_bytes: Some(bytes), ..snap(ms, Vec::new()) };
    let mut t = Tracker::default();
    assert!(t.observe(&quiet(0, 1_000_000), 1).is_none());
    // 1.7 Mbit/s for 30 s: about 6.4 MB, no process using CPU.
    let w = t.observe(&quiet(30_000, 1_000_000 + 6_375_000), 2).unwrap();
    assert_eq!(w.busy_processes, vec![NETWORK_BUSY.to_owned()]);
    assert!(w.busy());
    // Keepalives: well under the line over the next 30 s.
    let w = t.observe(&quiet(60_000, 7_375_000 + NET_BUSY_BYTES_PER_S), 3).unwrap();
    assert!(w.busy_processes.is_empty());
    // A counter that went down is no transfer.
    let w = t.observe(&quiet(90_000, 10), 4).unwrap();
    assert!(w.busy_processes.is_empty());
    // No /proc/net/dev: the network never counts.
    let none = |ms| Snapshot { net_bytes: None, ..snap(ms, Vec::new()) };
    assert!(t.observe(&none(120_000), 5).unwrap().busy_processes.is_empty());
}

/// A chat's agent (acpmux, its adapter, the agent) idling above CPU_BUSY_PERCENT does not make
/// the machine busy; the same agent in a terminal, under a shell or under another agent does, and
/// so does what a chat's agent started (a build). The fleet's idle machines read busy from `claude`
/// and `opencode` alone every 3 to 5 minutes (2026-11-27, 109 of 211 kept lines).
#[test]
fn a_chats_own_agent_is_judged_by_its_chat_not_its_cpu() {
    let busy_after = |procs: Vec<ProcStat>| {
        let mut t = Tracker::default();
        let idle: Vec<ProcStat> =
            procs.iter().map(|p| ProcStat { ticks: 0, ..p.clone() }).collect();
        t.observe(&snap(0, idle), 1_000);
        t.observe(&snap(30_000, procs), 31_000).unwrap().busy_processes
    };
    let chat = || {
        vec![
            proc(1, "systemd", 0),
            child(10, 1, "acpmux", 0),
            child(11, 10, "node", 0),
            child(12, 11, "claude", 500),
            child(13, 10, "opencode", 500),
            child(16, 10, "node-MainThread", 500),
        ]
    };
    assert!(busy_after(chat()).is_empty(), "the chat says whether its agent works");

    let mut build = chat();
    build.push(child(14, 12, "bash", 0));
    build.push(child(15, 14, "cargo", 500));
    assert_eq!(busy_after(build), vec!["cargo".to_owned()], "what the agent runs still counts");

    let terminal = vec![
        proc(1, "systemd", 0),
        child(10, 1, "acpmux", 0),
        child(20, 10, "__terminal_host", 0),
        child(21, 20, "bash", 0),
        child(22, 21, "claude", 500),
    ];
    assert_eq!(busy_after(terminal), vec!["claude".to_owned()], "an agent in a terminal counts");

    let scripted = vec![proc(1, "systemd", 0), child(30, 1, "sh", 0), child(31, 30, "codex", 500)];
    assert_eq!(busy_after(scripted), vec!["codex".to_owned()], "an agent no chat started counts");

    let nested = vec![
        proc(1, "systemd", 0),
        child(10, 1, "acpmux", 0),
        child(12, 10, "claude", 0),
        child(40, 12, "claude", 500),
    ];
    assert_eq!(
        busy_after(nested),
        vec!["claude".to_owned()],
        "an agent another agent started counts"
    );

    let orphan = vec![proc(1, "systemd", 0), child(50, 999, "claude", 500)];
    assert_eq!(busy_after(orphan), vec!["claude".to_owned()], "a parent not found is not a chat");
}

const TCP_CONNECTED: &str = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
   0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 111 1 0 100 0 0 10 0
   1: 0A00000F:D2F0 22B8D1A2:01BB 01 00000000:00000000 02:000A8B5E 00000000  1000        0 222 2 0 20 4 30 10 -1
   2: 0A00000F:D2F2 22B8D1A2:01BB 06 00000000:00000000 03:00000F9B 00000000     0        0 0 3 0
   3: 0A00000F:D2F4 22B8D1A2:01BB 01 00000000:00000000 02:000A8B5E 00000000  1000        0 333 2 0 20 4 30 10 -1
";

#[test]
fn connected_sockets_are_established_rows_with_an_inode() {
    assert_eq!(parse_connected(TCP_CONNECTED), Some(vec![222, 333]));
    assert_eq!(parse_connected("header\n   0: 0A00000F:D2F0\n"), None, "a garbled row: unknown");
    let dev = "  eth0: 10 0 0 0 0 0 0 0 20 0 0 0 0 0 0 0\ndocker0: 1 0 0 0 0 0 0 0 2 0 0 0 0 0 0 0\nveth9a: 3 0 0 0 0 0 0 0 4 0 0 0 0 0 0 0\n";
    assert_eq!(parse_bridge_bytes(dev), Some(1 + 2 + 3 + 4));
    assert_eq!(parse_bridge_bytes(NET_DEV), None);
}

/// Keepalives, the relay, the mesh and VPN daemons move bytes on a machine nobody uses (Leo,
/// 2026-12-03: "we already have subsecond pausing"): their transfer never holds it awake; a
/// download by any other process, an unowned socket or a container bridge still does.
#[test]
fn keepalive_traffic_never_holds_a_machine_awake() {
    let procs = || {
        vec![
            proc(1, "systemd", 0),
            child(10, 1, "acpmux", 0),
            child(12, 10, "claude", 0),
            proc(20, "warp-svc", 0),
            proc(21, "tailscaled", 0),
            proc(22, "cmux-rd", 0),
            proc(23, "curl", 0),
        ]
    };
    let busy_with = |users: Option<Vec<Option<(u32, String)>>>, bridge: (u64, u64)| {
        let at = |ms, bytes, bridge| Snapshot {
            net_bytes: Some(bytes),
            bridge_bytes: Some(bridge),
            net_users: users.clone(),
            ..snap(ms, procs())
        };
        let mut t = Tracker::default();
        t.observe(&at(0, 1_000_000, bridge.0), 1);
        // 6.4 MB in 30 s: well over the line.
        t.observe(&at(30_000, 7_400_000, bridge.1), 2).unwrap().busy_processes
    };
    let owned = |pairs: &[(u32, &str)]| {
        Some(pairs.iter().map(|(p, c)| Some((*p, (*c).to_owned()))).collect::<Vec<_>>())
    };
    let keepalive = owned(&[(20, "warp-svc"), (21, "tailscaled"), (22, "cmux-rd"), (12, "claude")]);
    assert!(busy_with(keepalive.clone(), (0, 0)).is_empty(), "keepalive and a chat's agent only");
    assert!(busy_with(owned(&[(5, "cmux-host"), (6, "sshd")]), (0, 0)).is_empty(), "system only");
    assert_eq!(
        busy_with(owned(&[(20, "warp-svc"), (23, "curl")]), (0, 0)),
        vec![NETWORK_BUSY.to_owned()],
        "a download beside the keepalives"
    );
    assert_eq!(busy_with(Some(vec![None]), (0, 0)), vec![NETWORK_BUSY.to_owned()], "unowned");
    assert_eq!(busy_with(None, (0, 0)), vec![NETWORK_BUSY.to_owned()], "no tables: bytes decide");
    assert_eq!(
        busy_with(keepalive, (0, 6_400_000)),
        vec![NETWORK_BUSY.to_owned()],
        "a container's download"
    );
}

#[test]
fn cloud_v2_agent_detection_requires_unit_and_agent_script() {
    let cg = "0::/system.slice/cloud-ts-machine.service\n";
    assert!(is_cloud_v2_agent_proc("bun", cg, b"bun\0/home/cmux/.cmux/cloud-v2/agent.js\0"));
    assert!(is_cloud_v2_agent_proc(
        "bun",
        cg,
        b"/usr/local/bin/bun\0/home/cmux/.cmux/cloud-v2/agent.js\0host-mcp\0"
    ));
    // A user bun dev server spawned inside the same systemd service cgroup must never be exempted.
    assert!(!is_cloud_v2_agent_proc("bun", cg, b"bun\0run\0dev\0"));
    assert!(!is_cloud_v2_agent_proc("bun", cg, b"bun\0/tmp/agent.js\0"));
    assert!(!is_cloud_v2_agent_proc(
        "bun",
        "0::/user.slice/user-1000.slice\n",
        b"bun\0/home/cmux/.cmux/cloud-v2/agent.js\0"
    ));
    assert!(!is_cloud_v2_agent_proc("node", cg, b"node\0/home/cmux/.cmux/cloud-v2/agent.js\0"));
}

/// Cloud v2's `cloud-ts-machine.service` (`bun .../.cmux/cloud-v2/agent.js`) holds loopback
/// proxy listeners, a control WebSocket, and ACP adapter + coding-agent children (`node-MainThread`
/// -> `claude`): none of those make an idle VM read busy, while a user `bun run dev` in the same
/// cgroup, a nested `claude`, or an agent's child `cargo` still does (cmux#77188).
#[cfg(unix)]
#[test]
fn cloud_v2_agent_listeners_sockets_and_chat_agents_do_not_block_idle() {
    use std::fs;
    use std::os::unix::fs::symlink;

    let root = tempfile::tempdir().unwrap();
    let r = root.path();
    let write_proc = |pid: u32, ppid: u32, comm: &str, ticks: u64, cgroup: &str, cmdline: &[u8]| {
        let fd_dir = r.join(format!("proc/{pid}/fd"));
        fs::create_dir_all(&fd_dir).unwrap();
        fs::write(
            r.join(format!("proc/{pid}/stat")),
            format!(
                "{pid} ({comm}) S {ppid} 1 1 0 -1 4194560 0 0 0 0 {ticks} 0 0 0 20 0 1 0 77 0 0"
            ),
        )
        .unwrap();
        fs::write(r.join(format!("proc/{pid}/cgroup")), cgroup).unwrap();
        fs::write(r.join(format!("proc/{pid}/cmdline")), cmdline).unwrap();
        fd_dir
    };

    let cg = "0::/system.slice/cloud-ts-machine.service\n";
    write_proc(1, 0, "systemd", 0, "0::/init.scope\n", b"/sbin/init\0");
    let agent_fd = write_proc(100, 1, "bun", 0, cg, b"bun\0/home/cmux/.cmux/cloud-v2/agent.js\0");
    // Agent holds a loopback LISTEN socket (inode 111, port 41000) and an ESTABLISHED control WS (inode 222).
    symlink("socket:[111]", agent_fd.join("10")).unwrap();
    symlink("socket:[222]", agent_fd.join("11")).unwrap();
    // Agent's ACP adapter (`node-MainThread`) and coding agent (`claude`).
    write_proc(110, 100, "node-MainThread", 0, cg, b"bun\0claude-agent-acp\0");
    write_proc(111, 110, "claude", 0, cg, b"claude\0");

    fs::create_dir_all(r.join("proc/net")).unwrap();
    fs::write(
        r.join("proc/net/tcp"),
        "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n\
   0: 0100007F:A028 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 111 1 0\n\
   1: 0A00000F:D2F0 22B8D1A2:01BB 01 00000000:00000000 02:000A8B5E 00000000  1000        0 222 2 0\n",
    )
    .unwrap();
    fs::write(
        r.join("proc/net/dev"),
        "Inter-|   Receive |  Transmit\n face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed\n  eth0: 1000 10 0 0 0 0 0 0 1000 10 0 0 0 0 0 0\n",
    )
    .unwrap();

    let s1 = read_snapshot(r, 0).unwrap();
    assert_eq!(s1.cloud_v2_agents, BTreeSet::from([100]));

    // Second probe: agent, adapter, and claude all spike CPU and eth0 moves 6.4 MB (mesh traffic).
    write_proc(100, 1, "bun", 500, cg, b"bun\0/home/cmux/.cmux/cloud-v2/agent.js\0");
    write_proc(110, 100, "node-MainThread", 500, cg, b"bun\0claude-agent-acp\0");
    write_proc(111, 110, "claude", 500, cg, b"claude\0");
    fs::write(
        r.join("proc/net/dev"),
        "Inter-|   Receive |  Transmit\n face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed\n  eth0: 6401000 100 0 0 0 0 0 0 1000 10 0 0 0 0 0 0\n",
    )
    .unwrap();
    let s2 = read_snapshot(r, 30_000).unwrap();

    let mut t = Tracker::default();
    assert!(t.observe(&s1, 1_000).is_none());
    let w = t.observe(&s2, 31_000).unwrap();
    assert!(!w.busy(), "idle Cloud v2 agent + adapter + claude should be quiet: {w:?}");

    // Now a user `bun run dev` inside the SAME cgroup opens port 3000 + a connected socket, and a
    // nested `claude` + child `cargo` spin CPU: every one of them must count as real workload.
    let dev_fd = write_proc(200, 111, "bun", 500, cg, b"bun\0run\0dev\0");
    symlink("socket:[333]", dev_fd.join("12")).unwrap();
    symlink("socket:[444]", dev_fd.join("13")).unwrap();
    write_proc(201, 111, "claude", 500, cg, b"claude\0");
    write_proc(202, 111, "bash", 0, cg, b"bash\0");
    write_proc(203, 202, "cargo", 500, cg, b"cargo\0test\0");
    fs::write(
        r.join("proc/net/tcp"),
        "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n\
   0: 0100007F:A028 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 111 1 0\n\
   1: 0A00000F:D2F0 22B8D1A2:01BB 01 00000000:00000000 02:000A8B5E 00000000  1000        0 222 2 0\n\
   2: 0100007F:0BB8 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 333 1 0\n\
   3: 0A00000F:D2F1 22B8D1A2:01BB 01 00000000:00000000 02:000A8B5E 00000000  1000        0 444 2 0\n",
    )
    .unwrap();
    fs::write(
        r.join("proc/net/dev"),
        "Inter-|   Receive |  Transmit\n face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed\n  eth0: 12801000 200 0 0 0 0 0 0 1000 10 0 0 0 0 0 0\n",
    )
    .unwrap();
    let s3 = read_snapshot(r, 60_000).unwrap();
    assert_eq!(s3.cloud_v2_agents, BTreeSet::from([100]), "user bun is not a Cloud v2 agent");
    let w = t.observe(&s3, 61_000).unwrap();
    assert_eq!(w.listening_ports, [3000], "only user bun's listener counts");
    assert_eq!(w.busy_processes, ["(network)", "bun", "cargo", "claude"]);
}
