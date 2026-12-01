use super::{ENGINE_ONLY_WORDS, TOP_LEVEL_ENGINE_VERBS};
use crate::cli::*;

#[test]
fn an_agent_s_engine_words_reach_the_engine_as_plain_cmux() {
    // The words an agent typed that cmux answered "unknown resource scope" (ask-cbd4994acf).
    for verb in ["last", "wait", "info", "bg", "who-else", "notices", "pending", "resolve", "new"] {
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

#[test]
fn every_engine_command_has_a_plain_cmux_spelling_or_a_reason() {
    // Leo, 2026-12-01: "for all of these acpmux things, do we have the proper (when reasonable)
    // cmux aliases for them/instructions for them? we ought to" (ask-fbcf5785b4).
    let mut missing = Vec::new();
    for word in acpmux::cli::command::visible_root_words() {
        if !TOP_LEVEL_ENGINE_VERBS.contains(&word.as_str())
            && !ENGINE_ONLY_WORDS.contains(&word.as_str())
        {
            missing.push(word);
        }
    }
    assert!(
        missing.is_empty(),
        "engine commands with no plain cmux word: {missing:?}; add each to TOP_LEVEL_ENGINE_VERBS, \
         or to ENGINE_ONLY_WORDS with its reason"
    );
    for word in ENGINE_ONLY_WORDS {
        assert!(!TOP_LEVEL_ENGINE_VERBS.contains(word), "{word} is in both lists");
    }
}
