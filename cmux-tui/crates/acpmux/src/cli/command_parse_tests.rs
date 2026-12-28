//! Parse tests for `command.rs` (`Cli`), moved out unchanged to keep that file under the size limit.

mod config_set_tests {
    use crate::cli::command::{Cli, Command};
    use clap::Parser;

    #[test]
    fn config_set_accepts_session_resource_assignment() {
        let cli =
            Cli::try_parse_from(["acpmux", "config", "--set", "session.memory_mb=6144"]).unwrap();
        match cli.command {
            Some(Command::Config { set: Some(value), .. }) => {
                assert_eq!(value, "session.memory_mb=6144")
            }
            _ => panic!("unexpected command"),
        }
    }
}

mod deadline_defaults_tests {
    use crate::cli::command::{Cli, Command};
    use clap::Parser;

    #[test]
    fn send_waits_for_a_live_peer_by_default() {
        let cli = Cli::try_parse_from(["acpmux", "send", "session", "slow reply"]).unwrap();
        match cli.command {
            Some(Command::Send { stall, .. }) => assert_eq!(stall, 0),
            _ => panic!("expected send command"),
        }
    }

    #[test]
    fn explicit_stall_remains_a_caller_choice() {
        let cli = Cli::try_parse_from(["acpmux", "send", "session", "--stall", "7"]).unwrap();
        match cli.command {
            Some(Command::Send { stall, .. }) => assert_eq!(stall, 7),
            _ => panic!("expected send command"),
        }
    }

    /// `acpmux send --gather` (`hub/cold_wake.rs`): a named sender's message or notice that waits
    /// for the chat's batch, and so never waits for its reply.
    #[test]
    fn a_gather_send_parses_and_never_waits_for_a_reply() {
        let parse = |argv: &[&str]| Cli::try_parse_from(argv);
        assert!(parse(&["acpmux", "send", "c", "hi", "--gather", "--from", "forum"]).is_ok());
        let notice = [
            "acpmux",
            "send",
            "c",
            "--notice",
            "--severity",
            "info",
            "--title",
            "T",
            "--sender",
            "slack",
            "--gather",
        ];
        assert!(parse(&notice).is_ok());
        for clash in ["--wait", "--quiet"] {
            assert!(parse(&["acpmux", "send", "c", "hi", "--gather", clash]).is_err(), "{clash}");
        }
    }
}

/// `acpmux send --fanout-ok` (`server/script_fanout.rs`): a script's one text to the fleet on
/// purpose, carried as `_meta.acpmux.fanoutOk`; off unless asked.
mod fanout_ok_tests {
    use crate::cli::command::{Cli, Command};
    use crate::output::PromptId;
    use clap::Parser;

    fn parsed(args: &[&str]) -> bool {
        match Cli::try_parse_from(args).unwrap().command {
            Some(Command::Send { fanout_ok, .. }) => fanout_ok,
            _ => panic!("expected send command"),
        }
    }

    #[test]
    fn the_flag_parses_and_is_off_by_default() {
        assert!(parsed(&["acpmux", "send", "s", "hi", "--fanout-ok"]));
        assert!(!parsed(&["acpmux", "send", "s", "hi"]));
    }

    #[test]
    fn the_flag_reaches_the_request() {
        let mut id = PromptId::new(None);
        let off = id.params("s", "hi", false, None);
        assert_eq!(off.pointer("/_meta/acpmux/fanoutOk"), None);
        id.fanout_ok = true;
        let on = id.params("s", "hi", false, None);
        assert!(crate::server::script_fanout::fanout_ok(&on));
    }
}

mod account_switch_cli_parse_tests {
    use crate::cli::command::{Cli, Command};
    use clap::Parser;

    #[test]
    fn accounts_parses_family_usage_cached_session_and_json() {
        let cli = Cli::try_parse_from([
            "acpmux",
            "accounts",
            "--family",
            "antigravity",
            "--usage",
            "--cached",
            "--session",
            "leo-home/s-1",
            "--json",
        ])
        .unwrap();
        assert!(cli.json);
        match cli.command {
            Some(Command::Accounts(args)) => {
                assert_eq!(args.family.as_deref(), Some("antigravity"));
                assert!(args.usage);
                assert!(args.cached);
                assert_eq!(args.session.as_deref(), Some("leo-home/s-1"));
            }
            _ => panic!("unexpected command"),
        }
        assert!(Cli::try_parse_from(["acpmux", "accounts", "--cached"]).is_err());

        let peer_cli = Cli::try_parse_from([
            "acpmux",
            "accounts",
            "--peer",
            "leo-home",
            "--family",
            "claude",
            "--usage",
            "--cached",
            "--json",
        ])
        .unwrap();
        assert!(peer_cli.json);
        match peer_cli.command {
            Some(Command::Accounts(args)) => {
                assert_eq!(args.peer.as_deref(), Some("leo-home"));
                assert_eq!(args.family.as_deref(), Some("claude"));
                assert!(args.usage);
                assert!(args.cached);
                assert!(args.session.is_none());
            }
            _ => panic!("unexpected command"),
        }
    }

    #[test]
    fn switch_account_parses_single_batch_replace_tab_and_wake_flags() {
        let cli = Cli::try_parse_from([
            "acpmux",
            "switch-account",
            "s-1",
            "s-2",
            "--to",
            "work@cmux.dev",
            "--replace-tab",
            "--wake",
            "--wake-prompt",
            "Keep going",
            "--from",
            "personal@cmux.dev",
            "--pane",
            "pane_9",
            "--only-quota-blocked",
            "--after-turn",
            "--json",
        ])
        .unwrap();
        assert!(cli.json);
        match cli.command {
            Some(Command::SwitchAccount(args)) => {
                assert_eq!(args.sessions, vec!["s-1", "s-2"]);
                assert_eq!(args.to, "work@cmux.dev");
                assert!(args.replace_tab);
                assert!(args.wake);
                assert_eq!(args.wake_prompt.as_deref(), Some("Keep going"));
                assert_eq!(args.from.as_deref(), Some("personal@cmux.dev"));
                assert_eq!(args.pane.as_deref(), Some("pane_9"));
                assert!(args.only_quota_blocked);
                assert!(args.after_turn);
                assert!(args.peer.is_none());
            }
            _ => panic!("unexpected command"),
        }
        let peer_sw = Cli::try_parse_from([
            "acpmux",
            "switch-account",
            "--peer",
            "leo-home",
            "--only-quota-blocked",
            "--to",
            "codex-2",
            "--json",
        ])
        .unwrap();
        assert!(peer_sw.json);
        match peer_sw.command {
            Some(Command::SwitchAccount(args)) => {
                assert_eq!(args.peer.as_deref(), Some("leo-home"));
                assert_eq!(args.to, "codex-2");
                assert!(args.only_quota_blocked);
                assert!(args.sessions.is_empty());
            }
            _ => panic!("unexpected command"),
        }
        assert!(Cli::try_parse_from(["acpmux", "switch-account", "s-1"]).is_err());
        assert!(
            Cli::try_parse_from([
                "acpmux",
                "switch-account",
                "s-1",
                "--to",
                "work@cmux.dev",
                "--wake-prompt",
                "hi"
            ])
            .is_err()
        );
    }
}
