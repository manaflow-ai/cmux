use super::*;
use crate::session_budget::Total;

#[test]
fn a_session_slice_nests_under_the_sessions_slice_and_keeps_only_letters_and_digits() {
    assert_eq!(slice_name("019a-b2c3_d4.e5").as_deref(), Some("acpmuxsessions-019ab2c3d4e5.slice"));
    assert_eq!(slice_name("--__"), None);
    let long = "a".repeat(200);
    assert_eq!(slice_name(&long).unwrap().len(), PREFIX.len() + 64 + ".slice".len());
    // One dash after the parent's name: a child of `acpmuxsessions.slice`, never deeper.
    let name = slice_name("x-y-z").unwrap();
    assert_eq!(name.matches('-').count(), 1);
    assert!(name.starts_with(&crate::session_scope::SESSIONS_SLICE.replace(".slice", "-")));
}

#[test]
fn the_slice_request_carries_only_the_limits_that_are_on() {
    let total = Total { memory_max: 1 << 30, tasks_max: Some(64), cpu_quota: 0 };
    let joined = busctl_args("acpmuxsessions-abc.slice", &total).join(" ");
    assert!(joined.starts_with("--user --quiet call org.freedesktop.systemd1 "), "{joined}");
    assert!(
        joined.contains("StartTransientUnit ssa(sv)a(sa(sv)) acpmuxsessions-abc.slice fail 3"),
        "{joined}"
    );
    assert!(joined.contains("MemoryMax t 1073741824 TasksMax t 64 0"), "{joined}");
    assert!(!joined.contains("CPUQuota"), "{joined}");
    assert!(already_exists("Unit acpmuxsessions-abc.slice already exists."));
    assert!(!already_exists("Access denied"));
}

#[test]
fn a_task_scope_in_a_session_slice_is_found_there() {
    let unit = crate::agent_host::scope::scope_unit(4242, "0a1b2c3d");
    let slice = "acpmuxsessions-abc.slice";
    let joined = crate::agent_host::scope::busctl_args_in(&unit, 4242, slice, &[]).join(" ");
    assert!(joined.contains("Slice s acpmuxsessions-abc.slice"), "{joined}");
    let cgroup = format!(
        "0::/user.slice/user-1000.slice/user@1000.service/acpmuxsessions.slice/{slice}/{unit}\n"
    );
    assert!(crate::agent_host::scope::names_scope_in(&cgroup, slice, &unit));
    assert!(!crate::agent_host::scope::names_scope(&cgroup, &unit));
}

#[test]
fn an_empty_session_slice_is_stopped_only_after_it_stayed_empty() {
    let mut sweep = Sweep::default();
    let t0 = Instant::now();
    let slices = vec![
        ("acpmuxsessions-a.slice".to_owned(), false),
        ("acpmuxsessions-b.slice".to_owned(), true),
    ];
    assert!(sweep.tick(&slices, t0).is_empty());
    assert!(sweep.tick(&slices, t0 + EMPTY_FOR / 2).is_empty());
    assert_eq!(sweep.tick(&slices, t0 + EMPTY_FOR), vec!["acpmuxsessions-a.slice".to_owned()]);
    // A scope joined again: the clock starts over.
    let mut sweep = Sweep::default();
    sweep.tick(&slices, t0);
    let busy = vec![("acpmuxsessions-a.slice".to_owned(), true)];
    sweep.tick(&busy, t0 + EMPTY_FOR / 2);
    assert!(sweep.tick(&slices, t0 + EMPTY_FOR).is_empty());
}

#[test]
fn the_sweep_reads_session_slices_and_their_scopes() {
    let dir = tempfile::tempdir().unwrap();
    let sessions = dir.path().join(crate::session_scope::SESSIONS_SLICE);
    std::fs::create_dir_all(sessions.join("acpmuxsessions-a.slice/acpmux-x.scope")).unwrap();
    std::fs::create_dir_all(sessions.join("acpmuxsessions-b.slice")).unwrap();
    std::fs::create_dir_all(sessions.join("run-u1.scope")).unwrap();
    let mut got = session_slices(&dir.path().to_string_lossy());
    got.sort();
    assert_eq!(
        got,
        vec![
            ("acpmuxsessions-a.slice".to_owned(), true),
            ("acpmuxsessions-b.slice".to_owned(), false)
        ]
    );
}

