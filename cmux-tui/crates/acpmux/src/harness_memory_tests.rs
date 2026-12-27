use super::*;
use crate::agent::{command_env, command_env_cleared, explicit_env, harness_command};
use crate::antigravity_memory::{DEFAULT_GOGC, GOGC_ENV, GOMEMLIMIT_ENV, gomemlimit_mib};
use crate::config::{HarnessKind, HarnessProfile};
use std::collections::BTreeMap;
use std::sync::Mutex;

const GIB: u64 = 1 << 30;
static DAEMON_OPT_OUT_LOCK: Mutex<()> = Mutex::new(());

struct EnvRestore {
    key: &'static str,
    prev: Option<std::ffi::OsString>,
}

impl EnvRestore {
    fn set(key: &'static str, value: &str) -> Self {
        let prev = std::env::var_os(key);
        // SAFETY: serialized under DAEMON_OPT_OUT_LOCK; all other tests isolate with REMOTE_ENV_POLICY_KEY.
        unsafe { std::env::set_var(key, value) };
        Self { key, prev }
    }
}

impl Drop for EnvRestore {
    fn drop(&mut self) {
        // SAFETY: serialized under DAEMON_OPT_OUT_LOCK.
        unsafe {
            match &self.prev {
                Some(v) => std::env::set_var(self.key, v),
                None => std::env::remove_var(self.key),
            }
        }
    }
}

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
fn node_and_bun_limits_scale_with_host_ram_and_cap_small_vm_floor() {
    // Fallback when host RAM is unknown or zero.
    assert_eq!(node_heap_limit_mib(None), DEFAULT_NODE_HEAP_MIB);
    assert_eq!(node_heap_limit_mib(Some(0)), DEFAULT_NODE_HEAP_MIB);
    assert_eq!(bun_force_ram_mib(None), DEFAULT_BUN_RAM_MIB);
    assert_eq!(bun_force_ram_mib(Some(0)), DEFAULT_BUN_RAM_MIB);

    // Small VMs: floor is capped at <= 50% of host RAM (min 256 MiB), never 100% of RAM.
    assert_eq!(node_heap_limit_mib(Some(GIB)), 512);
    assert_eq!(node_heap_limit_mib(Some(1536 * MIB)), 768);
    assert_eq!(node_heap_limit_mib(Some(2 * GIB)), 1024);
    assert_eq!(node_heap_limit_mib(Some(4 * GIB)), 1024);

    assert_eq!(bun_force_ram_mib(Some(GIB)), 512);
    assert_eq!(bun_force_ram_mib(Some(1536 * MIB)), 768);
    assert_eq!(bun_force_ram_mib(Some(2 * GIB)), 1024);
    assert_eq!(bun_force_ram_mib(Some(4 * GIB)), 1024);

    // Medium to large hosts: Node uses ram/8 up to 4096 MiB (build-safe for child tsc/vite/next),
    // while Bun uses ram/16 soft GC pacing up to 2048 MiB.
    assert_eq!(node_heap_limit_mib(Some(8 * GIB)), 1024);
    assert_eq!(node_heap_limit_mib(Some(16 * GIB)), 2048);
    assert_eq!(node_heap_limit_mib(Some(24 * GIB)), 3072);
    assert_eq!(node_heap_limit_mib(Some(32 * GIB)), 4096);
    assert_eq!(node_heap_limit_mib(Some(48 * GIB)), 4096);
    assert_eq!(node_heap_limit_mib(Some(128 * GIB)), 4096);

    assert_eq!(bun_force_ram_mib(Some(8 * GIB)), 1024);
    assert_eq!(bun_force_ram_mib(Some(16 * GIB)), 1024);
    assert_eq!(bun_force_ram_mib(Some(24 * GIB)), 1536);
    assert_eq!(bun_force_ram_mib(Some(32 * GIB)), 2048);
    assert_eq!(bun_force_ram_mib(Some(48 * GIB)), 2048);
    assert_eq!(bun_force_ram_mib(Some(128 * GIB)), 2048);
    assert_eq!(bun_force_ram_bytes(Some(24 * GIB)), 1536 * MIB);
    assert_eq!(bun_force_ram_bytes(Some(48 * GIB)), 2048 * MIB);
}

