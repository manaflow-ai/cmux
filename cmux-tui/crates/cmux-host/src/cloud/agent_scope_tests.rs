use std::path::{Path, PathBuf};

use super::{
    CliRoute, PLUMBING, State, VERBS, cli_route, platform_listed, refusal_text, socket_listed,
};

/// Every non-test Rust file under this crate's `src`.
fn sources() -> Vec<(PathBuf, String)> {
    fn walk(dir: &Path, out: &mut Vec<(PathBuf, String)>) {
        let Ok(entries) = std::fs::read_dir(dir) else { return };
        for entry in entries.flatten() {
            let path = entry.path();
            let name = path.file_name().and_then(|n| n.to_str()).unwrap_or_default().to_owned();
            if path.is_dir() {
                walk(&path, out);
            } else if name.ends_with(".rs") && !name.ends_with("_tests.rs") && name != "tests.rs" {
                if let Ok(text) = std::fs::read_to_string(&path) {
                    out.push((path, text));
                }
            }
        }
    }
    let mut out = Vec::new();
    walk(&Path::new(env!("CARGO_MANIFEST_DIR")).join("src"), &mut out);
    assert!(out.len() > 20, "found the crate's sources");
    out
}

/// The string of each `const NAME: &str = "..."` whose NAME ends with `suffix`.
fn consts(text: &str, suffix: &str) -> Vec<String> {
    let mut found = Vec::new();
    for line in text.lines() {
        let line = line.trim_start().trim_start_matches("pub ").trim_start_matches("pub(crate) ");
        let Some(rest) = line.strip_prefix("const ") else { continue };
        let Some((name, value)) = rest.split_once(": &str = \"") else { continue };
        if name.ends_with(suffix)
            && let Some((value, _)) = value.split_once('"')
        {
            found.push(value.to_owned());
        }
    }
    found
}

/// Every string literal in `text` that starts with `prefix`.
fn literals(text: &str, prefix: &str) -> Vec<String> {
    let needle = format!("\"{prefix}");
    text.match_indices(&needle)
        .filter_map(|(at, _)| text[at + 1..].split_once('"').map(|(lit, _)| lit.to_owned()))
        .collect()
}

#[test]
fn every_agent_socket_key_is_in_the_table() {
    let mut keys = Vec::new();
    for (path, text) in sources() {
        if path.to_string_lossy().contains("/cloud/") {
            keys.extend(consts(&text, "_KEY").into_iter().map(|k| (path.clone(), k)));
        }
    }
    assert!(keys.iter().any(|(_, k)| k == "machine_request"), "the scan sees the socket keys");
    let missing: Vec<_> = keys.iter().filter(|(_, k)| !socket_listed(k)).collect();
    assert!(
        missing.is_empty(),
        "agent socket keys a machine's agent can send that cloud/agent_scope.rs does not list \
(add each to a verb or to PLUMBING): {missing:?}"
    );
}

#[test]
fn every_platform_route_sent_with_the_machine_credential_is_in_the_table() {
    let mut routes = Vec::new();
    for (path, text) in sources() {
        for route in literals(&text, "cloud.vm.").into_iter().chain(literals(&text, "/v1/")) {
            routes.push((path.clone(), route));
        }
    }
    assert!(routes.iter().any(|(_, r)| r == "cloud.vm.machine.request"), "the scan sees ops");
    assert!(routes.iter().any(|(_, r)| r.starts_with("/v1/cloud/apps")), "the scan sees paths");
    let missing: Vec<_> = routes.iter().filter(|(_, r)| !platform_listed(r)).collect();
    assert!(
        missing.is_empty(),
        "platform routes cmux-host reaches with the machine's own credential that \
cloud/agent_scope.rs does not list: {missing:?}"
    );
}

#[test]
fn the_named_verbs_are_all_there() {
    for id in [
        "where",
        "resize",
        "keep-awake",
        "pause",
        "move-chat",
        "rename-chat",
        "rename-workspace",
        "preview",
        "message-agent",
        "browser",
        "computer-use",
    ] {
        assert!(VERBS.iter().any(|v| v.id == id), "{id}");
    }
    for verb in VERBS {
        match verb.state {
            State::Works => assert!(!verb.line.is_empty(), "{} has a card line", verb.id),
            State::Missing(why) => assert!(why.contains("not available yet"), "{}", verb.id),
        }
    }
}

