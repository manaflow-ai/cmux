use super::*;

const G: u64 = 1 << 30;

fn budget(memory_max: u64, cpu_quota: u64) -> Budget {
    Budget { memory_max, cpu_quota, ..Default::default() }
}

fn get<'a>(vars: &'a [(&'static str, String)], key: &str) -> &'a str {
    vars.iter().find(|(k, _)| *k == key).map(|(_, v)| v.as_str()).unwrap()
}

#[test]
fn lane_19s_slot_sizes_tsgolint_and_cargo_to_its_room() {
    // fs-agent-lane-19, 2026-11-29: a 16.9 GB session ceiling on 32 cores at 75%.
    let vars = for_budget(&budget(16_900 << 20, 2400), 32);
    // 14.5 GiB of room: 6 tenths (8.7 GiB) for Claude Code's tool cgroup, where the harness's
    // commands run, and the values size to that share.
    assert_eq!(get(&vars, "GOMEMLIMIT"), "6237MiB");
    assert_eq!(get(&vars, "GOMAXPROCS"), "5");
    // 4 rustc at 2 GB in 8.7 GiB, not 24 at once, nor the tasks share's 2.
    assert_eq!(get(&vars, "CARGO_BUILD_JOBS"), "4");
    let room = (16_900u64 << 20) - 2 * G;
    // The tool cgroup's ceiling is the whole room; the share only sizes the values above.
    assert_eq!(get(&vars, "CLAUDE_CODE_TOOL_MEMORY_LIMIT"), room.to_string());

    // A background task runs in the tasks slice, the other 4 tenths (5.8 GiB).
    let tasks = for_tasks(&budget(16_900 << 20, 2400), 32);
    assert_eq!(get(&tasks, "GOMEMLIMIT"), "4158MiB");
    assert_eq!(get(&tasks, "GOMAXPROCS"), "3");
    assert_eq!(get(&tasks, "CARGO_BUILD_JOBS"), "2");
    assert!(!tasks.iter().any(|(k, _)| *k == "CLAUDE_CODE_TOOL_MEMORY_LIMIT"));
}

#[test]
fn a_background_task_takes_the_tasks_share_unless_someone_set_the_value() {
    let b = budget(16_900 << 20, 2400);
    let (harness, tasks) = (for_budget(&b, 32), for_tasks(&b, 32));
    let mut env: std::collections::BTreeMap<String, String> =
        harness.iter().map(|(k, v)| ((*k).to_owned(), v.clone())).collect();
    // The person's profile set its own job count.
    env.insert("CARGO_BUILD_JOBS".to_owned(), "12".to_owned());
    retarget(&mut env, &harness, &tasks);
    assert_eq!(env["GOMEMLIMIT"], "4158MiB");
    assert_eq!(env["GOMAXPROCS"], "3");
    assert_eq!(env["CARGO_BUILD_JOBS"], "12");
    // The tool cgroup's limit is Claude's, not the task's to change.
    assert_eq!(
        env["CLAUDE_CODE_TOOL_MEMORY_LIMIT"],
        get(&harness, "CLAUDE_CODE_TOOL_MEMORY_LIMIT")
    );
    // A key the harness never got (no ceiling then) is not added.
    let mut bare = std::collections::BTreeMap::new();
    retarget(&mut bare, &[], &tasks);
    assert!(bare.is_empty());
}

#[test]
fn cores_cap_the_jobs_when_memory_is_plenty() {
    let vars = for_budget(&budget(64 * G, 400), 32);
    assert_eq!(get(&vars, "GOMAXPROCS"), "4");
    assert_eq!(get(&vars, "CARGO_BUILD_JOBS"), "4");
    // No quota: every core of the host.
    let vars = for_budget(&budget(64 * G, 0), 8);
    assert_eq!(get(&vars, "CARGO_BUILD_JOBS"), "8");
}

#[test]
fn a_small_scope_still_runs_one_job_and_keeps_half_for_the_agent() {
    let vars = for_budget(&budget(2 * G, 800), 8);
    // The reserve is at most half the ceiling: 1 GiB of room.
    assert_eq!(get(&vars, "GOMEMLIMIT"), "430MiB");
    assert_eq!(get(&for_tasks(&budget(2 * G, 800), 8), "GOMEMLIMIT"), "286MiB");
    assert_eq!(get(&vars, "GOMAXPROCS"), "1");
    assert_eq!(get(&vars, "CARGO_BUILD_JOBS"), "1");
    assert_eq!(get(&vars, "CLAUDE_CODE_TOOL_MEMORY_LIMIT"), G.to_string());
}

#[test]
fn no_ceiling_sets_nothing() {
    assert!(for_budget(&budget(0, 2400), 32).is_empty());
    assert!(for_tasks(&budget(0, 2400), 32).is_empty());
}

#[cfg(target_os = "linux")]
#[test]
fn a_value_already_set_is_left_alone() {
    let env = std::collections::BTreeMap::from([(
        "ACPMUX_SESSION_MEMORY_MB".to_owned(),
        "8192".to_owned(),
    )]);
    let vars = for_session(&env, |k| k == "CARGO_BUILD_JOBS");
    assert!(vars.iter().all(|(k, _)| *k != "CARGO_BUILD_JOBS"));
    assert!(vars.iter().any(|(k, _)| *k == "GOMEMLIMIT"));
}