#[test]
fn node_options_detection_and_merge_handle_escapes_and_prepend_default() {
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
    // Inside double quotes, `\\` is an escaped literal backslash so the following `"` closes the
    // string and `--max-old-space-size=4096` is a real flag, not swallowed into the quote.
    assert!(node_options_has_max_old_space_size(r#"--title "foo\\" --max-old-space-size=4096"#));
    assert!(!node_options_has_max_old_space_size(
        r#"--title "foo\" --max-old-space-size=4096" --enable-source-maps"#
    ));

    assert_eq!(
        merge_node_options_heap_limit(None, 2048),
        Some("--max-old-space-size=2048".to_owned())
    );
    assert_eq!(
        merge_node_options_heap_limit(Some("   "), 2048),
        Some("--max-old-space-size=2048".to_owned())
    );
    // Prepend so user flags always appear last and win under V8 last-flag-wins semantics.
    assert_eq!(
        merge_node_options_heap_limit(Some("--enable-source-maps"), 4096),
        Some("--max-old-space-size=4096 --enable-source-maps".to_owned())
    );
    assert_eq!(
        merge_node_options_heap_limit(Some("  --enable-source-maps  "), 4096),
        Some("--max-old-space-size=4096 --enable-source-maps".to_owned())
    );
    assert_eq!(
        merge_node_options_heap_limit(Some("--enable-source-maps --max-old-space-size=8192"), 4096),
        None
    );
    assert_eq!(merge_node_options_heap_limit(Some("--max_old_space_size 3072"), 4096), None);
    assert_eq!(
        merge_node_options_heap_limit(Some(r#"--title "foo\\" --max-old-space-size=8192"#), 4096),
        None
    );
}

#[test]
fn classify_runtime_covers_every_known_harness_family_and_env_wrappers() {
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
        // `/usr/bin/env` wrappers with flags and KEY=VAL assignments unwrap to the inner binary.
        (
            "env-dsh",
            HarnessKind::Acp,
            &["/usr/bin/env", "dsh", "--profile", "acp"][..],
            HarnessRuntime::Node,
        ),
        (
            "env-pi",
            HarnessKind::Acp,
            &["/usr/bin/env", "-u", "FOO", "BAR=1", "pi", "--mode", "rpc"][..],
            HarnessRuntime::Node,
        ),
        (
            "env-node",
            HarnessKind::Acp,
            &["/usr/bin/env", "FOO=bar", "node", "agent.js"][..],
            HarnessRuntime::Node,
        ),
        (
            "env-split-node",
            HarnessKind::Acp,
            &["/usr/bin/env", "-S", "FOO=1 node agent.js"][..],
            HarnessRuntime::Node,
        ),
        (
            "env-bun",
            HarnessKind::Acp,
            &["/usr/bin/env", "bun", "agent.ts"][..],
            HarnessRuntime::Bun,
        ),
        (
            "env-agy",
            HarnessKind::Acp,
            &["/usr/bin/env", "FOO=1", "agy", "acp"][..],
            HarnessRuntime::Go,
        ),
        (
            "env-codex",
            HarnessKind::Acp,
            &["/usr/bin/env", "--", "codex", "app-server"][..],
            HarnessRuntime::None,
        ),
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
fn opt_out_env_disables_all_default_bounds_and_honors_profile_precedence() {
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

    // Daemon-level opt-out disables defaults when profile doesn't specify the toggle,
    // while per-profile `=0` re-enables defaults over a daemon `=1`.
    let empty: Vec<(String, String)> = Vec::new();
    assert!(
        runtime_memory_env_with_daemon_opt_out(
            HarnessRuntime::Node,
            Some(48 * GIB),
            &empty,
            Some("1")
        )
        .is_empty()
    );
    let profile_enable = vec![(DISABLE_DEFAULT_MEM_LIMITS_ENV.to_owned(), "0".to_owned())];
    assert_eq!(
        runtime_memory_env_with_daemon_opt_out(
            HarnessRuntime::Node,
            Some(48 * GIB),
            &profile_enable,
            Some("1")
        ),
        vec![(NODE_OPTIONS_ENV, "--max-old-space-size=4096".to_owned())]
    );
}

#[test]
fn harness_command_injects_defaults_for_all_managed_runtimes() {
    let cwd = std::env::temp_dir();
    let ram = crate::hub_parts::ram_total();
    let expected_go = format!("{}MiB", gomemlimit_mib(ram));
    let expected_node = format!("--max-old-space-size={}", node_heap_limit_mib(ram));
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
    let expected_mib = node_heap_limit_mib(crate::hub_parts::ram_total());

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

    // Existing unrelated NODE_OPTIONS flags are preserved after prepending --max-old-space-size.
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
        Some(format!("--max-old-space-size={expected_mib} --enable-source-maps").as_str())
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
fn harness_command_honors_global_opt_out_and_env_exclude_without_leaking_toggle() {
    let cwd = std::env::temp_dir();

    // Per-profile opt-out disables defaults for all harnesses and strips the internal toggle.
    for (name, kind, argv) in [
        ("antigravity", HarnessKind::Acp, &["/usr/local/bin/agy", "acp"][..]),
        ("claude", HarnessKind::ClaudeStdio, &["/usr/local/bin/claude"][..]),
        ("opencode", HarnessKind::Acp, &["/opt/bin/opencode", "acp"][..]),
        ("pi", HarnessKind::Acp, &["/opt/homebrew/bin/pi-acp"][..]),
        ("deepseek", HarnessKind::Acp, &["/opt/homebrew/bin/dsh", "--profile", "acp"][..]),
        ("gemini", HarnessKind::Acp, &["/opt/homebrew/bin/gemini", "--experimental-acp"][..]),
        ("codex", HarnessKind::Acp, &["/opt/bin/codex", "app-server"][..]),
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
        assert!(
            !vars.contains_key(DISABLE_DEFAULT_MEM_LIMITS_ENV),
            "{name} leaked internal {DISABLE_DEFAULT_MEM_LIMITS_ENV} toggle to child"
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

#[test]
fn harness_command_honors_daemon_ambient_opt_out_and_profile_reenable() {
    let _guard = DAEMON_OPT_OUT_LOCK.lock().unwrap();
    let _env = EnvRestore::set(DISABLE_DEFAULT_MEM_LIMITS_ENV, "1");
    let cwd = std::env::temp_dir();
    let expected_node =
        format!("--max-old-space-size={}", node_heap_limit_mib(crate::hub_parts::ram_total()));

    // Local launch (no REMOTE_ENV_POLICY_KEY) sees daemon ambient `=1` even though
    // `agent/command.rs` scrubs ambient `ACPMUX_*` earlier, and never leaks the toggle.
    let local_pi = HarnessProfile {
        kind: HarnessKind::Acp,
        argv: vec!["/opt/homebrew/bin/pi-acp".into()],
        env: BTreeMap::new(),
        description: None,
        fallback: None,
        family: None,
        models: Vec::new(),
        model: None,
        effort: None,
        policy: None,
    };
    let cmd = harness_command("pi", &local_pi, &cwd, None, Some(("s-daemon-off", "pi"))).unwrap();
    assert!(
        !explicit_env(cmd.as_std()).iter().any(|(k, v)| k == NODE_OPTIONS_ENV && v.is_some()),
        "daemon ambient {DISABLE_DEFAULT_MEM_LIMITS_ENV}=1 must suppress default NODE_OPTIONS"
    );
    assert!(
        !command_env(&cmd).iter().any(|(k, _)| k == DISABLE_DEFAULT_MEM_LIMITS_ENV),
        "daemon ambient {DISABLE_DEFAULT_MEM_LIMITS_ENV} must not leak to child"
    );

    // Per-profile `=0` overrides daemon ambient `=1`, and still strips the toggle from child env.
    let mut profile_on = local_pi;
    profile_on.env.insert(DISABLE_DEFAULT_MEM_LIMITS_ENV.to_owned(), "0".to_owned());
    profile_on.env.insert(NODE_OPTIONS_ENV.to_owned(), String::new());
    let cmd = harness_command("pi", &profile_on, &cwd, None, Some(("s-profile-on", "pi"))).unwrap();
    let explicit: BTreeMap<String, Option<String>> =
        explicit_env(cmd.as_std()).into_iter().collect();
    assert_eq!(
        explicit.get(NODE_OPTIONS_ENV).and_then(|v| v.as_deref()),
        Some(expected_node.as_str()),
        "per-profile {DISABLE_DEFAULT_MEM_LIMITS_ENV}=0 must re-enable defaults over daemon =1"
    );
    assert!(
        !command_env(&cmd).iter().any(|(k, _)| k == DISABLE_DEFAULT_MEM_LIMITS_ENV),
        "per-profile {DISABLE_DEFAULT_MEM_LIMITS_ENV}=0 must not leak to child"
    );
}
