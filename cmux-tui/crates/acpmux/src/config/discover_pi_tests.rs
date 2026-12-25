use super::*;

fn on_path(names: &'static [&'static str]) -> impl Fn(&str) -> Option<String> {
    move |name| names.contains(&name).then(|| format!("/opt/bin/{name}"))
}

/// pi speaks ACP only through its adapter: with `pi-acp` on PATH (the
/// Cloud image bakes it beside `pi`), `pi` is an ACP harness that runs it,
/// so a Cloud chat can start pi (hq#11225).
#[test]
fn pi_acp_on_path_makes_pi_an_acp_harness() {
    let found = discover_harnesses_from(None, &on_path(&["pi", "pi-acp"]));
    let pi = found.get("pi").expect("pi-acp on PATH is the pi harness");
    assert_eq!(pi.kind, HarnessKind::Acp);
    assert_eq!(pi.argv, ["/opt/bin/pi-acp"]);
    assert_eq!(crate::config::derive_family("pi", pi), "pi");
}

/// `pi` alone is not a chat harness: without the adapter the catalog has no
/// `pi`, which is why an image that shipped only `pi` refused the start.
#[test]
fn pi_without_the_adapter_is_not_offered() {
    let found = discover_harnesses_from(None, &on_path(&["pi"]));
    assert!(!found.contains_key("pi"));
}

#[test]
fn native_copilot_uses_its_own_login_even_with_opencode_present() {
    let found = discover_harnesses_from(None, &on_path(&["copilot", "opencode"]));
    let id = "github-copilot-cli";
    let cli = found.get(id).expect("native Copilot CLI");
    assert_eq!(cli.argv, ["/opt/bin/copilot", "--acp"]);
    assert_eq!(
        crate::registry::copilot_login_argv(id, &cli.argv).unwrap(),
        ["/opt/bin/copilot", "login"]
    );
    assert_eq!(found.get("github-copilot").unwrap().argv, ["/opt/bin/opencode", "acp"]);
}

/// Cursor's installer (2026.12.10) re-points `~/.local/bin/agent` from Grok's `agent-host` to its
/// own `cursor-agent`. Grok is discovered by `grok` alone, so it stays a harness beside Cursor.
#[cfg(unix)]
#[test]
fn grok_stays_discovered_when_agent_points_at_cursor() {
    let dir = std::env::temp_dir().join(format!("cmux-agent-cursor-{}", std::process::id()));
    let versions = dir.join("cursor-agent/versions/2026.12.10-bbb5732");
    std::fs::create_dir_all(&versions).unwrap();
    let real = versions.join("cursor-agent");
    std::fs::write(&real, "#!/bin/sh\n").unwrap();
    let agent = dir.join("agent");
    let _ = std::fs::remove_file(&agent);
    std::os::unix::fs::symlink(&real, &agent).unwrap();
    let agent_path = agent.to_string_lossy().into_owned();
    let found = discover_harnesses_from(None, &|name: &str| match name {
        "grok" => Some("/opt/bin/grok".to_owned()),
        "agent" => Some(agent_path.clone()),
        _ => None,
    });
    assert_eq!(found.get("grok").expect("grok").argv, ["/opt/bin/grok", "agent", "stdio"]);
    assert_eq!(found.get("cursor").expect("cursor").argv, [agent_path.as_str(), "acp"]);
    let _ = std::fs::remove_dir_all(&dir);
}
