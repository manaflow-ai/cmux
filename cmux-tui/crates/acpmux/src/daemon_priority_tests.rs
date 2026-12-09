use super::*;

fn os(args: &[&str]) -> Vec<std::ffi::OsString> {
    args.iter().map(std::ffi::OsString::from).collect()
}

#[test]
fn the_daemon_asks_below_default_and_back_to_default_from_an_agents_nice() {
    assert_eq!(nice_steps(0), vec![DAEMON_NICE]);
    // A daemon a CLI under an agent started inherited +5: at least back to the default.
    assert_eq!(nice_steps(5), vec![DAEMON_NICE, 0]);
    assert!(nice_steps(DAEMON_NICE).is_empty());
    assert!(nice_steps(-10).is_empty());
}

#[test]
fn a_refused_nice_keeps_the_daemon_and_says_why() {
    assert_eq!(lower_nice(0, |_| true), Knob::Took("-5".into()));
    assert_eq!(lower_nice(5, |s| s == 0), Knob::Took("0 (wanted -5)".into()));
    let refused = lower_nice(5, |_| false);
    assert_eq!(
        refused,
        Knob::Refused(
            "inherited nice 5 from caller, kept: lowering needs CAP_SYS_NICE or RLIMIT_NICE \
                 (ulimit -e)"
                .into()
        )
    );
    let mut asked = Vec::new();
    lower_nice(-10, |s| {
        asked.push(s);
        true
    });
    assert!(asked.is_empty(), "never raises a nice it was given");
}

#[test]
fn the_report_is_one_line_with_every_knob() {
    let report = Report {
        knobs: vec![
            ("nice", lower_nice(0, |_| false)),
            ("cpu.weight", weight_knob(Some("1000\n"), "cpu")),
            ("io.weight", weight_knob(None, "io")),
        ],
    };
    let line = report.line();
    assert!(!line.contains('\n'));
    assert_eq!(
        line,
        "daemon priority: nice refused, kept 0: lowering needs CAP_SYS_NICE or RLIMIT_NICE \
             (ulimit -e); cpu.weight took 1000; io.weight n/a (no io controller in this cgroup)"
    );
}

#[test]
fn a_daemon_in_a_unit_without_weights_asks_for_them_once() {
    let unit = "/user.slice/user-1006.slice/user@1006.service/app.slice/acpmux.service";
    assert!(raise_weight_at_runtime(unit, Some("100\n")));
    assert!(!raise_weight_at_runtime(unit, Some("1000\n")), "acpmux's own unit already has it");
    assert!(!raise_weight_at_runtime(unit, None), "no cpu controller: nothing to ask");
    let detached = "/user.slice/user-1006.slice/session-4.scope";
    assert!(!raise_weight_at_runtime(detached, Some("100")), "only its own unit");
    assert!(!raise_weight_at_runtime("/app.slice/acpmux.service.bak", Some("100")));
    assert_eq!(
        raised_knob(Some("100\n"), Some("1000\n")),
        Knob::Took("1000 (raised from 100 at runtime)".into())
    );
    let unit_text = crate::cli::hosts::SYSTEMD_UNIT;
    assert!(unit_text.contains(&format!("CPUWeight={UNIT_WEIGHT}\n")), "same as acpmux's unit");
    assert!(unit_text.contains(&format!("IOWeight={UNIT_WEIGHT}\n")));
    assert_eq!(
        raised_knob(Some("100"), None),
        Knob::Refused("kept 100: systemctl set-property failed".into())
    );
}

#[test]
fn only_daemon_run_is_the_daemon() {
    assert!(is_daemon_run(&os(&["daemon"])));
    assert!(is_daemon_run(&os(&["daemon", "run", "--take-over"])));
    assert!(is_daemon_run(&os(&["--json", "daemon", "run"])));
    assert!(!is_daemon_run(&os(&["daemon", "status"])));
    assert!(!is_daemon_run(&os(&["ls"])));
    assert!(!is_daemon_run(&os(&[])));
}

#[test]
fn a_cli_call_joins_the_daemon_only_where_it_weighs_more() {
    let agent = "/user.slice/user-1000.slice/user@1000.service/app.slice/acpmux-s1.scope";
    let unit = "/user.slice/user-1000.slice/user@1000.service/app.slice/acpmux.service";
    // An agent's hook at weight 50, the daemon's unit at 1000: it moves.
    assert!(join_target(agent, Some("50\n"), unit, Some("1000\n")));
    // No cpu controller where the call runs: it counts as the default 100.
    assert!(join_target(agent, None, unit, Some("1000")));
    // Already there, or the daemon no heavier, or its weight unknown: it stays.
    assert!(!join_target(unit, Some("1000"), unit, Some("1000")));
    assert!(!join_target(agent, Some("100"), unit, Some("100")));
    assert!(!join_target(agent, Some("50"), unit, None));
    assert!(!join_target(agent, Some("50"), unit, Some("garbage")));
    // Never the root cgroup, never an empty path.
    assert!(!join_target(agent, Some("50"), "/", Some("1000")));
    assert!(!join_target(agent, Some("50"), "", Some("1000")));
}

#[test]
fn a_cli_calls_join_trace_names_both_cgroups_the_kernel_reported() {
    let agent = "/user.slice/user-1000.slice/user@1000.service/app.slice/acpmux-s1.scope";
    let unit = "/user.slice/user-1000.slice/user@1000.service/app.slice/acpmux.service";
    assert_eq!(join_trace_line(true, Some(agent), Some(unit)), format!("moved {agent} {unit}\n"));
    assert_eq!(
        join_trace_line(false, Some(agent), Some(agent)),
        format!("stayed {agent} {agent}\n")
    );
    // No unified cgroup (macOS, cgroup v1): a dash, so the line still has three fields.
    assert_eq!(join_trace_line(false, None, None), "stayed - -\n");
}

#[test]
fn a_cli_call_stays_put_when_the_daemons_cgroup_cannot_be_reached() {
    let root = tempfile::tempdir().unwrap();
    let agent = "/user.slice/user-1000.slice/user@1000.service/app.slice/acpmux-s1.scope";
    let unit = "/user.slice/user-1000.slice/user@1000.service/app.slice/acpmux.service";
    let dir = |c: &str| root.path().join(c.trim_start_matches('/'));
    std::fs::create_dir_all(dir(agent)).unwrap();
    std::fs::write(dir(agent).join("cpu.weight"), "50\n").unwrap();
    // No lingering user manager: the cgroup the daemon recorded is gone.
    assert!(!join_at(root.path(), agent, unit));
    // Its weight readable but its cgroup.procs not writable (here a directory): it stays.
    std::fs::create_dir_all(dir(unit).join("cgroup.procs")).unwrap();
    std::fs::write(dir(unit).join("cpu.weight"), "1000\n").unwrap();
    assert!(!join_at(root.path(), agent, unit));
    // Reachable: the call writes itself in.
    std::fs::remove_dir(dir(unit).join("cgroup.procs")).unwrap();
    std::fs::write(dir(unit).join("cgroup.procs"), "").unwrap();
    assert!(join_at(root.path(), agent, unit));
    assert_eq!(std::fs::read_to_string(dir(unit).join("cgroup.procs")).unwrap(), "0");
}
