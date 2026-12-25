use super::*;

const USER: &str = "/user.slice/user-1000.slice/user@1000.service";

#[test]
fn only_a_scope_in_a_chats_slice_is_one() {
    let chat = format!("{USER}/acpmuxsessions.slice/acpmuxsessions-ab12.slice/run-r1.scope");
    assert_eq!(scope_in(&format!("0::{chat}\n")), Some(chat.as_str()));
    assert_eq!(scope_in(&format!("0::{chat}/inner/more\n")), Some(chat.as_str()));
    let flat = format!("{USER}/acpmuxsessions.slice/run-r2.scope");
    assert_eq!(scope_in(&format!("3:cpu:/x\n0::{flat}\n")), Some(flat.as_str()));
    for other in [
        format!("{USER}/app.slice/acpmux.service"),
        format!("{USER}/app.slice/run-r3.scope"),
        format!("{USER}/acpmuxhosts.slice/acpmux-agent-host-7-t.scope"),
        format!("{USER}/acpmuxsessionsx.slice/run-r4.scope"),
        format!("{USER}/acpmuxsessions.slice"),
        "/".to_owned(),
    ] {
        assert_eq!(scope_in(&format!("0::{other}\n")), None, "{other}");
    }
}

#[test]
fn nothing_but_a_chats_scope_is_ended() {
    for path in ["", "/", "/user.slice", "/user.slice/run-r1.scope", "/acpmuxsessions.slice"] {
        assert!(end(path, &[]).is_err(), "{path}");
    }
}

fn process(pid: u32, parent: u32, argv: &str, names: &[&str]) -> held::Process {
    held::Process {
        pid,
        parent,
        argv: argv.split(' ').map(str::to_owned).collect(),
        names: names.iter().map(|&n| n.to_owned()).collect(),
    }
}

#[test]
fn cmuxs_own_processes_are_known_by_their_words() {
    for argv in [
        "/opt/cmux/current/bin/cmux --headless --state /s",
        "/home/u/.cmux/bin/cmux-tui server start --session cloud",
        "cmux remote-sidecar --session s --mux-socket /m",
        "cmux host serve --listen 127.0.0.1:0",
        "cmux host run --mode system",
        "cmux link serve --state-dir /s",
        "cmux-rd linux-host run",
        "acpmux daemon run --take-over",
        "cmux-tui __terminal-host --bootstrap-stdio --owner -:-@1",
        "/opt/cmux/store/9d74/cmux-tui daemon run",
        "/opt/cmux/store/9d74/cmux-tui __agent-host /h",
        "acpmux codex-pool-serve /s -- codex app-server",
        "/opt/brain host --daemon-socket /d --mux-home /m",
    ] {
        assert!(held::serves_more(&process(1, 0, argv, &[]).argv), "{argv}");
    }
    for argv in [
        "sleep 60",
        "chrome --headless",
        "sh -c cmux --headless",
        "cmux host ls",
        "acpmux codex-link -- codex app-server",
        "node server start",
    ] {
        assert!(!held::serves_more(&process(1, 0, argv, &[]).argv), "{argv}");
    }
}

/// An owner from before, its terminals and what runs in them are not the chat's, whoever their
/// parent is now; what the agent started is, in a terminal of the person's or not.
#[test]
fn an_owners_terminals_are_held_with_it() {
    let (terminal, mark) = ("CMUX_TUI_TERMINAL_ID", "ACPMUX_SESSION_ID");
    let scope = [
        process(10, 1, "cmux --headless", &[mark]),
        process(11, 10, "zsh", &[terminal]),
        process(12, 11, "vim", &[]),
        process(13, 1, "server-the-person-started", &[terminal]),
        process(20, 1, "node agent.js", &[terminal, mark]),
        process(21, 20, "sleep 60", &[]),
        process(22, 1, "sleep 60", &[]),
        process(30, 9, "zsh", &[]),
    ];
    let held = |moved: &[u32]| held::held(&scope, &moved.iter().copied().collect(), &[mark]);
    assert_eq!(held(&[]), [10, 11, 12, 13].into());
    // Started by one that already moved.
    assert_eq!(held(&[9]), [10, 11, 12, 13, 30].into());
}

