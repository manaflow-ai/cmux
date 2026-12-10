/// Only this user's `com.acpmux.daemon` job waits for the lock, and only on macOS.
#[test]
fn only_the_acpmux_launch_agent_waits_for_the_home() {
    assert_eq!(super::launchd_job(Some("com.acpmux.daemon")), cfg!(target_os = "macos"));
    assert!(!super::launchd_job(Some("com.cmuxterm.app.nightly.keepalive")));
    assert!(!super::launchd_job(Some("application.com.cmuxterm.app.nightly.1.2")));
    assert!(!super::launchd_job(None));
}

/// The per-home job a command starts waits too, so a `KeepAlive` copy of it never loops on
/// exit 75 while a take-over start serves the home (cmuxterm-hq #22842).
#[test]
fn the_per_home_job_waits_for_the_home() {
    let mac = cfg!(target_os = "macos");
    assert_eq!(super::launchd_job(Some("com.cmux.acpmux.daemon.077f602dcb3c3936")), mac);
    assert!(!super::launchd_job(Some("com.cmux.acpmux.daemon.")));
    assert!(!super::launchd_job(Some("com.cmux.acpmux.daemonx")));
}

/// Only the process systemd started is the unit's daemon: a `daemon run` started on demand by
/// something else in the unit's cgroup (`KillMode=process` keeps those across restarts) inherits
/// `SYSTEMD_EXEC_PID` with the main's pid and is not, so it yields instead of evicting the unit's
/// daemon (ask-ef274e60dd). With no `SYSTEMD_EXEC_PID` (systemd before 248) the cgroup decides.
#[test]
fn only_the_units_main_process_is_the_units_daemon() {
    let unit = "0::/user.slice/user-1000.slice/user@1000.service/app.slice/acpmux.service\n";
    let other =
        "0::/user.slice/user-1000.slice/user@1000.service/app.slice/acpmux-update.service\n";
    assert!(super::is_unit_main(unit, Some("4242"), 4242));
    assert!(!super::is_unit_main(unit, Some("4242"), 5151));
    assert!(super::is_unit_main(unit, None, 5151));
    assert!(!super::is_unit_main(unit, Some("not a pid"), 4242));
    assert!(!super::is_unit_main(other, Some("4242"), 4242));
    assert!(!super::is_unit_main(other, None, 4242));
}
