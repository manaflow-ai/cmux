//! Scrollback across a reboot with terminals on the holder, the macOS
//! default (a1408, 2026-12-02: "The app relaunch after the 12:41 reboot
//! wiped terminal scrollback"). A reboot ends the daemon, the holder and
//! every shell; the next daemon respawns each tab with the screen and
//! scrollback it had, from the output store. The holder test of the same
//! reboot checks only that the shells come back.

use super::*;

const LINES: usize = 300;

/// A plain shell on the holder that printed [`LINES`] numbered lines and a
/// marker: (terminal id, surface, holder pid, shell pid).
fn printed_shell(daemon: &mut Daemon, name: &str) -> (String, u64, i32, i32) {
    let created = request(
        &daemon.socket,
        json!({"cmd": "run", "argv": ["/bin/sh"], "new_workspace": true, "name": name,
            "cols": 100, "rows": 30}),
    );
    let surface = created["surface"].as_u64().unwrap();
    daemon.track(surface);
    send(
        &daemon.socket,
        surface,
        &format!("seq -f '{name}-%g' 1 {LINES}; printf '{name}-%s\\n' done"),
    );
    screen_contains(&daemon.socket, surface, &format!("{name}-done"));
    let shell = shell_pid(&daemon.socket, surface);
    (created["terminal_id"].as_str().unwrap().to_string(), surface, parent_of(shell), shell)
}

/// Every line of `surface`'s scrollback and screen.
fn transcript(socket: &Path, surface: u64) -> Vec<String> {
    let copied = request(socket, json!({"cmd": "copy", "surface": surface, "mode": "scrollback"}));
    copied["text"]
        .as_str()
        .unwrap_or_default()
        .lines()
        .map(|line| line.trim_end().to_string())
        .collect()
}

/// The numbered lines of `name` that `lines` lacks.
fn missing(name: &str, lines: &[String]) -> Vec<usize> {
    (1..=LINES)
        .filter(|index| !lines.iter().any(|line| *line == format!("{name}-{index}")))
        .collect()
}

fn kill_all(pids: &[i32]) {
    for pid in pids {
        // SAFETY: SIGKILL of a holder or shell this test's daemon started.
        unsafe { libc::kill(*pid, libc::SIGKILL) };
    }
    for pid in pids {
        assert!(exits_within(*pid, Duration::from_secs(10)), "{pid} outlived its SIGKILL");
    }
}

/// After the restart: the respawned terminal shows every line it printed.
fn assert_kept(daemon: &mut Daemon, name: &str, terminal_id: &str, order: &str) {
    let surface = running_surface(&daemon.socket, terminal_id);
    daemon.track(surface);
    // The seed is in the terminal before its new shell prints.
    screen_contains(&daemon.socket, surface, "session restored");
    let lines = transcript(&daemon.socket, surface);
    let lost = missing(name, &lines);
    eprintln!("HOLDER-REBOOT order={order} lost={} of {LINES}", lost.len());
    assert!(
        lost.is_empty(),
        "{order}: the respawned terminal lost {} of {LINES} lines (first {:?}); it shows {} lines",
        lost.len(),
        lost.first(),
        lines.len()
    );
}

/// A crash then a reboot: every process killed at once, a new daemon.
#[test]
fn a_holder_terminal_keeps_its_scrollback_after_everything_is_killed() {
    let mut daemon = Daemon::start();
    let (terminal_id, _, holder, shell) = printed_shell(&mut daemon, "killall");
    std::thread::sleep(Duration::from_secs(2));
    daemon.sigkill();
    let _ = daemon.cleanup.drain(..).count();
    kill_all(&[shell, holder]);
    daemon.restart();
    assert_kept(&mut daemon, "killall", &terminal_id, "kill-all");
}

/// A reboot as macOS does it: SIGTERM to the daemon (it stores what it
/// has and exits), and the holder and the shells end too.
#[test]
fn a_holder_terminal_keeps_its_scrollback_after_a_logout_order_reboot() {
    let mut daemon = Daemon::start();
    let (terminal_id, _, holder, shell) = printed_shell(&mut daemon, "logout");
    std::thread::sleep(Duration::from_secs(2));
    if let Some(mut child) = daemon.child.take() {
        // SAFETY: SIGTERM to this test's own daemon child.
        unsafe { libc::kill(child.id() as libc::pid_t, libc::SIGTERM) };
        let _ = child.wait();
    }
    let _ = daemon.cleanup.drain(..).count();
    kill_all(&[shell, holder]);
    daemon.restart();
    assert_kept(&mut daemon, "logout", &terminal_id, "sigterm-then-kill");
}

/// The holder and the shells end first while the daemon still runs (it
/// respawns the tab on a new holder), then the daemon and that holder end.
#[test]
fn a_holder_terminal_keeps_its_scrollback_when_the_holder_dies_before_the_daemon() {
    let mut daemon = Daemon::start();
    let (terminal_id, surface, holder, shell) = printed_shell(&mut daemon, "holderfirst");
    std::thread::sleep(Duration::from_secs(2));
    kill_all(&[shell, holder]);
    // The daemon respawns it (a new shell on a new holder) with its screen.
    let deadline = Instant::now() + Duration::from_secs(20);
    let respawned = loop {
        let now = running_surface(&daemon.socket, &terminal_id);
        let pid = shell_pid(&daemon.socket, now);
        if pid != shell && alive(pid) {
            break now;
        }
        assert!(Instant::now() < deadline, "the tab was not respawned after its holder died");
        std::thread::sleep(Duration::from_millis(50));
    };
    let _ = surface;
    let first = transcript(&daemon.socket, respawned);
    eprintln!(
        "HOLDER-REBOOT order=holder-first first-respawn lost={}",
        missing("holderfirst", &first).len()
    );
    daemon.track(respawned);
    let new_shell = shell_pid(&daemon.socket, respawned);
    let new_holder = parent_of(new_shell);
    daemon.sigkill();
    let _ = daemon.cleanup.drain(..).count();
    kill_all(&[new_shell, new_holder]);
    daemon.restart();
    assert_kept(&mut daemon, "holderfirst", &terminal_id, "holder-first");
}