#[test]
fn a_sessions_tasks_share_one_slice_inside_its_slice_at_the_total_less_the_reserve() {
    // cmux#68189's follow-up (p4's census, 2026-11-29): two task scopes each at the session's
    // total less 2 GiB filled the session slice together (vm-75b809b6, 4 of 4 slice-cap kills).
    let group = tasks_slice_name("019a-b2c3").unwrap();
    assert_eq!(group, "acpmuxsessions-019ab2c3-tasks.slice");
    // Its dashes nest it under the session's slice, which nests under `acpmuxsessions.slice`.
    assert!(group.starts_with(&slice_name("019a-b2c3").unwrap().replace(".slice", "-")));
    assert_eq!(tasks_slice_name("--"), None);

    let gib = 1u64 << 30;
    #[expect(
        clippy::needless_update,
        reason = "the test-literal gate wants `..Default::default()` so a new field can't break it"
    )]
    let total =
        Total { memory_max: 16 * gib, tasks_max: Some(512), cpu_quota: 2400, ..Default::default() };
    let tasks = tasks_total(&total);
    // 14 GiB of room: 4 tenths for the tasks, 6 for Claude Code's tool cgroup, never more.
    assert_eq!(tasks.memory_max, 14 * gib - 14 * gib / 10 * 6);
    let tools = crate::session_budget::tool_room(16 * gib);
    assert!(tasks.memory_max + tools <= 14 * gib);
    // CPU and task counts stay the session slice's alone.
    assert_eq!((tasks.tasks_max, tasks.cpu_quota), (None, 0));
    // A small total keeps half for its harness; no memory total, no group.
    assert_eq!(tasks_total(&Total { memory_max: 2 * gib, ..total }).memory_max, gib - gib / 10 * 6);
    assert!(!tasks_total(&Total { memory_max: 0, ..total }).on());

    let joined = busctl_args(&group, &tasks).join(" ");
    assert!(joined.contains(&format!("{group} fail 2")), "{joined}");
    assert!(joined.contains(&format!("MemoryMax t {}", tasks.memory_max)), "{joined}");

    // A task scope placed there is found there.
    let unit = crate::agent_host::scope::scope_unit(7, "0a1b2c3d");
    let cgroup = format!(
        "0::/user.slice/user-1000.slice/user@1000.service/acpmuxsessions.slice/\
         acpmuxsessions-019ab2c3.slice/{group}/{unit}\n"
    );
    assert!(crate::agent_host::scope::names_scope_in(&cgroup, &group, &unit));
}

#[test]
fn a_session_slice_whose_only_scopes_are_in_its_tasks_slice_is_busy() {
    let dir = tempfile::tempdir().unwrap();
    let sessions = dir.path().join(crate::session_scope::SESSIONS_SLICE);
    std::fs::create_dir_all(
        sessions.join(
            "acpmuxsessions-a.slice/acpmuxsessions-a-tasks.slice/acpmux-agent-host-1-x.scope",
        ),
    )
    .unwrap();
    std::fs::create_dir_all(sessions.join("acpmuxsessions-b.slice/acpmuxsessions-b-tasks.slice"))
        .unwrap();
    let mut got = session_slices(&dir.path().to_string_lossy());
    got.sort();
    assert_eq!(
        got,
        vec![
            ("acpmuxsessions-a.slice".to_owned(), true),
            ("acpmuxsessions-b.slice".to_owned(), false)
        ]
    );
}

#[test]
fn a_background_tasks_scope_is_not_an_agents() {
    assert!(is_agent_scope("run-r2e782cc735b84b80.scope"));
    assert!(!is_agent_scope("acpmux-agent-host-4242-1a2b.scope"));
    assert!(!is_agent_scope("acpmuxsessions-019ab2c3-tasks.slice"));
    assert!(!is_agent_scope("cgroup.procs"));
}

#[test]
fn only_a_scope_right_in_the_shared_slice_is_taken_from_the_agent() {
    let shared = "/user.slice/user@1000.service/acpmuxsessions.slice";
    assert!(in_shared_slice(&format!("{shared}/run-r2e.scope")));
    assert!(!in_shared_slice(&format!("{shared}/acpmux-agent-host-4242-1a2b.scope")));
    assert!(!in_shared_slice(&format!("{shared}/acpmuxsessions-another.slice/run-r2e.scope")));
    assert!(!in_shared_slice("/system.slice/ssh.service"));
}

#[test]
fn a_daemon_in_a_system_service_finds_its_users_manager() {
    let user = "/user.slice/user-1000.slice/user@1000.service";
    let own = format!("0::{user}/app.slice/acpmux.service\n");
    assert_eq!(sessions_manager(&own, 7), user);
    assert_eq!(sessions_manager("0::/system.slice/acpmux.service\n", 1000), user);
}
