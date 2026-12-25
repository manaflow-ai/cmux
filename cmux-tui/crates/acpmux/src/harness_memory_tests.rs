use super::*;
use crate::agent::{command_env_cleared, harness_command};
use crate::antigravity_memory::{DEFAULT_GOGC, GOGC_ENV, GOMEMLIMIT_ENV, gomemlimit_mib};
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
fn js_heap_limit_scales_with_host_ram_and_clamps() {
    assert_eq!(js_heap_limit_mib(None), DEFAULT_JS_HEAP_MIB);
    assert_eq!(js_heap_limit_mib(Some(0)), DEFAULT_JS_HEAP_MIB);
    assert_eq!(js_heap_limit_mib(Some(8 * GIB)), 1024);
    assert_eq!(js_heap_limit_mib(Some(16 * GIB)), 1024);
    assert_eq!(js_heap_limit_mib(Some(24 * GIB)), 1536);
    assert_eq!(js_heap_limit_mib(Some(32 * GIB)), 2048);
    assert_eq!(js_heap_limit_mib(Some(48 * GIB)), 2048);
    assert_eq!(js_heap_limit_mib(Some(128 * GIB)), 2048);
    assert_eq!(bun_force_ram_bytes(Some(24 * GIB)), 1536 * MIB);
    assert_eq!(bun_force_ram_bytes(Some(48 * GIB)), 2048 * MIB);
}

#[test]
fn node_options_detection_and_merge_handle_all_forms_and_preserve_unrelated_flags() {
    assert!(!node_options_has_max_old_space_size(""));
    assert!(!node_options_has_max_old_space_size("--enable-source-maps"));
    assert!(!node_options_has_max_old_space_size(
        r#"--require "/tmp/my--max-old-space-size-plugin.js""#
    ));
    assert!(!node_options_has_max_old_space_size("-- --max-old-space-size=4096"));

    assert!(node_options_has_max_old_space_size("--max-old-space-size=4096"));
    assert!(node_options_has_max_old_space_size("--max-old-space-size 4096"));
    assert!(node_options_has_max_old_space_size("--max_old_space_size=4096"));
    assert!(node_options_has_max_old_space_size("--max_old_space_size 4096"));
    assert!(node_options_has_max_old_space_size("--max-old-space-size=0"));
    assert!(node_options_has_max_old_space_size(
        "--enable-source-maps --max-old-space-size=8192 --dns-result-order=ipv4first"
    ));

    assert_eq!(
        merge_node_options_heap_limit(None, 1536),
        Some("--max-old-space-size=1536".to_owned())
    );
    assert_eq!(
        merge_node_options_heap_limit(Some("   "), 1536),
        Some("--max-old-space-size=1536".to_owned())
    );
    assert_eq!(
        merge_node_options_heap_limit(Some("--enable-source-maps"), 2048),
        Some("--enable-source-maps --max-old-space-size=2048".to_owned())
    );
    assert_eq!(
        merge_node_options_heap_limit(Some("--enable-source-maps --max-old-space-size=4096"), 2048),
        None
    );
    assert_eq!(merge_node_options_heap_limit(Some("--max_old_space_size 3072"), 2048), None);
}

