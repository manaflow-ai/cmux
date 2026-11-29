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
    // 14.9 GB of room: tsgolint's heap held at 70% of it, under the 6 GB x several it reached.
    assert_eq!(get(&vars, "GOMEMLIMIT"), "10396MiB");
    assert_eq!(get(&vars, "GOMAXPROCS"), "9");
    // 7 rustc at 2 GB in 14.9 GB, not 24 at once.
    assert_eq!(get(&vars, "CARGO_BUILD_JOBS"), "7");
    // Claude Code's own commands leave the harness's scope for a tool cgroup of the same room.
    assert_eq!(
        get(&vars, "CLAUDE_CODE_TOOL_MEMORY_LIMIT"),
        ((16_900u64 << 20) - 2 * G).to_string()
    );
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
    assert_eq!(get(&vars, "GOMEMLIMIT"), "716MiB");
    assert_eq!(get(&vars, "GOMAXPROCS"), "1");
    assert_eq!(get(&vars, "CARGO_BUILD_JOBS"), "1");
    assert_eq!(get(&vars, "CLAUDE_CODE_TOOL_MEMORY_LIMIT"), G.to_string());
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
