use super::*;
use serde_json::Value;
use std::cell::Cell;

fn argv(words: &[&str]) -> Vec<String> {
    words.iter().map(|w| (*w).to_owned()).collect()
}

/// A file to stand for a cmux-tui: identity needs it to exist.
fn fake_cli(dir: &Path, name: &str, script: &str) -> PathBuf {
    let path = dir.join(name);
    std::fs::write(&path, script).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    path
}

#[test]
fn an_argv_names_the_verb_it_runs_on_a_cmux_tui() {
    let (cli, verb) = called_verb(&argv(&["/app/cmux-tui", "chief", "acp"])).unwrap();
    assert_eq!((cli, verb), (PathBuf::from("/app/cmux-tui"), CHIEF_ACP));
    let (_, verb) = called_verb(&argv(&["/x/cmux", "repo", "mcp-lazy", "/r", "--"])).unwrap();
    assert_eq!(verb, REPO_MCP_LAZY);
    assert_eq!(called_verb(&argv(&["/bin/claude", "chief", "acp"])), None);
    assert_eq!(called_verb(&argv(&["/app/cmux-tui", "chief"])), None);
    assert_eq!(called_verb(&argv(&["/app/cmux-tui"])), None);
}

#[test]
fn a_missing_verb_is_peer_needs_update_naming_it_read_once_per_binary() {
    let dir = tempfile::tempdir().unwrap();
    let cli = fake_cli(dir.path(), "cmux-tui", "old");
    let probes = Cell::new(0);
    let lacks = |_: &Path, _: Verb| {
        probes.set(probes.get() + 1);
        false
    };
    let words = vec![cli.to_string_lossy().into_owned(), "chief".into(), "acp".into()];
    let e = check_argv_by(&words, &lacks).unwrap_err();
    assert_eq!(e, PeerNeedsUpdate { peer: "cmux-tui", verb: "chief acp", path: cli.clone() });
    assert!(e.message().contains("no `chief acp` verb"), "{}", e.message());
    assert!(e.message().contains("acpmux host self-update"), "{}", e.message());
    // The same binary again: the kept answer, no second probe.
    assert!(check_argv_by(&words, &lacks).is_err());
    assert_eq!(probes.get(), 1);
    // A self-update replaced it: read again.
    std::fs::write(&cli, "newer build").unwrap();
    assert!(check_argv_by(&words, &|_: &Path, _: Verb| true).is_ok());
}

#[test]
fn an_argv_on_no_cmux_tui_or_an_unreadable_one_goes_ahead() {
    let never = |_: &Path, _: Verb| -> bool { panic!("no probe") };
    assert!(check_argv_by(&argv(&["/bin/claude", "--acp"]), &never).is_ok());
    assert!(check_argv_by(&argv(&["/nonexistent/cmux-tui", "chief", "acp"]), &never).is_ok());
}

#[cfg(unix)]
#[test]
fn the_probe_reads_the_peers_own_help() {
    let dir = tempfile::tempdir().unwrap();
    let new = fake_cli(
        dir.path(),
        "new",
        "#!/bin/sh\n[ \"$1 $2\" = 'chief --help' ] && echo 'usage: cmux chief acp [--chief-home DIR]' && exit 0\nexit 2\n",
    );
    let old = fake_cli(
        dir.path(),
        "old",
        "#!/bin/sh\necho 'cmux: unknown resource scope \"chief\"' >&2\nexit 2\n",
    );
    let silent = fake_cli(dir.path(), "silent", "#!/bin/sh\necho usage\nexit 0\n");
    assert!(probe(&new, CHIEF_ACP));
    assert!(!probe(&old, CHIEF_ACP));
    // Exit 0 without the verb in its help (a scope that prints its usage for any word): missing.
    assert!(!probe(&silent, CHIEF_ACP));
    assert!(!probe(&dir.path().join("absent"), CHIEF_ACP));
}

#[cfg(unix)]
#[test]
fn the_probe_drains_both_pipes_while_the_peer_writes_its_help() {
    let dir = tempfile::tempdir().unwrap();
    let cli = fake_cli(
        dir.path(),
        "cmux-tui",
        r#"#!/bin/sh
set -e
dd if=/dev/zero bs=65536 count=32 2>/dev/null
dd if=/dev/zero bs=65536 count=32 >&2
echo 'usage: cmux chief acp [--chief-home DIR]'
"#,
    );
    assert!(probe(&cli, CHIEF_ACP));
}

fn spec() -> Value {
    serde_json::from_str(include_str!("../spec/peer-verbs.json")).unwrap()
}

/// The detector: every verb acpmux runs on the cmux-tui beside it is served by the oldest
/// cmux-tui acpmux supports, or gated through this module at the call site the spec names.
#[test]
fn every_called_verb_is_served_by_the_oldest_peer_or_gated() {
    let spec = spec();
    let rows = spec["verbs"].as_array().unwrap();
    let listed: Vec<&str> = rows.iter().map(|r| r["verb"].as_str().unwrap()).collect();
    let called: Vec<&str> = CALLED_VERBS.iter().map(|v| v.name).collect();
    assert_eq!(listed, called, "spec/peer-verbs.json and CALLED_VERBS list different verbs");
    let sources = [
        ("src/hub/tools.rs", include_str!("hub/tools.rs")),
        ("src/agent_tools.rs", include_str!("agent_tools.rs")),
    ];
    for row in rows {
        let verb = row["verb"].as_str().unwrap();
        if row["oldest_serves"].as_bool() == Some(true) {
            continue;
        }
        let gate = row["gate"].as_str().unwrap_or_else(|| {
            panic!("`{verb}`: the oldest cmux-tui lacks it and no gate is named")
        });
        let (file, needle) = gate.split_once(' ').unwrap();
        let (_, text) = sources
            .iter()
            .find(|(f, _)| *f == file)
            .unwrap_or_else(|| panic!("`{verb}`: gate file {file} is not one this test reads"));
        assert!(text.contains(needle), "`{verb}`: {file} no longer calls {needle}");
    }
}

