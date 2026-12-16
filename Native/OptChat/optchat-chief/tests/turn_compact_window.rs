//! A Chief turn session does not auto-compact while the turn still works.
//!
//! A turn's first request is the system prompt and the view, 115-151k
//! tokens on Leo's Chief in Dec 7-13. Claude Code's tuned (`auto`)
//! compaction window put the threshold just above that, so 25 of 42 turn
//! sessions compacted mid-turn, 15-40 s each, and the summary dropped what
//! the turn had just read: 3 lookups ran again right after. A kept session
//! is prompted again only below `KEEP_MAX_TOKENS` (160k, brain/turns.rs),
//! so the turn's window sits above that, and over a lower user setting.

use optchat_chief::prompt::Tools;
use optchat_chief::session_dir::{SessionSetup, write};
use serde_json::Value;

const WINDOW_ENV: &str = "CLAUDE_CODE_AUTO_COMPACT_WINDOW";

#[test]
fn a_turn_session_compacts_only_past_the_kept_session_limit() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("mux");
    let paths = optchat_chief::paths::Paths::new(&home);
    paths.create().unwrap();
    let setup = SessionSetup {
        exe: "/x/optchat-chief".into(),
        env: Default::default(),
        instructions: None,
        tools: Tools::Mcp,
        // A user whose own settings env asks for a small window.
        user_env: [(WINDOW_ENV.to_owned(), "100000".to_owned())]
            .into_iter()
            .collect(),
        profile_tool: false,
        chiefs_tool: false,
    };
    write(&paths, &setup).unwrap();
    for name in ["settings.json", "settings.local.json"] {
        let settings: Value = serde_json::from_str(
            &std::fs::read_to_string(paths.session.join(".claude").join(name)).unwrap(),
        )
        .unwrap();
        let window: u64 = settings["env"][WINDOW_ENV]
            .as_str()
            .unwrap_or_else(|| panic!("{name}: no {WINDOW_ENV} in the turn's env: {settings}"))
            .parse()
            .unwrap();
        assert!(
            window >= 200_000,
            "{name}: a {window}-token window compacts a turn below the kept session limit"
        );
    }
}
