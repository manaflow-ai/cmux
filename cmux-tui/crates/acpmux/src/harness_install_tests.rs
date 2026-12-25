use super::*;

#[test]
fn only_the_known_agents_install() {
    assert_eq!(agent("claude").unwrap().0, "Claude Code");
    assert_eq!(agent("codex").unwrap().0, "Codex");
    assert_eq!(agent("antigravity").unwrap().0, "Antigravity CLI");
    assert_eq!(agent("muse").unwrap().0, "Muse Code");
    assert_eq!(agent("kiro").unwrap().0, "Kiro");
    assert_eq!(agent("deepseek").unwrap().0, "DeepSeek");
    assert_eq!(agent("openclaw").unwrap().0, "OpenClaw");
    let err = agent("gemini").unwrap_err().to_string();
    assert!(
        err.contains(
            "installs claude, codex, antigravity, muse, opencode, pi, deepseek, openclaw, kiro"
        ),
        "{err}"
    );
    let err = agent("aider").unwrap_err().to_string();
    assert!(
        err.contains(
            "installs claude, codex, antigravity, muse, opencode, pi, deepseek, openclaw, kiro"
        ),
        "{err}"
    );
}

/// Every supported harness the model picker offers an Install for has one here (lifecycle audit
/// part 1: opencode and pi had none, so `acpmux harness install` refused them).
#[test]
fn every_picker_harness_installs() {
    for id in
        ["claude", "codex", "antigravity", "muse", "opencode", "pi", "deepseek", "openclaw", "kiro"]
    {
        assert!(agent(id).is_ok(), "{id}");
    }
}

/// The program each npm install ends on is the one discovery turns into the profile, and pi
/// installs its CLI with the adapter that spawns it.
#[test]
fn npm_installs_end_on_the_program_discovery_runs() {
    let last = |id| npm_packages(id).last().unwrap().0;
    assert_eq!(last("opencode"), "opencode");
    assert_eq!(last("pi"), "pi-acp");
    assert_eq!(last("deepseek"), "dsh");
    assert_eq!(last("openclaw"), "openclaw");
    assert!(npm_packages("pi").iter().any(|(bin, _)| *bin == "pi"));
    // Every dsh release is a prerelease: only its dist-tag names one (2026-12-14, ETARGET for `*`).
    assert_eq!(npm_packages("deepseek"), &[("dsh", "@deepseek-ai/dsh@latest")]);
    assert_eq!(npm_packages("openclaw"), &[("openclaw", "openclaw")]);
    assert!(npm_packages("claude").is_empty());
    assert!(npm_packages("gemini").is_empty());
}

#[cfg(unix)]
#[test]
fn only_an_executable_file_counts_as_installed() {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("opencode");
    std::fs::write(&file, "#!/bin/sh\n").unwrap();
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(!is_executable(&file));
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).unwrap();
    assert!(is_executable(&file));
    assert!(!is_executable(dir.path()));
}

#[test]
fn a_failure_names_the_last_line_of_stderr_else_stdout() {
    assert_eq!(last_line(b"warn\nboom\n\n", b"ok"), "boom");
    assert_eq!(last_line(b"  \n", b"step 1\nerror: offline\n"), "error: offline");
    assert_eq!(last_line(b"", b""), "no output");
}

#[tokio::test]
async fn an_unknown_agent_runs_nothing() {
    let mut steps = 0;
    assert!(install("aider", |_, _, _| steps += 1).await.is_err());
    assert_eq!(steps, 0);
}

#[test]
fn every_hop_of_the_claude_installer_passes_the_egress_gate() {
    // Walk 46235855544 (2026-11-29): `harness install claude` was refused on the redirect to
    // downloads.claude.ai, which docs/privacy.md did not list.
    for url in CLAUDE_INSTALLER_HOPS {
        assert_eq!(cmux_egress::verdict(url), cmux_egress::Verdict::Listed, "{url}");
    }
}

/// Every host an install dials passes the egress gate (2026-11-29: the production Nightly's
/// onboarding walk failed `agents/claude-install` because `claude.ai/install.sh` redirects to
/// `downloads.claude.ai`, which docs/privacy.md did not list). `fetch` follows redirects.
#[test]
fn every_host_an_install_dials_is_listed_in_the_privacy_doc() {
    use cmux_egress::{Verdict, verdict};
    for host in [
        CLAUDE_INSTALLER,
        // Antigravity's installer script (200, no redirect; 2026-11-30)
        ANTIGRAVITY_INSTALLER,
        // Kiro CLI's installer script (200, no redirect) and its release archive host
        KIRO_INSTALLER,
        "https://prod.download.cli.kiro.dev/stable/3.9.0/kirocli-universal-darwin.tar.gz",
        // OpenCode's installer and where it redirects (307, measured 2026-11-30)
        OPENCODE_INSTALLER,
        "https://raw.githubusercontent.com/anomalyco/opencode/refs/heads/v1/install",
        // where `https://claude.ai/install.sh` answers 302 (measured 2026-11-29)
        "https://downloads.claude.ai/claude-code-releases/bootstrap.sh",
        // managed Codex's pinned archives
        "https://registry.npmjs.org/@openai/codex/-/codex-0.156.1-linux-x64.tgz",
    ] {
        assert_eq!(
            verdict(host),
            Verdict::Listed,
            "{host} is not in docs/privacy.md's connects table"
        );
    }
}

#[test]
fn pi_installs_the_maintained_cli_and_adapter() {
    assert_eq!(
        npm_packages("pi"),
        &[("pi", "@earendil-works/pi-coding-agent"), ("pi-acp", "pi-acp")]
    );
}

#[cfg(unix)]
#[test]
fn an_unusable_launcher_is_not_an_install() {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("opencode");
    std::fs::write(&path, "#!/bin/sh\nexit 126\n").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    for id in ["opencode", "muse"] {
        assert!(result_line(id, &path).is_err(), "{id}");
    }
}

/// A full Hermes install took 570 s with a 191 MB Chromium and a 66 MB cua-driver (install sweep,
/// 2026-12-13): a bound under 15 minutes ends a slow install that would have finished.
#[test]
fn an_install_may_run_at_least_fifteen_minutes() {
    assert!(super::INSTALL_LIMIT >= std::time::Duration::from_secs(15 * 60));
}