/// The verbs HEAD's cmux-tui serves: each called verb's help, as its source prints it.
#[test]
fn heads_cmux_tui_serves_every_called_verb() {
    let help = [
        ("chief acp", include_str!("../../cmux-tui/src/cli/chief/messages.rs")),
        ("repo mcp-lazy", include_str!("../../cmux-tui/src/cli/repo_hold.rs")),
    ];
    for verb in CALLED_VERBS {
        let (_, text) = help.iter().find(|(name, _)| *name == verb.name).unwrap_or_else(|| {
            panic!("`{}`: add the cmux-tui source that prints its help here", verb.name)
        });
        assert!(text.contains(verb.needle), "HEAD's cmux-tui help has no `{}`", verb.needle);
    }
}

/// A cmux-tui word pair an argv in `text` builds: `"chief".into(), "acp"` and the like.
fn built_pairs(text: &str, scopes: &[String]) -> Vec<String> {
    let text = text.split("#[cfg(test)]").next().unwrap_or(text);
    let mut out = vec![];
    let mut rest = text;
    while let Some(at) = rest.find('"') {
        rest = &rest[at + 1..];
        let Some(end) = rest.find('"') else { break };
        let word = &rest[..end];
        let after = &rest[end + 1..];
        let after = [".into()", ".to_owned()", ".to_string()"]
            .iter()
            .find_map(|m| after.strip_prefix(m))
            .unwrap_or(after);
        if scopes.iter().any(|s| s == word)
            && let Some(next) = after.trim_start().strip_prefix(',')
            && let Some(next) = next.trim_start().strip_prefix('"')
            && let Some(close) = next.find('"')
        {
            out.push(format!("{word} {}", &next[..close]));
        }
        rest = after;
    }
    out
}

fn scopes() -> Vec<String> {
    let src = [
        include_str!("../../cmux-tui/src/cli/extra_help.rs"),
        include_str!("../../cmux-tui/src/cli/intent.rs"),
    ];
    let mut out = vec!["repo".to_owned()];
    for (text, name) in [(src[0], "OWN_HELP_SCOPES"), (src[1], "VERB_SCOPES")] {
        let at = text.find(&format!("const {name}")).unwrap();
        let body = &text[at..];
        let body = &body[..body.find("];").unwrap()];
        out.extend(body.split('"').skip(1).step_by(2).map(str::to_owned));
    }
    out
}

/// The files that resolve the cmux-tui beside acpmux and build argv for it: every cmux-tui verb
/// they build is in CALLED_VERBS. A new file that resolves it must be read here or say why not.
#[test]
fn every_verb_built_for_the_beside_cmux_tui_is_called_verbs() {
    let scopes = scopes();
    assert!(scopes.iter().any(|s| s == "chief"), "{scopes:?}");
    let callers = [
        ("config/discover.rs", include_str!("config/discover.rs")),
        ("agent_tools/project_mcp.rs", include_str!("agent_tools/project_mcp.rs")),
    ];
    for (file, text) in callers {
        for pair in built_pairs(text, &scopes) {
            assert!(
                CALLED_VERBS.iter().any(|v| v.name == pair),
                "{file} runs `cmux-tui {pair}`: add it to CALLED_VERBS and spec/peer-verbs.json, gated or served by the oldest cmux-tui"
            );
        }
    }
    assert_eq!(built_pairs(include_str!("config/discover.rs"), &scopes), ["chief acp"]);
    // Resolve the beside cmux-tui but build no verb of their own: identity checks, or a
    // workflow script's own words. A list of names that only recognizes acpmux's own process
    // (`sender_program.rs` SELF) resolves nothing and is not matched.
    let not_callers = ["agent/foreign_login.rs", "hub/workflow_runs.rs", "agent_tools.rs"];
    let root = Path::new(crate::manifest_dir()).join("src");
    let mut stack = vec![root.clone()];
    while let Some(dir) = stack.pop() {
        for entry in std::fs::read_dir(&dir).unwrap().flatten() {
            let path = entry.path();
            if path.is_dir() {
                stack.push(path);
                continue;
            }
            let rel = path.strip_prefix(&root).unwrap().to_string_lossy().replace('\\', "/");
            if !rel.ends_with(".rs") || rel.contains("test") || rel == "peer_verbs.rs" {
                continue;
            }
            let text = std::fs::read_to_string(&path).unwrap();
            let text = text.split("#[cfg(test)]").next().unwrap_or(&text);
            let resolves = [
                "join(\"cmux-tui\")",
                "\"cmux-tui\", \"cmux\"].iter()",
                "in [\"cmux\", \"cmux-tui\"]",
            ]
            .iter()
            .any(|needle| text.contains(needle));
            assert!(
                !resolves
                    || callers.iter().any(|(f, _)| *f == rel)
                    || not_callers.contains(&rel.as_str()),
                "{rel} resolves the cmux-tui beside acpmux: read it in this detector"
            );
        }
    }
}