#[test]
fn the_cli_routes_by_the_table() {
    assert_eq!(cli_route(&["machine", "info", "--json"]), CliRoute::Verb("where"));
    assert_eq!(cli_route(&["machine", "request", "--vcpu", "8"]), CliRoute::Verb("resize"));
    assert_eq!(cli_route(&["chat", "move", "--on", "local"]), CliRoute::Verb("move-chat"));
    assert!(matches!(cli_route(&["machine", "pause"]), CliRoute::Missing(_)));
    assert!(matches!(cli_route(&["workspace", "rename", "x"]), CliRoute::Missing(_)));
    assert_eq!(cli_route(&["github", "credential", "get"]), CliRoute::Plumbing);
    assert_eq!(cli_route(&["agent", "hook", "emit"]), CliRoute::Plumbing);
    assert_eq!(cli_route(&[]), CliRoute::Plumbing);
    // The machine's own browser and desktop (the image's agent tools, probed at every bake).
    assert_eq!(cli_route(&["browser", "repl", "eval"]), CliRoute::Verb("browser"));
    assert_eq!(cli_route(&["computer-use", "status"]), CliRoute::Verb("computer-use"));
    assert_eq!(cli_route(&["vm", "resize", "dev"]), CliRoute::Refused);
    assert_eq!(cli_route(&["workspace", "list"]), CliRoute::Refused);
    assert_eq!(cli_route(&["machine"]), CliRoute::Refused);
    // `machine` must be followed by its verb: `machine info` is listed, `machine infos` is not.
    assert_eq!(cli_route(&["machine", "infos"]), CliRoute::Refused);
}

#[test]
fn the_refusal_names_the_list_and_no_missing_verb() {
    let text = refusal_text("vm resize dev");
    assert!(text.starts_with("`cmux vm resize dev` is not available from a Cloud machine."));
    assert!(text.contains("`cmux machine request`") && text.contains("`cmux machine info`"));
    assert!(!text.contains("machine pause"), "{text}");
}

#[test]
fn plumbing_never_shadows_a_verb() {
    for plumbing in PLUMBING {
        for spelling in plumbing.cli {
            let words: Vec<&str> = spelling.split(' ').collect();
            assert!(
                !matches!(cli_route(&words), CliRoute::Verb(_) | CliRoute::Missing(_)),
                "{spelling} is both plumbing and a verb"
            );
        }
    }
}

#[test]
fn the_machines_own_browser_tools_run_over_mcp() {
    // A bake's agent tools probe calls browser_repl_eval through the cmux MCP server; refusing
    // it there turned six image bakes red (2026-12-01).
    for name in
        ["browser_repl_eval", "browser_repl_open", "browser_back", "browser_devices_add_custom"]
    {
        assert!(super::mcp_allows(name), "{name}");
    }
    assert!(super::mcp_allows("machine_info"));
    assert!(!super::mcp_allows("browser"), "the prefix needs its underscore");
    assert!(!super::mcp_allows("workspace_list"));
    assert!(super::mcp_missing("workspace_rename").is_some());
    assert!(super::mcp_missing("browser_repl_eval").is_none());
}

#[test]
fn the_browser_host_repl_tools_run_on_a_cloud_machine() {
    // From #72168: every `browser.repl.*` operation of the browser host's catalog is an MCP tool
    // the Cloud scope lets through, so a new one cannot be refused by omission.
    let catalog: serde_json::Value = serde_json::from_str(include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../spec/browser-host-operations.json"
    )))
    .expect("the checked-in catalog");
    let ops = catalog["operations"].as_object().expect("operations");
    let names: Vec<String> = ops
        .keys()
        .filter(|name| name.starts_with("browser.repl."))
        .map(|name| name.replace('.', "_"))
        .collect();
    assert!(names.iter().any(|n| n == "browser_repl_eval"), "{names:?}");
    for name in names {
        assert!(super::mcp_allows(&name), "{name} runs on a Cloud machine");
    }
}