#[test]
fn classify_runtime_covers_every_known_harness_family() {
    let cases = [
        ("antigravity", HarnessKind::Acp, &["/usr/local/bin/agy", "acp"][..], HarnessRuntime::Go),
        ("antigravity-6", HarnessKind::Acp, &["/usr/local/bin/agy", "acp"][..], HarnessRuntime::Go),
        (
            "claude",
            HarnessKind::ClaudeStdio,
            &["/usr/local/bin/claude"][..],
            HarnessRuntime::NodeAndBun,
        ),
        (
            "claude-sr",
            HarnessKind::ClaudeStdio,
            &["/usr/local/bin/sr", "claude", "proxy"][..],
            HarnessRuntime::NodeAndBun,
        ),
        (
            "opencode",
            HarnessKind::Acp,
            &["/opt/bin/opencode", "acp"][..],
            HarnessRuntime::NodeAndBun,
        ),
        (
            "opencode-v2",
            HarnessKind::Acp,
            &["/opt/bin/opencode2", "acp"][..],
            HarnessRuntime::NodeAndBun,
        ),
        (
            "openrouter",
            HarnessKind::Acp,
            &["/opt/bin/opencode", "acp"][..],
            HarnessRuntime::NodeAndBun,
        ),
        (
            "github-copilot",
            HarnessKind::Acp,
            &["/opt/bin/opencode", "acp"][..],
            HarnessRuntime::NodeAndBun,
        ),
        ("omp", HarnessKind::Acp, &["/opt/bin/omp", "acp"][..], HarnessRuntime::NodeAndBun),
        (
            "oh-my-opencode",
            HarnessKind::Acp,
            &["/opt/bin/oh-my-opencode", "acp"][..],
            HarnessRuntime::NodeAndBun,
        ),
        ("pi", HarnessKind::Acp, &["/opt/homebrew/bin/pi-acp"][..], HarnessRuntime::Node),
        (
            "pi",
            HarnessKind::Acp,
            &["/opt/homebrew/bin/pi", "--mode", "rpc"][..],
            HarnessRuntime::Node,
        ),
        (
            "deepseek",
            HarnessKind::Acp,
            &["/opt/homebrew/bin/dsh", "--profile", "acp"][..],
            HarnessRuntime::Node,
        ),
        (
            "gemini",
            HarnessKind::Acp,
            &["/opt/homebrew/bin/gemini", "--experimental-acp"][..],
            HarnessRuntime::GeminiNode,
        ),
        ("openclaw", HarnessKind::Acp, &["/opt/bin/openclaw", "acp"][..], HarnessRuntime::Node),
        (
            "github-copilot-cli",
            HarnessKind::Acp,
            &["/opt/bin/copilot", "--acp"][..],
            HarnessRuntime::Node,
        ),
        (
            "prime",
            HarnessKind::Acp,
            &["/opt/bin/prime-agent", "--mode", "acp"][..],
            HarnessRuntime::Node,
        ),
        ("custom-node", HarnessKind::Acp, &["/usr/bin/node", "agent.js"][..], HarnessRuntime::Node),
        ("custom-bun", HarnessKind::Acp, &["/usr/bin/bun", "agent.ts"][..], HarnessRuntime::Bun),
        ("codex", HarnessKind::Acp, &["/opt/bin/codex", "app-server"][..], HarnessRuntime::None),
        (
            "codex-sr2",
            HarnessKind::Acp,
            &["/opt/bin/sr2", "codex", "app-server"][..],
            HarnessRuntime::None,
        ),
        ("kiro", HarnessKind::Acp, &["/opt/bin/kiro-cli", "acp"][..], HarnessRuntime::None),
        ("hermes", HarnessKind::Acp, &["/opt/bin/hermes", "acp"][..], HarnessRuntime::None),
        ("antigravity", HarnessKind::Acp, &["agy_acp_server.par"][..], HarnessRuntime::None),
        ("custom-native", HarnessKind::Acp, &["/usr/bin/true"][..], HarnessRuntime::None),
    ];
    for (name, kind, argv, expected) in cases {
        let p = profile(kind, argv, &[]);
        assert_eq!(
            classify_runtime(name, &p, argv[0]),
            expected,
            "runtime classification mismatch for {name} ({argv:?})"
        );
    }
}

#[test]
fn opt_out_env_disables_all_default_bounds() {
    for raw in ["1", "true", "TRUE", "yes", "on", " 1 "] {
        let env = vec![(DISABLE_DEFAULT_MEM_LIMITS_ENV.to_owned(), raw.to_owned())];
        assert!(default_mem_limits_disabled(&env), "expected {raw:?} to disable defaults");
        for rt in [
            HarnessRuntime::Go,
            HarnessRuntime::Node,
            HarnessRuntime::GeminiNode,
            HarnessRuntime::Bun,
            HarnessRuntime::NodeAndBun,
        ] {
            assert!(
                runtime_memory_env(rt, Some(48 * GIB), &env).is_empty(),
                "opt-out {raw:?} must suppress bounds for {rt:?}"
            );
        }
    }
    for raw in ["", "0", "false", "no", "off"] {
        let env = vec![(DISABLE_DEFAULT_MEM_LIMITS_ENV.to_owned(), raw.to_owned())];
        assert!(!default_mem_limits_disabled(&env), "expected {raw:?} to keep defaults enabled");
    }
}

