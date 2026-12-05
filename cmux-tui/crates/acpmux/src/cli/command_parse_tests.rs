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
    use crate::cli::output::PromptId;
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

mod send_cancel_tests {
    use crate::cli::command::{Cli, Command};
    use clap::Parser;

    #[test]
    fn cancel_and_expire_older_than_parse_and_conflict() {
        let Ok(Cli { command: Some(Command::Send { cancel_args, .. }), .. }) =
            Cli::try_parse_from(["acpmux", "send", "--cancel", "d-123"])
        else {
            panic!("expected send --cancel");
        };
        assert_eq!(cancel_args.cancel.as_deref(), Some("d-123"));
        assert_eq!(cancel_args.expire_older_than, None);

        let Ok(Cli { command: Some(Command::Send { cancel_args, .. }), .. }) =
            Cli::try_parse_from(["acpmux", "send", "--expire-older-than", "30m"])
        else {
            panic!("expected send --expire-older-than");
        };
        assert_eq!(cancel_args.cancel, None);
        assert_eq!(cancel_args.expire_older_than, Some(1_800_000));

        assert!(
            Cli::try_parse_from([
                "acpmux",
                "send",
                "--cancel",
                "d-1",
                "--expire-older-than",
                "30m"
            ])
            .is_err()
        );
    }
}
