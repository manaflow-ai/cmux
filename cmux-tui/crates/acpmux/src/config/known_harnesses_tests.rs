use super::*;

/// Discovery and Settings' agent list read one table: every agent in it becomes a harness when its
/// program is on PATH, under the same id, so a harness added to discovery is listed in Settings.
#[test]
fn discovery_finds_every_known_harness_by_its_id() {
    let which = |bin: &str| {
        KNOWN_HARNESSES.iter().any(|h| h.bin == bin).then(|| format!("/usr/local/bin/{bin}"))
    };
    let found = crate::config::discover_harnesses_from(None, &which);
    for harness in KNOWN_HARNESSES {
        assert!(
            found.contains_key(harness.id),
            "{} not discovered from {}",
            harness.id,
            harness.bin
        );
    }
}

#[test]
fn ids_are_unique_and_each_alias_names_a_listed_agent() {
    let mut ids: Vec<_> = KNOWN_HARNESSES.iter().map(|h| h.id).collect();
    ids.sort_unstable();
    ids.dedup();
    assert_eq!(ids.len(), KNOWN_HARNESSES.len(), "a harness id is listed twice");
    for harness in KNOWN_HARNESSES {
        if let McpAdd::SameAs(other) = harness.mcp {
            let other =
                known_harness(other).unwrap_or_else(|| panic!("{}: no {other}", harness.id));
            assert!(
                other.listed(),
                "{} is the same as {}, which is not listed",
                harness.id,
                other.id
            );
        }
    }
}

/// Each one-line add names the server, its program and its arguments exactly once; an agent
/// without one says why.
#[test]
fn every_listed_agent_has_a_line_or_a_reason() {
    for harness in KNOWN_HARNESSES.iter().filter(|h| h.listed()) {
        match harness.mcp {
            McpAdd::Line(words) => {
                for placeholder in [NAME, COMMAND, ARGS] {
                    let count = words.iter().filter(|w| **w == placeholder).count();
                    assert_eq!(count, 1, "{}: {placeholder} appears {count} times", harness.id);
                }
                assert_eq!(&words[..2], ["mcp", "add"], "{}", harness.id);
            }
            McpAdd::None(why) => assert!(!why.trim().is_empty(), "{}", harness.id),
            McpAdd::SameAs(_) => unreachable!(),
        }
    }
}

/// The lines as each CLI's `mcp add --help` reads them (2026-12-08).
#[test]
fn the_lines_follow_each_clis_own_syntax() {
    let line = |id: &str| {
        let harness = known_harness(id).unwrap();
        harness.mcp_add_args("cmux", "/x/cmux", &["mcp", "serve"]).map(|args| {
            std::iter::once(harness.cli.to_owned()).chain(args).collect::<Vec<_>>().join(" ")
        })
    };
    assert_eq!(line("claude").unwrap(), "claude mcp add --scope user cmux -- /x/cmux mcp serve");
    assert_eq!(line("codex").unwrap(), "codex mcp add cmux -- /x/cmux mcp serve");
    assert_eq!(line("gemini").unwrap(), "gemini mcp add --scope user cmux /x/cmux mcp serve");
    assert_eq!(line("antigravity").unwrap(), "agy mcp add cmux -- /x/cmux mcp serve");
    assert_eq!(line("grok").unwrap(), "grok mcp add --scope user cmux -- /x/cmux mcp serve");
    assert_eq!(line("hermes").unwrap(), "hermes mcp add cmux --command /x/cmux --args mcp serve");
    for none in ["opencode", "pi", "cursor"] {
        assert_eq!(line(none), None, "{none}");
        assert!(known_harness(none).unwrap().mcp_note().is_some(), "{none}");
    }
}