#[test]
fn harness_command_injects_defaults_for_all_managed_runtimes() {
    let cwd = std::env::temp_dir();
    let ram = crate::hub_parts::ram_total();
    let expected_go = format!("{}MiB", gomemlimit_mib(ram));
    let expected_node = format!("--max-old-space-size={}", js_heap_limit_mib(ram));
    let expected_bun = bun_force_ram_bytes(ram).to_string();

    // Go: antigravity / agy
    let agy = profile(HarnessKind::Acp, &["/usr/local/bin/agy", "acp"], &[]);
    let vars =
        env_map(&harness_command("antigravity", &agy, &cwd, None, Some(("s1", "a"))).unwrap());
    assert_eq!(vars.get(GOMEMLIMIT_ENV).map(String::as_str), Some(expected_go.as_str()));
    assert_eq!(vars.get(GOGC_ENV).map(String::as_str), Some(DEFAULT_GOGC));
    assert!(!vars.contains_key(NODE_OPTIONS_ENV));
    assert!(!vars.contains_key(BUN_JSC_FORCE_RAM_SIZE_ENV));

    // Dual Node + Bun: claude, opencode, omp
    for (name, kind, argv) in [
        ("claude", HarnessKind::ClaudeStdio, &["/usr/local/bin/claude"][..]),
        ("opencode", HarnessKind::Acp, &["/opt/bin/opencode", "acp"][..]),
        ("omp", HarnessKind::Acp, &["/opt/bin/omp", "acp"][..]),
    ] {
        let p = profile(kind, argv, &[]);
        let vars = env_map(&harness_command(name, &p, &cwd, None, Some(("s2", name))).unwrap());
        assert_eq!(
            vars.get(NODE_OPTIONS_ENV).map(String::as_str),
            Some(expected_node.as_str()),
            "{name} missing default NODE_OPTIONS"
        );
        assert_eq!(
            vars.get(BUN_JSC_FORCE_RAM_SIZE_ENV).map(String::as_str),
            Some(expected_bun.as_str()),
            "{name} missing default BUN_JSC_forceRAMSize"
        );
        assert!(!vars.contains_key(GOMEMLIMIT_ENV));
        assert!(!vars.contains_key(GOGC_ENV));
    }

    // Node/V8: pi (pi-acp), deepseek (dsh), openclaw, copilot
    for (name, argv) in [
        ("pi", &["/opt/homebrew/bin/pi-acp"][..]),
        ("deepseek", &["/opt/homebrew/bin/dsh", "--profile", "acp"][..]),
        ("openclaw", &["/opt/bin/openclaw", "acp"][..]),
        ("github-copilot-cli", &["/opt/bin/copilot", "--acp"][..]),
    ] {
        let p = profile(HarnessKind::Acp, argv, &[]);
        let vars = env_map(&harness_command(name, &p, &cwd, None, Some(("s3", name))).unwrap());
        assert_eq!(
            vars.get(NODE_OPTIONS_ENV).map(String::as_str),
            Some(expected_node.as_str()),
            "{name} missing default NODE_OPTIONS"
        );
        assert!(!vars.contains_key(BUN_JSC_FORCE_RAM_SIZE_ENV));
        assert!(!vars.contains_key(GEMINI_CLI_NO_RELAUNCH_ENV));
    }

    // Gemini: Node/V8 + GEMINI_CLI_NO_RELAUNCH=true so gemini-cli does not relaunch at 50% host RAM
    let gemini =
        profile(HarnessKind::Acp, &["/opt/homebrew/bin/gemini", "--experimental-acp"], &[]);
    let vars = env_map(&harness_command("gemini", &gemini, &cwd, None, Some(("s4", "g"))).unwrap());
    assert_eq!(vars.get(NODE_OPTIONS_ENV).map(String::as_str), Some(expected_node.as_str()));
    assert_eq!(vars.get(GEMINI_CLI_NO_RELAUNCH_ENV).map(String::as_str), Some("true"));

    // Native Rust / Python: codex, kiro, hermes, legacy agy_acp_server.par left untouched
    for (name, argv) in [
        ("codex", &["/opt/bin/codex", "app-server"][..]),
        ("kiro", &["/opt/bin/kiro-cli", "acp"][..]),
        ("hermes", &["/opt/bin/hermes", "acp"][..]),
        ("antigravity", &["agy_acp_server.par"][..]),
    ] {
        let p = profile(HarnessKind::Acp, argv, &[]);
        let vars = env_map(&harness_command(name, &p, &cwd, None, Some(("s5", name))).unwrap());
        assert!(!vars.contains_key(GOMEMLIMIT_ENV), "{name} should not get GOMEMLIMIT");
        assert!(!vars.contains_key(GOGC_ENV), "{name} should not get GOGC");
        assert!(!vars.contains_key(NODE_OPTIONS_ENV), "{name} should not get NODE_OPTIONS");
        assert!(
            !vars.contains_key(BUN_JSC_FORCE_RAM_SIZE_ENV),
            "{name} should not get BUN_JSC_forceRAMSize"
        );
    }
}

