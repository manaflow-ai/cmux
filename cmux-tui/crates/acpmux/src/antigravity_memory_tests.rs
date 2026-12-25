use super::*;
use crate::agent::{command_env_cleared, harness_command};
use crate::config::{HarnessKind, HarnessProfile};
use std::collections::BTreeMap;

const GIB: u64 = 1 << 30;

fn profile(kind: HarnessKind, argv: &[&str], env: &[(&str, &str)]) -> HarnessProfile {
    let mut map: BTreeMap<String, String> =
        env.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect();
    // Isolate from the test runner's ambient environment (e.g. Linux heavy_tool_env).
    map.insert(crate::agent::REMOTE_ENV_POLICY_KEY.to_owned(), "1".to_owned());
    HarnessProfile {
        kind,
        argv: argv.iter().map(|s| (*s).to_owned()).collect(),
        env: map,
        description: None,
        fallback: None,
        family: None,
        models: Vec::new(),
        model: None,
        effort: None,
        policy: None,
    }
}

fn env_map(cmd: &tokio::process::Command) -> BTreeMap<String, String> {
    command_env_cleared(cmd).into_iter().collect()
}

#[test]
fn gomemlimit_scales_with_host_ram_and_clamps() {
    assert_eq!(gomemlimit_mib(None), DEFAULT_GOMEMLIMIT_MIB);
    assert_eq!(gomemlimit_mib(Some(0)), DEFAULT_GOMEMLIMIT_MIB);
    assert_eq!(gomemlimit_mib(Some(8 * GIB)), 768);
    assert_eq!(gomemlimit_mib(Some(16 * GIB)), 1024);
    assert_eq!(gomemlimit_mib(Some(24 * GIB)), 1536);
    assert_eq!(gomemlimit_mib(Some(32 * GIB)), 1536);
    assert_eq!(gomemlimit_mib(Some(48 * GIB)), 1536);
    assert_eq!(gomemlimit_mib(Some(128 * GIB)), 1536);
}

#[test]
fn go_runtime_env_sets_defaults_and_preserves_overrides() {
    let empty: Vec<(String, String)> = Vec::new();
    let defaults = go_runtime_env(Some(48 * GIB), &empty);
    assert_eq!(defaults, vec![(GOMEMLIMIT_ENV, "1536MiB".to_owned()), (GOGC_ENV, "50".to_owned())]);

    let custom_limit = vec![(GOMEMLIMIT_ENV.to_owned(), "4GiB".to_owned())];
    assert_eq!(go_runtime_env(Some(48 * GIB), &custom_limit), vec![(GOGC_ENV, "50".to_owned())]);

    let disabled_limit = vec![(GOMEMLIMIT_ENV.to_owned(), "off".to_owned())];
    assert_eq!(go_runtime_env(Some(48 * GIB), &disabled_limit), vec![(GOGC_ENV, "50".to_owned())]);

    let custom_gogc = vec![(GOGC_ENV.to_owned(), "100".to_owned())];
    assert_eq!(
        go_runtime_env(Some(16 * GIB), &custom_gogc),
        vec![(GOMEMLIMIT_ENV, "1024MiB".to_owned())]
    );

    let both = vec![
        (GOMEMLIMIT_ENV.to_owned(), "2GiB".to_owned()),
        (GOGC_ENV.to_owned(), "75".to_owned()),
    ];
    assert!(go_runtime_env(Some(48 * GIB), &both).is_empty());
}