/// A chat's scope in which `script` runs and the pids it prints, or None where no user manager
/// makes a scope (said on stderr).
#[cfg(target_os = "linux")]
fn chat<const N: usize>(script: &str) -> Option<(std::process::Child, [u32; N])> {
    use std::io::BufRead as _;
    let slice = format!("--slice={SLICE}.slice");
    let mut run = std::process::Command::new("systemd-run")
        .envs(user_manager())
        .args(["--user", "--scope", "--quiet", "--collect", &slice, "--", "bash", "-c", script])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .ok()?;
    let lines = std::io::BufReader::new(run.stdout.take()?).lines().map_while(Result::ok);
    let pids: Vec<u32> = lines.take(N).filter_map(|line| line.trim().parse().ok()).collect();
    let Ok(pids) = pids.try_into() else {
        eprintln!("NOT TESTED: no user manager makes a scope here");
        let _ = run.wait();
        return None;
    };
    Some((run, pids))
}

/// A plain program and a detached one with an empty environment.
#[cfg(target_os = "linux")]
const PROGRAMS: &str =
    "sleep 60 >/dev/null & echo $!; setsid env -i sleep 60 >/dev/null & echo $!; wait";

/// The same detached program, and an owner that never left the scope, with its terminal.
#[cfg(target_os = "linux")]
const OLD_OWNER: &str = "setsid env -i sleep 60 >/dev/null & echo $!; \
    (exec -a cmux sh -c 'sleep 60 >/dev/null & echo $!; wait' sh --headless) & echo $!; wait";

/// Whether `pid` is gone, now or within a second: the kernel counts a scope as empty a moment
/// before the last process it killed leaves the process list. One that was not killed runs for 60.
#[cfg(target_os = "linux")]
fn gone(pid: u32) -> bool {
    let began = std::time::Instant::now();
    while crate::pid::running(pid) {
        if began.elapsed() >= std::time::Duration::from_secs(1) {
            return false;
        }
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
    true
}

#[cfg(target_os = "linux")]
fn kill(pids: &[u32]) {
    let _ = std::process::Command::new("kill").args(pids.iter().map(u32::to_string)).status();
}

/// Ending one chat's scope ends its detached program too, leaves a program that left the scope
/// before, and touches nothing of another chat's.
#[cfg(target_os = "linux")]
#[test]
fn ending_a_chats_scope_ends_its_programs_and_no_others() {
    let Some((mut one, [left, detached])) = chat(PROGRAMS) else { return };
    let (mut two, [plain_two, detached_two]) = chat(PROGRAMS).expect("a second scope");
    let (scope, scope_two) = (of(detached).unwrap(), of(detached_two).unwrap());
    let moved = move_out(left, "cmux-process-test");
    let ended = end(&scope, &[]);
    let runs = crate::pid::running;
    let (ended_it, stays) = (gone(detached), runs(left));
    let other_runs = runs(plain_two) && runs(detached_two);
    let _ = end(&scope_two, &[]);
    kill(&[left]);
    let _ = (one.wait(), two.wait());
    assert_ne!(scope, scope_two, "each chat has a scope of its own");
    assert!(moved.unwrap(), "it was in the scope");
    assert_eq!(ended.unwrap(), Ended::All);
    assert!(ended_it, "a detached program outlived its chat's scope");
    assert!(stays, "a program that left the scope ended with it");
    assert!(other_runs, "ending one chat's scope ended another chat's programs");
}

/// An owner an older cmux started never left the scope: it moves out with its terminal, and what
/// the chat left behind ends.
#[cfg(target_os = "linux")]
#[test]
fn an_owner_that_never_left_outlives_the_chat_with_its_terminal() {
    let Some((mut run, [detached, a, b])) = chat(OLD_OWNER) else { return };
    let scope = of(detached).unwrap();
    let ended = end(&scope, &[]);
    let runs = crate::pid::running;
    let (ended_it, stay) = (gone(detached), runs(a) && runs(b));
    let out = of(a).is_none() && of(b).is_none();
    kill(&[a, b]);
    let _ = run.wait();
    assert_eq!(ended.unwrap(), Ended::All);
    assert!(ended_it, "a detached program outlived its chat's scope");
    assert!(stay, "an owner or its terminal ended with a chat");
    assert!(out, "they are still in the chat's scope");
}

/// Where it cannot move out, nothing in the scope is ended.
#[cfg(target_os = "linux")]
#[test]
fn a_scope_whose_owner_cannot_move_is_kept() {
    let Some((mut run, [detached, a, b])) = chat(OLD_OWNER) else { return };
    let scope = of(detached).unwrap();
    let ended = end_with(&scope, &[], |_, _| Err(io::Error::other("no answer")));
    let runs = crate::pid::running;
    let stay = runs(detached) && runs(a) && runs(b);
    kill(&[detached, a, b]);
    let _ = run.wait();
    assert_eq!(ended.unwrap(), Ended::Kept("no answer".to_owned()));
    assert!(stay, "a kept scope lost a program");
}