#[test]
fn harness_command_preserves_explicit_overrides_and_unrelated_node_options() {
    let cwd = std::env::temp_dir();
    let expected_mib = js_heap_limit_mib(crate::hub_parts::ram_total());

    // Explicit NODE_OPTIONS with --max-old-space-size preserved verbatim (no overwrite/duplication).
    let pi_override = profile(
        HarnessKind::Acp,
        &["/opt/homebrew/bin/pi-acp"],
        &[(NODE_OPTIONS_ENV, "--enable-source-maps --max-old-space-size=4096")],
    );
    let vars =
        env_map(&harness_command("pi", &pi_override, &cwd, None, Some(("s1", "pi"))).unwrap());
    assert_eq!(
        vars.get(NODE_OPTIONS_ENV).map(String::as_str),
        Some("--enable-source-maps --max-old-space-size=4096")
    );

    // Explicit unrelated NODE_OPTIONS flags are preserved when appending --max-old-space-size.
    let dsh_existing = profile(
        HarnessKind::Acp,
        &["/opt/homebrew/bin/dsh", "--profile", "acp"],
        &[(NODE_OPTIONS_ENV, "--enable-source-maps")],
    );
    let vars = env_map(
        &harness_command("deepseek", &dsh_existing, &cwd, None, Some(("s2", "dsh"))).unwrap(),
    );
    assert_eq!(
        vars.get(NODE_OPTIONS_ENV).map(String::as_str),
        Some(format!("--enable-source-maps --max-old-space-size={expected_mib}").as_str())
    );

    // Explicit Claude/OpenCode overrides for both NODE_OPTIONS and BUN_JSC_forceRAMSize preserved.
    let claude_override = profile(
        HarnessKind::ClaudeStdio,
        &["/usr/local/bin/claude"],
        &[
            (NODE_OPTIONS_ENV, "--max_old_space_size 6144"),
            (BUN_JSC_FORCE_RAM_SIZE_ENV, "4294967296"),
        ],
    );
    let vars = env_map(
        &harness_command("claude", &claude_override, &cwd, None, Some(("s3", "c"))).unwrap(),
    );
    assert_eq!(vars.get(NODE_OPTIONS_ENV).map(String::as_str), Some("--max_old_space_size 6144"));
    assert_eq!(vars.get(BUN_JSC_FORCE_RAM_SIZE_ENV).map(String::as_str), Some("4294967296"));

    // Explicit Gemini GEMINI_CLI_NO_RELAUNCH override preserved verbatim.
    let gemini_override = profile(
        HarnessKind::Acp,
        &["/opt/homebrew/bin/gemini", "--experimental-acp"],
        &[(GEMINI_CLI_NO_RELAUNCH_ENV, "")],
    );
    let vars = env_map(
        &harness_command("gemini", &gemini_override, &cwd, None, Some(("s4", "g"))).unwrap(),
    );
    assert_eq!(vars.get(GEMINI_CLI_NO_RELAUNCH_ENV).map(String::as_str), Some(""));
}

#[test]
fn harness_command_honors_global_opt_out_and_env_exclude() {
    let cwd = std::env::temp_dir();

    // Global opt-out disables defaults for Go, Node, Gemini, and Bun harnesses alike.
    for (name, kind, argv) in [
        ("antigravity", HarnessKind::Acp, &["/usr/local/bin/agy", "acp"][..]),
        ("claude", HarnessKind::ClaudeStdio, &["/usr/local/bin/claude"][..]),
        ("opencode", HarnessKind::Acp, &["/opt/bin/opencode", "acp"][..]),
        ("pi", HarnessKind::Acp, &["/opt/homebrew/bin/pi-acp"][..]),
        ("deepseek", HarnessKind::Acp, &["/opt/homebrew/bin/dsh", "--profile", "acp"][..]),
        ("gemini", HarnessKind::Acp, &["/opt/homebrew/bin/gemini", "--experimental-acp"][..]),
    ] {
        let p = profile(kind, argv, &[(DISABLE_DEFAULT_MEM_LIMITS_ENV, "1")]);
        let vars = env_map(&harness_command(name, &p, &cwd, None, Some(("s-off", name))).unwrap());
        assert!(!vars.contains_key(GOMEMLIMIT_ENV), "{name} opt-out failed for GOMEMLIMIT");
        assert!(!vars.contains_key(GOGC_ENV), "{name} opt-out failed for GOGC");
        assert!(!vars.contains_key(NODE_OPTIONS_ENV), "{name} opt-out failed for NODE_OPTIONS");
        assert!(
            !vars.contains_key(BUN_JSC_FORCE_RAM_SIZE_ENV),
            "{name} opt-out failed for BUN_JSC_forceRAMSize"
        );
        assert!(
            !vars.contains_key(GEMINI_CLI_NO_RELAUNCH_ENV),
            "{name} opt-out failed for GEMINI_CLI_NO_RELAUNCH"
        );
    }

    // `agents.envExclude` still removes injected defaults when requested.
    let excluded = profile(
        HarnessKind::ClaudeStdio,
        &["/usr/local/bin/claude"],
        &[(crate::agent_env::EXCLUDE_MARKER, "NODE_OPTIONS,BUN_JSC_forceRAMSize")],
    );
    let vars =
        env_map(&harness_command("claude", &excluded, &cwd, None, Some(("s-ex", "c"))).unwrap());
    assert!(!vars.contains_key(NODE_OPTIONS_ENV));
    assert!(!vars.contains_key(BUN_JSC_FORCE_RAM_SIZE_ENV));
}
