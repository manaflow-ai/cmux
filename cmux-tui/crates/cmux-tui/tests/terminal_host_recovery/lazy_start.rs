//! Lazy start (infinite-items-flat). Leo, 2026-11-19: "Lazy start: a
//! restored or never-shown tab doesn't spawn its shell until it is first
//! shown. It keeps its title, cwd and scrollback from the snapshot."
//!
//! With lazy start on (the default; the harness also sets `CMUX_TUI_LAZY_START=1`), a plain shell of a hidden workspace whose
//! host is gone after a reboot is parked (`relaunch.on_show`), not
//! respawned; an agent terminal, a command and the shell of the shown
//! workspace respawn as before. The parked shell starts on its first need,
//! once, with its previous screen, and the request that needed it goes on.

use std::io::Write as _;

use super::pty_custody::send_line;
use super::*;

const MARKER: &str = "session restored (previous process ended)";

/// A harness whose daemon runs with lazy start off.
fn lazy_off_harness(name: &str) -> RecoveryHarness {
    let mut harness = RecoveryHarness::start_unstarted(name);
    harness.extra_env.push(("CMUX_TUI_LAZY_START".into(), "0".into()));
    harness.restart();
    harness
}

fn lazy_harness(name: &str) -> RecoveryHarness {
    let mut harness = RecoveryHarness::start_unstarted(name);
    harness.extra_env.push(("CMUX_TUI_LAZY_START".into(), "1".into()));
    let trace = harness.dir.join("lazy-trace.log");
    harness.extra_env.push(("CMUX_TUI_LAZY_TRACE".into(), trace.display().to_string()));
    harness.restart();
    harness
}