#[test]
fn harness_command_injects_go_runtime_defaults_for_antigravity_and_preserves_overrides() {
    let cwd = std::env::temp_dir();
    let expected_limit = format!("{}MiB", gomemlimit_mib(crate::hub_parts::ram_total()));

    // Standard `agy acp` profile receives GOMEMLIMIT and GOGC defaults.
    let agy = profile(HarnessKind::Acp, &["/usr/local/bin/agy", "acp"], &[]);
    let cmd = harness_command("antigravity", &agy, &cwd, None, Some(("s1", "agy-1"))).unwrap();
    let vars = env_map(&cmd);
    assert_eq!(vars.get(GOMEMLIMIT_ENV).map(String::as_str), Some(expected_limit.as_str()));
    assert_eq!(vars.get(GOGC_ENV).map(String::as_str), Some(DEFAULT_GOGC));

    // Numbered Antigravity account profile (`antigravity-6`) receives defaults too.
    let mut numbered = profile(HarnessKind::Acp, &["/usr/local/bin/agy", "acp"], &[]);
    numbered.family = Some("antigravity-6".to_owned());
    let cmd =
        harness_command("antigravity-6", &numbered, &cwd, None, Some(("s2", "agy-2"))).unwrap();
    let vars = env_map(&cmd);
    assert_eq!(vars.get(GOMEMLIMIT_ENV).map(String::as_str), Some(expected_limit.as_str()));
    assert_eq!(vars.get(GOGC_ENV).map(String::as_str), Some(DEFAULT_GOGC));

    // Custom profile name running `agy` binary receives defaults.
    let custom_name = profile(HarnessKind::Acp, &["/opt/bin/agy", "acp"], &[]);
    let cmd = harness_command("my-custom-agent", &custom_name, &cwd, None, Some(("s3", "agy-3")))
        .unwrap();
    let vars = env_map(&cmd);
    assert_eq!(vars.get(GOMEMLIMIT_ENV).map(String::as_str), Some(expected_limit.as_str()));
    assert_eq!(vars.get(GOGC_ENV).map(String::as_str), Some(DEFAULT_GOGC));

    // Explicit user overrides in profile env are preserved verbatim.
    let overridden = profile(
        HarnessKind::Acp,
        &["/usr/local/bin/agy", "acp"],
        &[(GOMEMLIMIT_ENV, "3GiB"), (GOGC_ENV, "100")],
    );
    let cmd =
        harness_command("antigravity", &overridden, &cwd, None, Some(("s4", "agy-4"))).unwrap();
    let vars = env_map(&cmd);
    assert_eq!(vars.get(GOMEMLIMIT_ENV).map(String::as_str), Some("3GiB"));
    assert_eq!(vars.get(GOGC_ENV).map(String::as_str), Some("100"));

    // `agents.envExclude` still removes injected defaults when requested.
    let excluded = profile(
        HarnessKind::Acp,
        &["/usr/local/bin/agy", "acp"],
        &[(crate::agent_env::EXCLUDE_MARKER, "GOMEMLIMIT,GOGC")],
    );
    let cmd = harness_command("antigravity", &excluded, &cwd, None, Some(("s5", "agy-5"))).unwrap();
    let vars = env_map(&cmd);
    assert!(!vars.contains_key(GOMEMLIMIT_ENV));
    assert!(!vars.contains_key(GOGC_ENV));
}

#[test]
fn harness_command_leaves_non_antigravity_harnesses_untouched() {
    let cwd = std::env::temp_dir();
    for (name, kind, argv) in [
        ("claude", HarnessKind::ClaudeStdio, &["claude"][..]),
        ("codex", HarnessKind::Acp, &["codex", "app-server"][..]),
        ("opencode", HarnessKind::Acp, &["opencode", "acp"][..]),
        ("gemini", HarnessKind::Acp, &["gemini", "--experimental-acp"][..]),
        ("antigravity", HarnessKind::Acp, &["agy_acp_server.par"][..]),
    ] {
        let p = profile(kind, argv, &[]);
        let cmd = harness_command(name, &p, &cwd, None, Some(("s-other", name))).unwrap();
        let vars = env_map(&cmd);
        assert!(
            !vars.contains_key(GOMEMLIMIT_ENV),
            "{name} ({argv:?}) must not receive default GOMEMLIMIT"
        );
        assert!(!vars.contains_key(GOGC_ENV), "{name} ({argv:?}) must not receive default GOGC");
    }
}

#[test]
fn rss_recycle_threshold_scales_and_honors_override() {
    assert_eq!(rss_recycle_threshold_bytes(None, None), Some(2048 * MIB));
    assert_eq!(rss_recycle_threshold_bytes(Some(8 * GIB), None), Some(1536 * MIB));
    assert_eq!(rss_recycle_threshold_bytes(Some(16 * GIB), None), Some(1536 * MIB));
    assert_eq!(rss_recycle_threshold_bytes(Some(24 * GIB), None), Some(2048 * MIB));
    assert_eq!(rss_recycle_threshold_bytes(Some(48 * GIB), None), Some(2048 * MIB));
    assert_eq!(rss_recycle_threshold_bytes(Some(48 * GIB), Some("0")), None);
    assert_eq!(rss_recycle_threshold_bytes(Some(48 * GIB), Some("1024")), Some(1024 * MIB));
    assert_eq!(rss_recycle_threshold_bytes(Some(48 * GIB), Some("not-a-num")), Some(2048 * MIB));
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn process_rss_bytes_reads_current_process() {
    let rss = process_rss_bytes(std::process::id()).expect("current process RSS readable");
    assert!(rss > 0, "expected positive RSS, got {rss}");
}
