//! Re-export shim for `acpmux_session::folder_instructions` plus `acpmux::config::Config` tests.

pub use acpmux_session::folder_instructions::*;

#[cfg(all(test, acpmux_tests_rest))]
mod config_tests {
    use super::*;

    fn folder(files: &[(&str, &str)]) -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        for (name, text) in files {
            let path = dir.path().join(name);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, text).unwrap();
        }
        dir
    }

    #[test]
    fn a_cached_claude_folder_does_not_build_a_folder_context_block() {
        let dir = folder(&[
            ("AGENTS.md", "duplicate system prompt"),
            (
                ".claude/CLAUDE.md",
                "Your instructions are your system prompt. This folder's AGENTS.md holds the same text for other harnesses.\n",
            ),
        ]);
        let meta: crate::store::SessionMeta = serde_json::from_value(serde_json::json!({
            "schema": "acpmux.session.v1", "id": "s", "name": "s", "harness": "claude",
            "cwd": dir.path(), "status": "idle", "createdAt": 0, "updatedAt": 0,
        }))
        .unwrap();
        let parts =
            crate::context_inventory::snapshot_session(&meta, &crate::config::Config::default());
        let mut blocks = Vec::new();
        crate::context_inventory::append_snapshot(Some(&parts), &mut blocks);
        let text: Vec<&str> = blocks.iter().filter_map(|b| b["text"].as_str()).collect();
        assert!(
            text.iter().all(|t| !t.starts_with("<cmux-folder-context>")),
            "the cached preset must not receive a duplicate folder block: {text:?}"
        );
        assert!(!text.iter().any(|t| t.contains("duplicate system prompt")));
    }

    #[test]
    fn a_claude_sessions_first_turn_carries_the_folders_fallback_once_captured() {
        let dir = folder(&[("GEMINI.md", "codeword KESTREL")]);
        let meta: crate::store::SessionMeta = serde_json::from_value(serde_json::json!({
            "schema": "acpmux.session.v1", "id": "s", "name": "s", "harness": "claude",
            "cwd": dir.path(), "status": "idle", "createdAt": 0, "updatedAt": 0,
        }))
        .unwrap();
        let parts =
            crate::context_inventory::snapshot_session(&meta, &crate::config::Config::default());
        // The file changing after the session began changes nothing it was given.
        std::fs::write(dir.path().join("GEMINI.md"), "later").unwrap();
        let mut blocks = Vec::new();
        crate::context_inventory::append_snapshot(Some(&parts), &mut blocks);
        let text: Vec<&str> = blocks.iter().filter_map(|b| b["text"].as_str()).collect();
        let folder = text.iter().find(|t| t.starts_with("<cmux-folder-context>")).unwrap();
        assert!(folder.contains("codeword KESTREL"));
        assert!(!folder.contains("later"));
    }

    #[test]
    fn a_claude_code_profile_of_its_own_family_reads_claude_md() {
        let mut cfg = crate::config::Config::default();
        cfg.harnesses.insert(
            "claude-sr2".into(),
            serde_json::from_value(serde_json::json!({
                "kind": "claude-stdio", "argv": ["sr2"], "family": "claude-sr2",
            }))
            .unwrap(),
        );
        let family = crate::context_inventory::family_for_folder(&cfg, "claude-sr2");
        assert_eq!(family, "claude");
        let dir = folder(&[("CLAUDE.md", "c"), ("AGENTS.md", "a")]);
        assert!(part(&family, dir.path()).is_none());
    }
}
