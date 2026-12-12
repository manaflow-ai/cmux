use super::TOP_LEVEL_ENGINE_VERBS;
use crate::cli::*;

#[test]
fn an_agent_s_engine_words_reach_the_engine_as_plain_cmux() {
    // The words an agent typed that cmux answered "unknown resource scope" (ask-cbd4994acf).
    for verb in
        ["last", "wait", "info", "bg", "who-else", "notices", "pending", "resolve", "new", "mac"]
    {
        assert!(TOP_LEVEL_ENGINE_VERBS.contains(&verb), "{verb}");
    }
    // cmux's own words stay cmux's.
    for word in ["ls", "search", "history", "open", "attach", "move", "list", "start", "stop"] {
        assert!(!TOP_LEVEL_ENGINE_VERBS.contains(&word), "{word}");
    }
}

#[test]
fn cmux_words_acpmux_forwards_are_cmux_words() {
    // `acpmux identify` runs `cmux identify` (acpmux cli/cmux_forward.rs): each word it hands on
    // must be one cmux answers, and never one cmux hands back to the engine.
    let root = crate::localization::catalog().local_server.cmux_root_help;
    for word in acpmux::cli::cmux_forward::CMUX_WORDS {
        assert!(!TOP_LEVEL_ENGINE_VERBS.contains(word), "{word} goes back to the engine");
        let cmux_word = Surface::Cmux.accepts(word)
            || listed_scope(root, word)
            || OWN_HELP_SCOPES.contains(word)
            || root.contains(&format!("cmux {word}"));
        assert!(cmux_word, "{word} is no cmux word");
    }
}

/// acpmux's docs/cmux-commands.md gives each acpmux command its cmux spelling (Leo, 2026-12-01:
/// "do we have the proper (when reasonable) cmux aliases for them/instructions for them? we ought
/// to"); acpmux's cmux_commands_tests checks it names every command. Here: each spelling it
/// promises reaches acpmux's one implementation, and each `app:` verb is really cmux's own.
#[test]
fn every_cmux_spelling_in_the_acpmux_command_table_reaches_acpmux() {
    let table =
        include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../acpmux/docs/cmux-commands.md"));
    let words = |s: &str| s.split_whitespace().map(str::to_owned).collect::<Vec<_>>();
    let mut checked = 0;
    for row in table.lines().filter_map(|line| line.strip_prefix("| `acpmux ")) {
        let (command, rest) = row.split_once("` | ").expect("a table row");
        let (cmux, _) = rest.split_once(" | ").expect("a table row");
        if let Some(spelling) =
            cmux.strip_prefix('`').and_then(|s| s.split_once('`')).map(|(s, _)| s)
        {
            let argv = words(spelling.strip_prefix("cmux ").expect("a cmux spelling"));
            if argv[0] == "agent" {
                assert_eq!(argv[1..], words(command)[..], "`acpmux {command}` is not `{spelling}`");
                assert!(agent_engine_requested(&argv), "`{spelling}` does not reach acpmux");
            } else {
                assert!(
                    TOP_LEVEL_ENGINE_VERBS.contains(&argv[0].as_str())
                        || JSON_AFTER_SCOPE.contains(&argv[0].as_str()),
                    "`{spelling}` is no cmux word that runs acpmux"
                );
            }
            checked += 1;
        } else if let Some(app) = cmux.strip_prefix("app: `") {
            let spelling = app.split_once('`').expect("app: `cmux agent VERB`").0;
            let argv = words(spelling.strip_prefix("cmux ").expect("a cmux spelling"));
            assert!(!agent_engine_requested(&argv), "`{spelling}` runs acpmux, not an app verb");
        }
    }
    assert!(checked > 100, "read only {checked} cmux spellings from the table");
}
