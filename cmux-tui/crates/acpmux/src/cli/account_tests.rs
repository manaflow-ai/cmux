use super::*;
use crate::cli::command::{Cli, Command};
use clap::Parser as _;

fn parse_account(argv: &[&str]) -> AccountArgs {
    let cli = Cli::try_parse_from(argv).expect("account argv parses");
    match cli.command {
        Some(Command::Account(args)) => args,
        _ => panic!("expected Account subcommand for {argv:?}"),
    }
}

#[test]
fn readiness_reads_one_line_per_provider() {
    let reply = json!({"providers": [
        {"family": "github", "state": "ready", "account": "github:bob", "label": "bob"},
        {"family": "codex", "state": "signInRequired"},
        {"family": "claude", "state": "notInstalled"},
    ]});
    assert_eq!(
        readiness_lines(&reply),
        ["github  ready  bob (github:bob)", "codex   sign-in required", "claude  not installed"]
    );
}

#[test]
fn peer_flag_parses_before_and_after_read_only_subcommands() {
    for argv in [
        &["acpmux", "account", "list", "--peer", "leo-home"][..],
        &["acpmux", "account", "--peer", "leo-home", "list"][..],
    ] {
        assert_eq!(
            parse_account(argv),
            AccountArgs { peer: Some("leo-home".into()), cmd: AccountCmd::List { family: None } }
        );
    }

    assert_eq!(
        parse_account(&["acpmux", "account", "list", "--peer", "leo-home", "--family", "codex"]),
        AccountArgs {
            peer: Some("leo-home".into()),
            cmd: AccountCmd::List { family: Some("codex".into()) },
        }
    );

    for argv in [
        &["acpmux", "account", "readiness", "--peer", "leo-home"][..],
        &["acpmux", "account", "--peer", "leo-home", "readiness"][..],
    ] {
        assert_eq!(
            parse_account(argv),
            AccountArgs { peer: Some("leo-home".into()), cmd: AccountCmd::Readiness }
        );
    }

    for argv in [
        &["acpmux", "account", "usage", "codex-login", "--peer", "leo-home", "--kept-only"][..],
        &["acpmux", "account", "--peer", "leo-home", "usage", "codex-login", "--kept-only"][..],
    ] {
        assert_eq!(
            parse_account(argv),
            AccountArgs {
                peer: Some("leo-home".into()),
                cmd: AccountCmd::Usage { id: Some("codex-login".into()), kept_only: true },
            }
        );
    }

    assert_eq!(
        parse_account(&["acpmux", "account", "usage", "--peer", "leo-home"]),
        AccountArgs {
            peer: Some("leo-home".into()),
            cmd: AccountCmd::Usage { id: None, kept_only: false },
        }
    );
}

#[test]
fn peer_is_rejected_on_mutating_account_subcommands() {
    assert!(require_local_peer(&None).is_ok());
    let err = require_local_peer(&Some("leo-home".into())).unwrap_err();
    assert!(err.to_string().contains("read-only"), "{err}");
}

#[test]
fn params_builders_omit_unset_fields_and_never_add_credentials() {
    assert_eq!(list_params(None, None), json!({}));
    assert_eq!(
        list_params(Some("leo-home"), Some("codex")),
        json!({"peer": "leo-home", "family": "codex"})
    );
    assert_eq!(readiness_params(None), json!({}));
    assert_eq!(readiness_params(Some("leo-home")), json!({"peer": "leo-home"}));
    assert_eq!(usage_params("codex-login", None, false), json!({"id": "codex-login"}));
    let p = usage_params("claude-login", Some("leo-home"), true);
    assert_eq!(p, json!({"id": "claude-login", "peer": "leo-home", "keptOnly": true}));
    assert!(p.get("claudeCredentials").is_none());
}

#[test]
fn account_supports_usage_selects_signed_in_subscription_accounts_only() {
    assert!(account_supports_usage(
        &json!({"id": "codex-login", "family": "codex", "signedIn": true})
    ));
    assert!(account_supports_usage(
        &json!({"id": "claude-login", "family": "claude", "signedIn": true})
    ));
    assert!(account_supports_usage(
        &json!({"id": "antigravity-login", "family": "antigravity", "signedIn": true})
    ));
    assert!(!account_supports_usage(
        &json!({"id": "codex-2", "family": "codex", "signedIn": false})
    ));
    assert!(!account_supports_usage(
        &json!({"id": "claude-key", "family": "claude", "signedIn": true, "key": true})
    ));
    assert!(!account_supports_usage(
        &json!({"id": "github:bob", "family": "github", "signedIn": true})
    ));
}

#[test]
fn usage_line_formats_windows_plan_resets_and_states() {
    let reply = json!({
        "id": "codex-login",
        "usageLimits": {
            "windows": [
                {"id": "session", "usedPercent": 22.0, "windowMins": 300, "resetsAt": 1_790_000_000},
                {"id": "weekly", "usedPercent": 41.5, "windowMins": 10080, "resetsAt": 1_790_500_000},
            ],
            "plan": "pro",
        },
        "kept": true,
    });
    let line = usage_line(&reply);
    assert!(line.starts_with("codex-login"), "{line}");
    assert!(line.contains("5h 22% (resets 2026-09-21 14:13Z)"), "{line}");
    assert!(line.contains("7d 41.5% (resets 2026-09-27 09:06Z)"), "{line}");
    assert!(line.contains("[pro]"), "{line}");
    assert!(line.contains("(kept)"), "{line}");

    let skipped = json!({"id": "codex-2", "usageLimits": null, "skipped": "signedOut"});
    assert_eq!(usage_line(&skipped), format!("{:<28} skipped (signedOut)", "codex-2"));

    let stale = json!({
        "id": "claude-login",
        "usageLimits": {"windows": [{"id": "session", "usedPercent": 35.0, "windowMins": 300}]},
        "stale": true,
        "error": "token expired",
    });
    let stale_line = usage_line(&stale);
    assert!(stale_line.contains("5h 35%"), "{stale_line}");
    assert!(stale_line.contains("(stale: token expired)"), "{stale_line}");
}