fn workspaces(harness: &RecoveryHarness) -> Vec<serde_json::Value> {
    request(&harness.socket, serde_json::json!({"cmd":"list-workspaces"}))["workspaces"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

fn tab_named(harness: &RecoveryHarness, name: &str) -> serde_json::Value {
    workspaces(harness)
        .iter()
        .find(|workspace| workspace["name"] == name)
        .and_then(first_tab)
        .cloned()
        .unwrap_or_else(|| panic!("workspace {name} has no tab"))
}

/// A default shell in a new workspace `name`: (internal terminal id,
/// incarnation, surface).
fn new_shell(harness: &RecoveryHarness, name: &str) -> (String, String, u64) {
    let created = request(&harness.socket, serde_json::json!({"cmd":"new-workspace","name":name}));
    let surface = created["surface"].as_u64().expect("new-workspace returned no surface");
    let terminal_id = tab_named(harness, name)["terminal_id"].as_str().unwrap().to_string();
    // Its first need starts it, when lazy start left it unstarted.
    request(&harness.socket, serde_json::json!({"cmd":"read-screen","surface":surface}));
    let resolved = request(
        &harness.socket,
        serde_json::json!({"cmd":"resolve-terminal","terminal_id":terminal_id}),
    );
    let incarnation = resolved["terminal_incarnation"].as_str().unwrap_or_default().to_string();
    (terminal_id, incarnation, surface)
}

/// Make the workspace `name` the shown one.
fn select(harness: &RecoveryHarness, name: &str) {
    let index = workspaces(harness)
        .iter()
        .position(|workspace| workspace["name"] == name)
        .expect("no such workspace");
    request(&harness.socket, serde_json::json!({"cmd":"select-workspace","index":index}));
}

/// Mark the shell of `surface` as running a claude session.
fn start_agent(harness: &RecoveryHarness, name: &str, surface: u64) {
    let public_id = tab_named(harness, name)["terminal_resource_id"].as_str().unwrap().to_string();
    let mut hook = Command::new(bin())
        .args(["__agent-hook", "claude", "SessionStart"])
        .env("CMUX_TUI_SOCKET", &harness.socket)
        .env("CMUX_TUI_TERMINAL_ID", &public_id)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn the agent hook");
    hook.stdin.take().unwrap().write_all(b"{\"session_id\":\"lazy-1\"}\n").unwrap();
    assert!(hook.wait().unwrap().success());
    let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
    loop {
        let agents = request(&harness.socket, serde_json::json!({"cmd":"list-agents"}));
        if agents["agents"]
            .as_array()
            .into_iter()
            .flatten()
            .any(|agent| agent["surface"].as_u64() == Some(surface) && agent["agent"] == "claude")
        {
            return;
        }
        assert!(Instant::now() < deadline, "the hook never reached the terminal: {agents}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// A reboot: the daemon and every terminal host die, a new daemon starts.
fn reboot(harness: &mut RecoveryHarness, hosts: usize) {
    let records = wait_for_host_records(&harness.host_root(), hosts);
    harness.sigkill();
    for (_, record) in &records {
        // SAFETY: the record PID is a harness-owned terminal host.
        assert_eq!(unsafe { libc::kill(record.host_pid as libc::pid_t, libc::SIGKILL) }, 0);
    }
    // The starts counted after the reboot are its own: the first starts of
    // the set-up's never-started shells are not.
    if let Some(log) = harness.host_root().parent().map(|dir| dir.join("terminal-losses.jsonl")) {
        let _ = fs::remove_file(log);
    }
    harness.restart();
}

fn wait_for_respawn(harness: &RecoveryHarness, terminal_id: &str, old: &str) -> String {
    let deadline = Instant::now() + test_timeout(Duration::from_secs(15));
    loop {
        let resolved = request(
            &harness.socket,
            serde_json::json!({"cmd":"resolve-terminal","terminal_id":terminal_id}),
        );
        let incarnation = resolved["terminal_incarnation"].as_str().unwrap_or_default();
        if resolved["lifecycle"] == "running" && !incarnation.is_empty() && incarnation != old {
            return incarnation.to_string();
        }
        assert!(Instant::now() < deadline, "{terminal_id} was not respawned: {resolved}");
        std::thread::sleep(Duration::from_millis(25));
    }
}

/// Wait until the tab of workspace `name` is parked: dead, starting on show.
fn wait_for_parked(harness: &RecoveryHarness, name: &str) -> serde_json::Value {
    let deadline = Instant::now() + test_timeout(Duration::from_secs(15));
    loop {
        let tab = tab_named(harness, name);
        if tab["dead"] == true && tab["relaunch"]["on_show"] == true {
            return tab;
        }
        assert!(Instant::now() < deadline, "the tab of {name} was not parked: {tab}");
        std::thread::sleep(Duration::from_millis(25));
    }
}

fn respawn_count(harness: &RecoveryHarness, terminal_id: &str) -> usize {
    let log = harness.host_root().parent().map(|dir| dir.join("terminal-losses.jsonl"));
    log.and_then(|log| fs::read_to_string(log).ok())
        .unwrap_or_default()
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .filter(|line| line["terminal_id"] == terminal_id && line["event"] == "terminal_respawned")
        .count()
}

fn host_of(harness: &RecoveryHarness, terminal_id: &str) -> bool {
    load_terminal_host_records(&harness.host_root())
        .unwrap_or_default()
        .iter()
        .any(|(_, record)| record.terminal_id == terminal_id)
}

/// The hidden plain shell, the hidden agent and the hidden command of a
/// rebooted session, and the shell of the shown workspace: parked tab id
/// and the others' ids.
struct Rebooted {
    lazy: (String, String, u64),
    agent: (String, String),
    command: (String, String),
    front: (String, String),
}

/// A journal checkpoint, so the screens survive the reboot (a capture refuses
/// while a shell still writes; a retry under the same key is the client's).
fn checkpoint(harness: &RecoveryHarness) {
    let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
    loop {
        let checkpoint = request_response(
            &harness.socket,
            serde_json::json!({
                "protocol":"cmux.protocol/2",
                "type":"request",
                "id":"lazy-checkpoint",
                "operation":"session.journal.checkpoint.create",
                "idempotency_key":"lazy-checkpoint",
                "params":{"machine":"current","session":"current"},
            }),
        );
        if checkpoint["ok"] == true {
            return;
        }
        assert!(Instant::now() < deadline, "{checkpoint}");
        std::thread::sleep(Duration::from_millis(100));
    }
}

fn rebooted_session(harness: &mut RecoveryHarness) -> Rebooted {
    let lazy = new_shell(harness, "lazy");
    send_line(&harness.socket, lazy.2, "printf 'lazy-%s\\n' screen");
    wait_for_screen(&harness.socket, lazy.2, "lazy-screen\n");
    let (agent_id, agent_incarnation, agent_surface) = new_shell(harness, "agent");
    start_agent(harness, "agent", agent_surface);
    let command = run_cat_workspace(&harness.socket, 7, "command");
    let (front_id, front_incarnation, _) = new_shell(harness, "front");
    select(harness, "front");
    checkpoint(harness);
    reboot(harness, 4);
    Rebooted {
        lazy,
        agent: (agent_id, agent_incarnation),
        command,
        front: (front_id, front_incarnation),
    }
}

/// Restore: the hidden plain shell is parked with no host; the agent, the
/// command and the shown shell respawn as before. A read of its screen, its
/// first need, starts it once, below its previous screen, and returns that
/// screen.
#[test]
fn restore_parks_a_hidden_plain_shell_and_its_first_need_starts_it_once() {
    let _exclusive = exclusive_process_test();
    let mut harness = lazy_harness("lazy-restore");
    let session = rebooted_session(&mut harness);
    wait_for_respawn(&harness, &session.agent.0, &session.agent.1);
    wait_for_respawn(&harness, &session.command.0, &session.command.1);
    wait_for_respawn(&harness, &session.front.0, &session.front.1);
    let parked = wait_for_parked(&harness, "lazy");
    let (lazy_id, lazy_incarnation, _) = &session.lazy;
    assert!(!host_of(&harness, lazy_id), "the parked shell has a host");
    assert_eq!(respawn_count(&harness, lazy_id), 0);

    let surface = parked["surface"].as_u64().expect("the parked tab has a surface id");
    let started = Instant::now();
    let text = request(&harness.socket, serde_json::json!({"cmd":"read-screen","surface":surface}))
        ["text"]
        .as_str()
        .unwrap_or_default()
        .to_string();
    let first_need = started.elapsed();
    assert!(text.contains("lazy-screen"), "the first read lost the previous screen: {text}");
    assert!(text.contains(MARKER), "{text}");
    wait_for_respawn(&harness, lazy_id, lazy_incarnation);
    let prompt = wait_for_prompt(&harness, surface);
    eprintln!(
        "LAZY-START first-need read-screen ms={} prompt ms={}",
        first_need.as_millis(),
        prompt.as_millis() + first_need.as_millis()
    );
    let tab = tab_named(&harness, "lazy");
    assert_eq!(tab["dead"], false, "{tab}");
    assert!(tab["relaunch"].is_null(), "a started tab is no longer parked: {tab}");
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(respawn_count(&harness, lazy_id), 1);
}

/// The time from now until the shell of `surface` draws a prompt below the
/// marker line.
fn wait_for_prompt(harness: &RecoveryHarness, surface: u64) -> Duration {
    let started = Instant::now();
    let deadline = started + test_timeout(Duration::from_secs(10));
    loop {
        let text = request(
            &harness.socket,
            serde_json::json!({"cmd":"read-screen","surface":surface}),
        )["text"]
            .as_str()
            .unwrap_or_default()
            .to_string();
        let after = text.rsplit_once(MARKER).map_or("", |(_, after)| after);
        if after.lines().any(|line| {
            let line = line.trim_end();
            line.ends_with('$') || line.ends_with('#') || line.ends_with('%') || line.ends_with('>')
        }) {
            return started.elapsed();
        }
        assert!(Instant::now() < deadline, "no prompt below the marker: {text}");
        std::thread::sleep(Duration::from_millis(5));
    }
}

/// Another Mac shows a parked tab with `start: false`: it gets the saved screen as text, and the
/// tab stays parked with no shell. An attach that says nothing starts it, as before.
#[test]
fn an_attach_with_no_start_shows_a_parked_tab_and_starts_nothing() {
    let _exclusive = exclusive_process_test();
    let mut harness = lazy_harness("lazy-no-start");
    let session = rebooted_session(&mut harness);
    let parked = wait_for_parked(&harness, "lazy");
    let surface = parked["surface"].as_u64().unwrap();
    let identity = request(&harness.socket, serde_json::json!({"cmd":"identify"}));
    assert!(
        identity["capabilities"]
            .as_array()
            .is_some_and(|all| all.iter().any(|one| one == "attach-no-start-v1")),
        "{identity}"
    );

    // Twice: a second look (a reconnect) starts nothing either.
    for look in 0..2 {
        let shown = request(
            &harness.socket,
            serde_json::json!({
                "cmd":"attach-surface","surface":surface,"start":false,"cols":80,"rows":24,
            }),
        );
        assert_eq!(shown["parked"], true, "look {look}: {shown}");
        let screen = shown["screen"].as_str().unwrap_or_default();
        assert!(screen.contains("lazy-screen"), "look {look}: {shown}");
        assert!(!screen.contains(MARKER), "look {look}: {shown}");
        let tab = wait_for_parked(&harness, "lazy");
        assert_eq!(tab["surface"], parked["surface"], "{tab}");
        assert_eq!(respawn_count(&harness, &session.lazy.0), 0, "the look started the shell");
        assert!(!host_of(&harness, &session.lazy.0), "the look started a terminal host");
    }

    let (_held, first) = attach_and_hold(&harness, surface);
    assert!(first.contains("vt-state"), "{first}");
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(respawn_count(&harness, &session.lazy.0), 1);
}

/// Concurrent first needs (input from several clients at once) start the
/// parked shell exactly once, and every one of them is delivered.
#[test]
fn concurrent_first_needs_start_a_parked_shell_once() {
    let _exclusive = exclusive_process_test();
    let mut harness = lazy_harness("lazy-concurrent");
    let session = rebooted_session(&mut harness);
    let parked = wait_for_parked(&harness, "lazy");
    let surface = parked["surface"].as_u64().unwrap();
    let socket = harness.socket.as_path();
    std::thread::scope(|scope| {
        for index in 0..6 {
            scope.spawn(move || {
                let sent = request_response(
                    socket,
                    serde_json::json!({"cmd":"send","surface":surface,"text":format!("echo need-{index}\n")}),
                );
                assert_eq!(sent["ok"], true, "a first need was refused: {sent}");
            });
        }
    });
    let (lazy_id, lazy_incarnation, _) = &session.lazy;
    wait_for_respawn(&harness, lazy_id, lazy_incarnation);
    for index in 0..6 {
        let text = wait_for_screen(&harness.socket, surface, &format!("need-{index}\n"));
        assert!(text.contains(&format!("need-{index}\n")), "input {index} was lost: {text}");
    }
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(respawn_count(&harness, lazy_id), 1, "the parked shell started more than once");
}

/// A first-need path: its name and the request that makes the need.
type Need = (&'static str, fn(&RecoveryHarness, u64));

/// Each first-need path starts a parked shell: attach, input, paste, the
/// process query, a wait, and `select-workspace` (a show).
#[test]
fn every_first_need_path_starts_a_parked_shell() {
    let _exclusive = exclusive_process_test();
    let needs: [Need; 6] = [
        ("send-key", |harness, surface| {
            request(
                &harness.socket,
                serde_json::json!({"cmd":"send-key","surface":surface,"keys":["enter"]}),
            );
        }),
        ("paste", |harness, surface| {
            request(
                &harness.socket,
                serde_json::json!({"cmd":"send","surface":surface,"text":"echo pasted","paste":true}),
            );
        }),
        ("process-info", |harness, surface| {
            let info = request(
                &harness.socket,
                serde_json::json!({"cmd":"process-info","surface":surface}),
            );
            assert!(!info.is_null(), "no process info");
        }),
        ("copy", |harness, surface| {
            request(
                &harness.socket,
                serde_json::json!({"cmd":"copy","surface":surface,"mode":"scrollback"}),
            );
        }),
        ("attach-surface", |harness, surface| {
            let attached = request_response(
                &harness.socket,
                serde_json::json!({"id":1,"cmd":"attach-surface","surface":surface,"cols":80,"rows":24}),
            );
            // The first line is the attach stream's first frame, or a refusal.
            assert_ne!(attached["ok"], false, "attach was refused: {attached}");
        }),
        ("select-workspace", |harness, _| select(harness, "lazy")),
    ];
    for (name, need) in needs {
        let mut harness = lazy_harness(&format!("lazy-need-{name}"));
        let session = rebooted_session(&mut harness);
        let surface = wait_for_parked(&harness, "lazy")["surface"].as_u64().unwrap();
        need(&harness, surface);
        let (lazy_id, lazy_incarnation, _) = &session.lazy;
        wait_for_respawn(&harness, lazy_id, lazy_incarnation);
        std::thread::sleep(Duration::from_millis(300));
        assert_eq!(respawn_count(&harness, lazy_id), 1, "{name} did not start it exactly once");
    }
}

/// Off (`CMUX_TUI_LAZY_START=0`; on by default since #62069), the hidden
/// plain shell respawns at once, as before.
#[test]
fn without_lazy_start_a_hidden_plain_shell_respawns_at_once() {
    let _exclusive = exclusive_process_test();
    let mut harness = lazy_off_harness("lazy-off");
    let session = rebooted_session(&mut harness);
    let (lazy_id, lazy_incarnation, _) = &session.lazy;
    wait_for_respawn(&harness, lazy_id, lazy_incarnation);
    assert!(tab_named(&harness, "lazy")["relaunch"].is_null());
}

// Never-started tabs: a plain shell created where no client shows it.

/// The first pane of workspace `name`.
fn pane_of(harness: &RecoveryHarness, name: &str) -> u64 {
    workspaces(harness)
        .iter()
        .find(|workspace| workspace["name"] == name)
        .and_then(|workspace| workspace["screens"][0]["panes"][0]["id"].as_u64())
        .unwrap_or_else(|| panic!("workspace {name} has no pane"))
}

/// The tab of `surface` in the tree.
fn tab_of(harness: &RecoveryHarness, surface: u64) -> serde_json::Value {
    workspaces(harness)
        .iter()
        .flat_map(|workspace| workspace["screens"].as_array().cloned().unwrap_or_default())
        .flat_map(|screen| screen["panes"].as_array().cloned().unwrap_or_default())
        .flat_map(|pane| pane["tabs"].as_array().cloned().unwrap_or_default())
        .find(|tab| tab["surface"].as_u64() == Some(surface))
        .unwrap_or_else(|| panic!("no tab shows surface {surface}"))
}

/// An attach stream on `surface`, held open while it lives: a client that
/// shows the surface's workspace.
fn attach_and_hold(harness: &RecoveryHarness, surface: u64) -> (Box<dyn Write + Send>, String) {
    let stream = transport::connect(&harness.socket).unwrap();
    let mut writer = stream.try_clone_box().unwrap();
    let mut reader = BufReader::new(stream);
    writeln!(
        writer,
        "{}",
        serde_json::json!({"id":1,"cmd":"attach-surface","surface":surface,"cols":80,"rows":24})
    )
    .unwrap();
    let mut line = String::new();
    reader.read_line(&mut line).unwrap();
    std::thread::spawn(move || {
        let mut sink = String::new();
        while reader.read_line(&mut sink).is_ok_and(|read| read > 0) {
            sink.clear();
        }
    });
    (writer, line)
}

/// A new workspace's and a new tab's plain shells start no host where no
/// client shows them; the tab reads parked with the request's place, and a
/// read of its screen starts its first shell once, with no restore marker.
#[test]
fn a_never_shown_plain_shell_starts_on_its_first_need() {
    let _exclusive = exclusive_process_test();
    let harness = lazy_harness("lazy-new");
    let created =
        request(&harness.socket, serde_json::json!({"cmd":"new-workspace","name":"fresh"}));
    let surface = created["surface"].as_u64().expect("new-workspace returned no surface");
    let tab = tab_named(&harness, "fresh");
    let terminal_id = tab["terminal_id"].as_str().unwrap().to_string();
    assert!(!host_of(&harness, &terminal_id), "a never-shown shell got a host");
    assert_eq!(tab["dead"], true, "{tab}");
    assert_eq!(
        tab["relaunch"]["on_show"],
        true,
        "{tab}\nlazy trace:\n{}",
        fs::read_to_string(harness.dir.join("lazy-trace.log")).unwrap_or_default()
    );

    let added = request(
        &harness.socket,
        serde_json::json!({"cmd":"new-tab","pane":pane_of(&harness, "fresh"),"cwd":"/tmp"}),
    );
    let tab_surface = added["surface"].as_u64().expect("new-tab returned no surface");
    let added_tab = tab_of(&harness, tab_surface);
    let added_id = added_tab["terminal_id"].as_str().unwrap().to_string();
    assert!(!host_of(&harness, &added_id), "a never-shown new tab got a host");
    assert_eq!(added_tab["relaunch"]["cwd"], "/tmp", "{added_tab}");

    let started = Instant::now();
    send_line(&harness.socket, surface, "printf 'first-%s\\n' shell");
    let text = wait_for_screen(&harness.socket, surface, "first-shell\n");
    eprintln!("LAZY-START never-shown first input to output ms={}", started.elapsed().as_millis());
    assert!(text.contains("first-shell"), "the first input was lost: {text}");
    assert!(!text.contains(MARKER), "a new tab shows a restore marker: {text}");
    assert!(host_of(&harness, &terminal_id));
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(respawn_count(&harness, &terminal_id), 1);
    assert!(!host_of(&harness, &added_id), "the other tab started with it");
}

/// A command, a shell with its own environment, and a new tab in a
/// workspace a client shows start at once, as before.
#[test]
fn commands_and_shown_workspaces_start_at_once() {
    let _exclusive = exclusive_process_test();
    let harness = lazy_harness("lazy-eager");
    let (command_id, _) = run_cat_workspace(&harness.socket, 3, "command");
    assert!(host_of(&harness, &command_id), "a command waited for its first need");
    let with_env = request(
        &harness.socket,
        serde_json::json!({"cmd":"create-terminal","env":{"LAZY_PROBE":"1"},"create_workspace":true,"workspace_name":"env","key":"6f1d2c3a-0b4e-4f5a-9c7d-8e2f1a3b4c5d","origin":"cmux-next","mutation_id":"lazy-env-create"}),
    );
    let env_id = with_env["terminal_id"].as_str().expect("create-terminal returned no id");
    assert!(host_of(&harness, env_id), "a shell with its own environment waited");

    let created =
        request(&harness.socket, serde_json::json!({"cmd":"new-workspace","name":"shown"}));
    let first = created["surface"].as_u64().unwrap();
    // A client shows the workspace: its first tab starts on the attach.
    let _client = attach_and_hold(&harness, first);
    let shown_id = tab_named(&harness, "shown")["terminal_id"].as_str().unwrap().to_string();
    let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
    while !host_of(&harness, &shown_id) {
        assert!(Instant::now() < deadline, "the attach did not start the shown tab");
        std::thread::sleep(Duration::from_millis(25));
    }
    let added = request(
        &harness.socket,
        serde_json::json!({"cmd":"new-tab","pane":pane_of(&harness, "shown")}),
    );
    let added_id = tab_of(&harness, added["surface"].as_u64().unwrap())["terminal_id"]
        .as_str()
        .unwrap()
        .to_string();
    assert!(host_of(&harness, &added_id), "a new tab of a shown workspace waited");
}

/// Concurrent first needs of a never-started tab start it once.
#[test]
fn concurrent_first_needs_start_a_never_shown_shell_once() {
    let _exclusive = exclusive_process_test();
    let harness = lazy_harness("lazy-new-concurrent");
    let created =
        request(&harness.socket, serde_json::json!({"cmd":"new-workspace","name":"fresh"}));
    let surface = created["surface"].as_u64().unwrap();
    let terminal_id = tab_named(&harness, "fresh")["terminal_id"].as_str().unwrap().to_string();
    let socket = harness.socket.as_path();
    std::thread::scope(|scope| {
        for index in 0..6 {
            scope.spawn(move || {
                let sent = request_response(
                    socket,
                    serde_json::json!({"cmd":"send","surface":surface,"text":format!("echo need-{index}\n")}),
                );
                assert_eq!(sent["ok"], true, "a first need was refused: {sent}");
            });
        }
    });
    for index in 0..6 {
        let text = wait_for_screen(&harness.socket, surface, &format!("need-{index}\n"));
        assert!(text.contains(&format!("need-{index}\n")), "input {index} was lost: {text}");
    }
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(respawn_count(&harness, &terminal_id), 1, "it started more than once");
}

/// Off (`CMUX_TUI_LAZY_START=0`), a new workspace's shell starts at once.
#[test]
fn without_lazy_start_a_never_shown_shell_starts_at_once() {
    let _exclusive = exclusive_process_test();
    let harness = lazy_off_harness("lazy-new-off");
    request(&harness.socket, serde_json::json!({"cmd":"new-workspace","name":"fresh"}));
    let terminal_id = tab_named(&harness, "fresh")["terminal_id"].as_str().unwrap().to_string();
    assert!(host_of(&harness, &terminal_id));
}

/// `terminal-by-tab-v1`: a client that read the list while the shell was parked holds the tab's
/// `tab_resource_id` and no terminal id (`list-workspaces-slim-v2`). Asking by the tab starts
/// nothing and names the tab's slot; after the shell's first need the same ask names the
/// running terminal on that slot, and a close by the tab ends it.
#[test]
fn a_parked_tab_is_resolved_and_closed_by_its_tab_id() {
    let _exclusive = exclusive_process_test();
    let mut harness = lazy_harness("lazy-by-tab");
    let session = rebooted_session(&mut harness);
    wait_for_respawn(&harness, &session.front.0, &session.front.1);
    let parked = wait_for_parked(&harness, "lazy");
    let (lazy_id, lazy_incarnation, _) = &session.lazy;
    let surface = parked["surface"].as_u64().expect("the parked tab has a surface id");
    let tab = parked["tab_resource_id"].as_str().expect("the parked tab has a tab id").to_string();
    assert!(parked["terminal_id"].is_null(), "a parked row names no terminal: {parked}");

    let by_tab = |harness: &RecoveryHarness| {
        request_response(&harness.socket, serde_json::json!({"cmd":"resolve-terminal","tab":tab}))
    };
    let before = by_tab(&harness);
    eprintln!("BY-TAB parked reply={before}");
    if before["ok"] == true {
        assert_eq!(before["data"]["surface"], surface, "{before}");
        assert_ne!(before["data"]["lifecycle"], "running", "{before}");
    } else {
        assert_eq!(before["error"], "terminal_not_started", "{before}");
    }
    assert_eq!(respawn_count(&harness, lazy_id), 0, "asking by the tab started the shell");
    assert!(!host_of(&harness, lazy_id), "asking by the tab started a host");

    // The list is not read again: the shell starts (its first need) after it was read.
    request(&harness.socket, serde_json::json!({"cmd":"read-screen","surface":surface}));
    let incarnation = wait_for_respawn(&harness, lazy_id, lazy_incarnation);
    let after = by_tab(&harness);
    assert_eq!(after["ok"], true, "{after}");
    let after = &after["data"];
    assert_eq!(after["surface"], surface, "{after}");
    assert_eq!(after["terminal_id"], lazy_id.as_str(), "{after}");
    assert_eq!(after["terminal_incarnation"], incarnation.as_str(), "{after}");
    assert_eq!(after["lifecycle"], "running", "{after}");
    assert_eq!(after["tabs"], serde_json::json!([tab]), "{after}");

    let closed =
        request_response(&harness.socket, serde_json::json!({"cmd":"close-terminal","tab":tab}));
    assert_eq!(closed["ok"], true, "{closed}");
    assert_eq!(closed["data"]["terminal_id"], lazy_id.as_str(), "{closed}");
    let gone = request_response(
        &harness.socket,
        serde_json::json!({"cmd":"resolve-terminal","terminal_id":lazy_id}),
    );
    assert!(
        gone["ok"] == false || gone["data"]["lifecycle"] != "running",
        "the tab's terminal still runs: {gone}"
    );
}

/// One connection that declared `capabilities`: each request's reply, in order.
fn phone_asks(harness: &RecoveryHarness, requests: &[serde_json::Value]) -> Vec<serde_json::Value> {
    use std::io::BufRead as _;
    let stream = transport::connect(&harness.socket).unwrap();
    let mut writer = stream.try_clone_box().unwrap();
    let mut reader = std::io::BufReader::new(stream);
    let info = serde_json::json!({"cmd":"set-client-info","name":"iPhone","kind":"ios","capabilities":[
        "list-workspaces-limit-v1","list-workspaces-page-v1","list-workspaces-snapshot-v1",
        "list-workspaces-slim-v1","list-workspaces-slim-v2","list-workspaces-row-digest-v1",
    ]});
    std::iter::once(&info)
        .chain(requests)
        .map(|request| {
            writeln!(writer, "{request}").unwrap();
            let mut line = String::new();
            reader.read_line(&mut line).unwrap();
            serde_json::from_str::<serde_json::Value>(&line).unwrap()
        })
        .skip(1)
        .collect()
}

/// `list-workspaces-have-v1`: a phone that read the list before the daemon restarted holds a
/// cursor the new run cannot answer (`since_stale`). Saying which rows it holds (`have`), it is
/// answered a catch-up, and the rows it then holds are the rows a fresh read gives: each row
/// that the restart only numbered again came as its slot numbers.
#[test]
fn after_a_restart_a_have_catches_a_phone_up_to_the_rows_a_fresh_read_gives() {
    let _exclusive = exclusive_process_test();
    let mut harness = lazy_harness("lazy-list-have");
    let page = serde_json::json!({"cmd":"list-workspaces","limit":80,"snapshot":true});
    let session = rebooted_session(&mut harness);
    // Settled: the shown shell, the agent and the command run again, the hidden shell is parked.
    let running = [&session.front, &session.agent, &session.command]
        .map(|(id, incarnation)| (id.clone(), wait_for_respawn(&harness, id, incarnation)));
    wait_for_parked(&harness, "lazy");
    let before = phone_asks(&harness, std::slice::from_ref(&page)).remove(0);
    assert_eq!(before["ok"], true, "{before}");
    let held = before["data"]["workspaces"].as_array().unwrap().clone();
    assert!(held.len() >= 4, "{before}");
    let cursor =
        serde_json::json!({"epoch": before["data"]["epoch"], "seq": before["data"]["seq"]});
    let ids = held.iter().map(|row| row["id"].clone()).collect::<Vec<_>>();
    let digests = held.iter().map(|row| row["h"].as_str().expect("a digest")).collect::<String>();

    // A workspace made after the phone read: the restart then numbers every slot otherwise (the
    // numbers are given in the order of the stored rows; with the same rows they are the same).
    // It is shown when made; the workspace shown before is shown again, so the restart starts
    // the same shells and parks the new one.
    new_shell(&harness, "extra");
    select(&harness, "front");
    reboot(&mut harness, 4);
    for (id, incarnation) in &running {
        wait_for_respawn(&harness, id, incarnation);
    }
    wait_for_parked(&harness, "lazy");
    wait_for_parked(&harness, "extra");
    let replies = phone_asks(
        &harness,
        &[
            serde_json::json!({"cmd":"list-workspaces","limit":80,"since":cursor}),
            serde_json::json!({"cmd":"list-workspaces","limit":80,"have":{"ids":ids,"digests":digests}}),
            page.clone(),
        ],
    );
    assert_eq!(replies[0]["data"]["since_stale"], true, "another run's cursor: {}", replies[0]);
    let caught = &replies[1]["data"];
    assert_eq!(caught["delta"], true, "{}", replies[1]);
    assert_eq!(caught["held"], true);
    let (changed, renumbered) =
        (caught["changed"].as_array().unwrap(), caught["renumbered"].as_array().unwrap());
    let names =
        changed.iter().map(|row| row["name"].as_str().unwrap_or_default()).collect::<Vec<_>>();
    assert_eq!(
        names,
        ["extra"],
        "only the row the phone does not hold comes whole: {}",
        replies[1]
    );
    eprintln!(
        "LIST-HAVE after restart: rows={} changed={} renumbered={} removed={} reply_bytes={} page_bytes={}",
        held.len(),
        changed.len(),
        renumbered.len(),
        caught["removed"].as_array().unwrap().len(),
        replies[1].to_string().len(),
        replies[2].to_string().len(),
    );
    // What the phone holds after the catch-up, by id.
    let mut rows = held
        .iter()
        .map(|row| (row["id"].as_u64().unwrap(), row.clone()))
        .collect::<std::collections::HashMap<_, _>>();
    for id in caught["removed"].as_array().unwrap() {
        rows.remove(&id.as_u64().unwrap());
    }
    for row in changed {
        rows.insert(row["id"].as_u64().unwrap(), row.clone());
    }
    let ends = caught["renumbered_h"].as_str().unwrap();
    for (index, entry) in renumbered.iter().enumerate() {
        let numbers = entry.as_array().unwrap();
        let row = rows.get_mut(&numbers[0].as_u64().unwrap()).expect("a renumbered row is held");
        let mut next = numbers[1..].iter().cloned();
        for screen in row["screens"].as_array_mut().unwrap() {
            for key in ["id", "active_pane"] {
                screen[key] = next.next().unwrap();
            }
            // These sessions have one pane to a screen: a leaf.
            assert_eq!(screen["layout"]["type"], "leaf", "{screen}");
            screen["layout"]["pane"] = next.next().unwrap();
            for pane in screen["panes"].as_array_mut().unwrap() {
                pane["id"] = next.next().unwrap();
                for tab in pane["tabs"].as_array_mut().unwrap() {
                    tab["surface"] = next.next().unwrap();
                }
            }
        }
        assert!(next.next().is_none(), "a slot for each number: {entry}");
        let digest =
            format!("{}{}", &row["h"].as_str().unwrap()[..12], &ends[index * 8..index * 8 + 8]);
        row["h"] = serde_json::json!(digest);
    }
    let fresh = replies[2]["data"]["workspaces"].as_array().unwrap();
    assert_eq!(fresh.len(), rows.len());
    for row in fresh {
        // Digest and all: the phone can say what it holds again.
        assert_eq!(&rows[&row["id"].as_u64().unwrap()], row);
    }
    assert!(!renumbered.is_empty(), "the restart numbered the slots again: {}", replies[1]);
    // The catch-up's cursor is this run's.
    let next = phone_asks(
        &harness,
        &[serde_json::json!({"cmd":"list-workspaces","limit":80,
            "since":{"epoch":caught["epoch"],"seq":caught["seq"]}})],
    );
    assert_eq!(next[0]["data"]["delta"], true, "{}", next[0]);
}

// A terminal the daemon starts again by itself (mux/terminal_respawn/shown.rs).

/// What the tab of workspace `name` lists of its title and directory.
fn title_and_directory(harness: &RecoveryHarness, name: &str) -> (String, String) {
    let tab = tab_named(harness, name);
    let text = |field: &str| tab[field].as_str().unwrap_or_default().to_string();
    (text("title"), text("cwd"))
}

/// A harness with one shell, in workspace "kept", that sits in a directory of its own, and what
/// its tab lists of its title and directory: (harness, terminal id, incarnation, listed).
fn kept_shell(name: &str) -> (RecoveryHarness, String, String, (String, String)) {
    kept_shell_with(name, false)
}

/// [`kept_shell`], with lazy start on or off.
fn kept_shell_with(name: &str, lazy: bool) -> (RecoveryHarness, String, String, (String, String)) {
    let mut harness = RecoveryHarness::start_unstarted(name);
    harness.extra_env.push(("CMUX_TUI_LAZY_START".into(), if lazy { "1" } else { "0" }.into()));
    // Each start waits, so the first list after a reboot reads the tab with no terminal.
    harness.extra_env.push(("CMUX_TUI_TEST_RESPAWN_BACKOFF_MS".into(), "2000,2000,2000".into()));
    harness.restart();
    let (terminal_id, incarnation, surface) = new_shell(&harness, "kept");
    let directory = fs::canonicalize(&harness.dir).unwrap().join("work");
    fs::create_dir_all(&directory).unwrap();
    let directory = directory.display().to_string();
    // The shell names its directory in its title at each prompt (the pair's rows read
    // "/Users/ec2-user" for both): after `cd`, both are this directory.
    send_line(&harness.socket, surface, &format!("cd {directory}"));
    let deadline = Instant::now() + test_timeout(Duration::from_secs(15));
    let listed = loop {
        let (title, cwd) = title_and_directory(&harness, "kept");
        if cwd == directory && title.contains("work") {
            break (title, cwd);
        }
        assert!(Instant::now() < deadline, "{}", tab_named(&harness, "kept"));
        std::thread::sleep(Duration::from_millis(25));
    };
    checkpoint(&harness);
    (harness, terminal_id, incarnation, listed)
}

/// After a restart the daemon starts a lost shell again under its tab. From its decision to the
/// new shell the tab has no terminal, and its row had an empty title and no directory, then both
/// again once the shell reported them: a phone that listed 1,004 workspaces right after a daemon
/// restart was told an empty title for 226 of them for 3.8 to 6.0 s, and read each of those rows
/// again (pair, 2026-12-14). The row lists the title the terminal had and the directory the new
/// shell starts in from the first list on, and the rows listed right after the restart are the
/// rows listed later.
#[test]
fn a_tab_whose_shell_starts_again_lists_its_title_and_directory_meanwhile() {
    let _exclusive = exclusive_process_test();
    let (mut harness, terminal_id, incarnation, listed) = kept_shell("respawn-row");
    reboot(&mut harness, 1);

    // The first list after the restart: the shell has not started yet.
    let first = tab_named(&harness, "kept");
    assert_eq!(first["terminal_state"], "adopting", "the window this test reads: {first}");
    assert_eq!(first["dead"], false, "{first}");
    assert_eq!(title_and_directory(&harness, "kept"), listed, "right after the restart: {first}");
    wait_for_respawn(&harness, &terminal_id, &incarnation);
    // And from the new shell on: the same row at every read.
    let until = Instant::now() + Duration::from_secs(3);
    while Instant::now() < until {
        assert_eq!(title_and_directory(&harness, "kept"), listed, "after the new shell started");
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(tab_named(&harness, "kept")["terminal_state"], "running");
}

/// The same when only the daemon died and its terminal's host lives on (what the pair killed):
/// the new daemon adopts the terminal, and until it has, the tab lists what the terminal showed.
/// The terminal is the same one after it, so the row never changes.
#[test]
fn a_tab_whose_terminal_is_adopted_again_lists_its_title_and_directory_meanwhile() {
    let _exclusive = exclusive_process_test();
    let (mut harness, terminal_id, incarnation, listed) = kept_shell("adopt-row");
    harness.sigkill();
    harness.restart();
    let until = Instant::now() + Duration::from_secs(3);
    while Instant::now() < until {
        let tab = tab_named(&harness, "kept");
        assert_eq!(tab["dead"], false, "{tab}");
        assert_eq!(title_and_directory(&harness, "kept"), listed, "after the restart: {tab}");
        std::thread::sleep(Duration::from_millis(20));
    }
    let resolved = request(
        &harness.socket,
        serde_json::json!({"cmd":"resolve-terminal","terminal_id":terminal_id}),
    );
    assert_eq!(resolved["terminal_incarnation"], incarnation.as_str(), "adopted: {resolved}");
}

/// After a reboot a hidden plain shell is parked: no host, started on its first need. Its tab
/// listed an empty title and no git branch until then, so every such row read differently than
/// before the reboot and changed again when its shell started (250 of 1,000 rows, 2026-12-14).
/// The parked tab lists the title its terminal showed last and the directory its shell starts
/// in, and still does once the shell has started.
#[test]
fn a_parked_tab_lists_the_title_and_directory_its_shell_had() {
    let _exclusive = exclusive_process_test();
    let (mut harness, terminal_id, incarnation, listed) = kept_shell_with("parked-row", true);
    new_shell(&harness, "front");
    select(&harness, "front");
    checkpoint(&harness);
    reboot(&mut harness, 2);

    let parked = wait_for_parked(&harness, "kept");
    assert_eq!(title_and_directory(&harness, "kept"), listed, "parked: {parked}");
    assert!(!host_of(&harness, &terminal_id), "the parked shell has a host");

    // Its first need starts it; the row reads the same from the start on.
    let surface = parked["surface"].as_u64().expect("the parked tab has a surface id");
    let read = request(&harness.socket, serde_json::json!({"cmd":"read-screen","surface":surface}));
    assert!(read["text"].is_string(), "{read}");
    let until = Instant::now() + Duration::from_secs(3);
    while Instant::now() < until {
        assert_eq!(title_and_directory(&harness, "kept"), listed, "after its first need");
        std::thread::sleep(Duration::from_millis(50));
    }
    wait_for_respawn(&harness, &terminal_id, &incarnation);
    assert_eq!(tab_named(&harness, "kept")["dead"], false);
}

/// A parked shell that never told its directory lists home, where it starts. Its new shell
/// then set a title, and the row lost its directory with the kept title: the tab's folder line
/// went from "~" to nothing and stayed so until the shell reported a directory, which a shell
/// with no integration never does (3 of 69 started parked shells; 2 still blank after 100 s,
/// pair 2026-12-15). The directory stays listed until the terminal reports one of its own.
#[test]
fn a_started_parked_shell_that_reports_no_directory_keeps_its_listed_one() {
    use std::os::unix::fs::PermissionsExt;

    let _exclusive = exclusive_process_test();
    let mut harness = RecoveryHarness::start_unstarted("parked-row-no-directory");
    harness.extra_env.push(("CMUX_TUI_LAZY_START".into(), "1".into()));
    // A shell that sets a title naming its process and never reports a directory.
    let shell = harness.dir.join("title-only-shell");
    fs::write(&shell, "#!/bin/sh\nprintf '\\033]0;shell-%s\\007' $$\nexec /bin/cat\n").unwrap();
    fs::set_permissions(&shell, fs::Permissions::from_mode(0o755)).unwrap();
    harness.extra_env.push(("SHELL".into(), shell.to_string_lossy().into_owned()));
    harness.restart();
    let (terminal_id, incarnation, _) = new_shell(&harness, "kept");
    let deadline = Instant::now() + test_timeout(Duration::from_secs(15));
    let before = loop {
        let (title, _) = title_and_directory(&harness, "kept");
        if title.starts_with("shell-") {
            break title;
        }
        assert!(Instant::now() < deadline, "{}", tab_named(&harness, "kept"));
        std::thread::sleep(Duration::from_millis(25));
    };
    new_shell(&harness, "front");
    select(&harness, "front");
    checkpoint(&harness);
    reboot(&mut harness, 2);

    let parked = wait_for_parked(&harness, "kept");
    let (title, directory) = title_and_directory(&harness, "kept");
    assert_eq!(title, before, "parked: {parked}");
    assert!(!directory.is_empty(), "the parked tab lists no directory: {parked}");

    let surface = parked["surface"].as_u64().expect("the parked tab has a surface id");
    let read = request(&harness.socket, serde_json::json!({"cmd":"read-screen","surface":surface}));
    assert!(read["text"].is_string(), "{read}");
    wait_for_respawn(&harness, &terminal_id, &incarnation);
    // The new shell sets its own title; the directory is listed at every read before and after.
    let deadline = Instant::now() + test_timeout(Duration::from_secs(15));
    let mut settled: Option<Instant> = None;
    loop {
        let tab = tab_named(&harness, "kept");
        let (title, listed) = title_and_directory(&harness, "kept");
        assert_eq!(listed, directory, "the row lost its directory (title {title}): {tab}");
        if title.starts_with("shell-") && title != before && settled.is_none() {
            settled = Some(Instant::now());
        }
        match settled {
            Some(at) if at.elapsed() > Duration::from_secs(2) => break,
            Some(_) => {}
            None => assert!(Instant::now() < deadline, "the new shell set no title: {tab}"),
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// A parked shell whose start fails for want of a PTY stays parked, and its row lost its title
/// and directory: 3 and 4 of 256 parked rows went from "~" to a blank folder line when the host
/// had 511 of 511 PTYs open, 2 per run until the next daemon start (pair, 2026-12-16). The row
/// of a tab that stays parked lists what it listed before the failed start.
#[test]
fn a_parked_tab_whose_start_finds_no_pty_lists_its_title_and_directory_still() {
    let _exclusive = exclusive_process_test();
    let (mut harness, terminal_id, _, listed) = kept_shell_with("parked-row-no-pty", true);
    new_shell(&harness, "front");
    select(&harness, "front");
    checkpoint(&harness);
    // Every start after the reboot finds no free PTY.
    harness.extra_env.push(("CMUX_TUI_TEST_RESPAWN_LAUNCH_FAILURES".into(), "1000".into()));
    reboot(&mut harness, 2);

    let parked = wait_for_parked(&harness, "kept");
    assert_eq!(title_and_directory(&harness, "kept"), listed, "parked: {parked}");

    // Its first need tries to start it; the start fails and the request with it.
    let surface = parked["surface"].as_u64().expect("the parked tab has a surface id");
    let _ = request_response(
        &harness.socket,
        serde_json::json!({"cmd":"read-screen","surface":surface}),
    );
    let deadline = Instant::now() + test_timeout(Duration::from_secs(15));
    loop {
        let tab = tab_named(&harness, "kept");
        if tab["end"]["launch_failure"] == "pty_capacity_exhausted" {
            break;
        }
        assert!(Instant::now() < deadline, "the start did not fail for want of a PTY: {tab}");
        std::thread::sleep(Duration::from_millis(25));
    }
    let until = Instant::now() + Duration::from_secs(2);
    while Instant::now() < until {
        let tab = tab_named(&harness, "kept");
        assert_eq!(tab["dead"], true, "{tab}");
        assert_eq!(tab["relaunch"]["on_show"], true, "the tab is no longer parked: {tab}");
        assert_eq!(title_and_directory(&harness, "kept"), listed, "after the failed start: {tab}");
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(!host_of(&harness, &terminal_id), "the failed start left a host");
}
