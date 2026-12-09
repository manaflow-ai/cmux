//! PTYs AT THE CAP (2026-12-07, Lawrence's Mac at 492 of 511 PTYs): a shell that reported no
//! prompt mark (OSC 133 `A`) never parked, so the PTY reclaim and `park-tabs` kept every such
//! shell. After five Nightly update restarts in one night the daemon had 427 holder shells, 6
//! with a prompt mark: the handoff carries the screen, not the marks, and an adopted shell has
//! none until it draws its next prompt. 401 were idle zsh that ran no process, and the reclaim
//! refused each as `no_prompt`.
//!
//! The test restarts the daemon before it parks, as an update does: an adopted terminal keeps no
//! launch argv, so whether it runs an interactive shell comes from its relaunch record.
//!
//! The rule: an interactive shell (no `-c`, no script) that runs no process and holds its
//! terminal's foreground process group itself sits at its prompt, mark or not. A command shell
//! (`sh -c ...`) that sends no mark still never parks, and neither does a shell running a job.
//! Part of `holder_terminals.rs`; it uses that file's helpers.

use super::*;

/// The `park-tabs` refusal reason for `surface`, or `"parked"`.
fn park(socket: &Path, surface: u64) -> String {
    let answer = request(socket, json!({"cmd": "park-tabs", "surfaces": [surface]}));
    if answer["parked"].as_array().is_some_and(|parked| parked.contains(&json!(surface))) {
        return "parked".into();
    }
    answer["refused"]
        .as_array()
        .and_then(|refused| refused.iter().find(|row| row["surface"] == json!(surface)))
        .and_then(|row| row["reason"].as_str())
        .unwrap_or_else(|| panic!("park-tabs named neither result for {surface}: {answer}"))
        .to_string()
}

/// A terminal running `argv` in a new workspace, owned by the test: its surface and terminal id.
fn terminal(daemon: &mut Daemon, name: &str, argv: &[&str]) -> (u64, String) {
    let created = request(
        &daemon.socket,
        json!({"cmd": "run", "argv": argv, "new_workspace": true, "name": name,
            "cols": 80, "rows": 24}),
    );
    let surface = created["surface"].as_u64().unwrap();
    daemon.track(surface);
    (surface, created["terminal_id"].as_str().unwrap().to_string())
}

/// Types `line` into `terminal` as a person does (`terminal.input.write`): the terminal counts as
/// used, so `park-tabs`' waiver for a shell nobody used yet does not apply.
fn type_line(socket: &Path, terminal: &str, line: &str) {
    exited_ptys::v2(
        socket,
        "terminal.input.write",
        json!({"terminal": terminal, "text": format!("{line}\n")}),
        &format!("type-{terminal}-{}", line.len()),
    );
}

#[test]
fn an_adopted_shell_with_no_prompt_mark_parks_when_it_holds_the_foreground() {
    let mut daemon = Daemon::start();
    // `/bin/sh` sends no OSC 133: cmux has no shell integration for it.
    let (idle, idle_id) = terminal(&mut daemon, "idle-shell", &["/bin/sh"]);
    let (job, job_id) = terminal(&mut daemon, "job-shell", &["/bin/sh"]);
    let (command, command_id) =
        terminal(&mut daemon, "command-shell", &["/bin/sh", "-c", "read a; read b; read c"]);
    let (replaced, replaced_id) = terminal(&mut daemon, "exec-shell", &["/bin/sh"]);
    // Each was typed into, as a person does: no waiver for a shell nobody used applies.
    type_line(&daemon.socket, &idle_id, "echo IDLE-$((40+2))");
    screen_contains(&daemon.socket, idle, "IDLE-42");
    type_line(&daemon.socket, &job_id, "echo JOB-$((40+2)); sleep 600");
    screen_contains(&daemon.socket, job, "JOB-42");
    type_line(&daemon.socket, &command_id, "first");
    // `exec` puts the program in the shell's place: same pid, the foreground, no children.
    type_line(&daemon.socket, &replaced_id, "echo EXEC-$((40+2)); exec sleep 600");
    screen_contains(&daemon.socket, replaced, "EXEC-42");
    let deadline = Instant::now() + Duration::from_secs(10);
    let replaced_pid = shell_pid(&daemon.socket, replaced);
    while !command_line(replaced_pid).starts_with("sleep") {
        assert!(Instant::now() < deadline, "the shell never exec'd sleep");
        std::thread::sleep(Duration::from_millis(50));
    }

    // The daemon restarts, as on an update: it adopts each shell from the holder with no prompt
    // mark and no launch argv. Each is typed into again, so it counts as used by this daemon too
    // (`park-tabs` parks a shell nobody used since the start).
    daemon.sigkill();
    daemon.restart();
    let surface_of = |terminal: &str| running_surface(&daemon.socket, terminal);
    let (idle, job, command, replaced) = (
        surface_of(&idle_id),
        surface_of(&job_id),
        surface_of(&command_id),
        surface_of(&replaced_id),
    );
    type_line(&daemon.socket, &idle_id, "echo AFTER-$((40+2))");
    screen_contains(&daemon.socket, idle, "AFTER-42");
    type_line(&daemon.socket, &job_id, "typed while sleep runs");
    type_line(&daemon.socket, &command_id, "second");
    type_line(&daemon.socket, &replaced_id, "typed to sleep");

    let job_reason = park(&daemon.socket, job);
    let command_reason = park(&daemon.socket, command);
    let replaced_reason = park(&daemon.socket, replaced);
    let idle_reason = park(&daemon.socket, idle);
    eprintln!(
        "park-tabs after a daemon restart: idle shell with no mark: {idle_reason}; \
         shell running sleep: {job_reason}; sh -c 'read a; read b; read c': {command_reason}; \
         after exec sleep: {replaced_reason}"
    );
    assert_eq!(job_reason, "children", "a shell running a job keeps running");
    assert_eq!(command_reason, "no_prompt", "a command shell with no mark keeps running");
    assert_eq!(replaced_reason, "no_prompt", "a program the shell exec'd keeps running");
    assert_eq!(
        idle_reason, "parked",
        "an interactive shell at its prompt that sends no OSC 133 kept its PTY"
    );
}
