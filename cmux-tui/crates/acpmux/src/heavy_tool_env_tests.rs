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
    // 14.5 GiB of room: 6 tenths for Claude Code's tool cgroup, 4 for the tasks slice. The tools
    // size to the smaller share (5.8 GiB), since a tool may run under either cap.
    assert_eq!(get(&vars, "GOMEMLIMIT"), "4158MiB");
    assert_eq!(get(&vars, "GOMAXPROCS"), "3");
    // 2 rustc at 2 GB in 5.8 GiB, not 24 at once.
    assert_eq!(get(&vars, "CARGO_BUILD_JOBS"), "2");
    let room = (16_900u64 << 20) - 2 * G;
    assert_eq!(get(&vars, "CLAUDE_CODE_TOOL_MEMORY_LIMIT"), (room / 10 * 6).to_string());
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
    assert_eq!(get(&vars, "GOMEMLIMIT"), "286MiB");
    assert_eq!(get(&vars, "GOMAXPROCS"), "1");
    assert_eq!(get(&vars, "CARGO_BUILD_JOBS"), "1");
    assert_eq!(get(&vars, "CLAUDE_CODE_TOOL_MEMORY_LIMIT"), (G / 10 * 6).to_string());
}

#[test]
fn no_ceiling_sets_nothing() {
    assert!(for_budget(&budget(0, 2400), 32).is_empty());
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
