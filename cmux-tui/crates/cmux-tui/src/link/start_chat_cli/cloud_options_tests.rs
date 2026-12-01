//! A plan request's Cloud options (`env_vars`, `mcp_servers`): checked whole, carried to their hook, and never on a
//! warm spare made without them.

use serde_json::{Value, json};

use super::*;
// `tests`' own `use super::*` does not carry these on: they are the CLI module's private types.
use super::super::{CloudOptions, PlanRequest};
use crate::link::start_chat_cli::{CloudOptions, PlanRequest};

/// A plan whose Cloud options are well formed plans as before, and never binds the compose's warm spare.
#[test]
fn cloud_options_are_accepted_and_skip_the_warm_spare() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let request = json!({"key": key(), "account": "user-leo/team-a", "loaded": false,
        "credential_on_stdin": true, "reservation_key": key(),
        "env_vars": [
            {"name": "API_URL", "value": "https://example.test", "scope": "folder"},
            {"name": "NPM_TOKEN", "secret_ref": "npm-token", "scope": "dependency"},
            {"name": "API_URL", "value": "https://registry.test", "scope": "dependency"}
        ],
        "mcp_servers": ["mcp_github", "mcp_linear"]});
    let answer = super::super::plan_with_calls(
        &path,
        &request.to_string(),
        &mut "token\n".as_bytes(),
        &|_, _| panic!("a team send ensures nothing"),
        &|_, _| panic!("a start with Cloud options binds no spare"),
    );
    assert!(answer.get("error_code").is_none(), "{answer}");
    assert_eq!(answer["machine"], Value::Null, "{answer}");
}

/// Malformed options refuse the whole plan: nothing is started with part of what the person picked.
#[test]
fn malformed_cloud_options_refuse_the_plan() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let bad = [
        json!({"env_vars": [{"name": "1BAD", "value": "x", "scope": "folder"}]}),
        json!({"env_vars": [{"name": "A", "value": "x", "secret_ref": "s", "scope": "folder"}]}),
        json!({"env_vars": [{"name": "A", "scope": "folder"}]}),
        json!({"env_vars": [{"name": "A", "value": "x", "scope": "folder"},
                            {"name": "A", "value": "y", "scope": "folder"}]}),
        json!({"env_vars": [{"name": "A", "value": "x", "scope": "machine"}]}),
        json!({"mcp_servers": ["has space"]}),
    ];
    for options in bad {
        let mut request = json!({"key": key(), "account": "user-leo/"});
        for (name, value) in options.as_object().unwrap() {
            request[name] = value.clone();
        }
        let answer = plan(&path, &request.to_string());
        // An unknown scope fails to parse at all; every other case is the options' own refusal. Both are bad_request.
        assert_eq!(answer["error_code"], "bad_request", "{options}: {answer}");
        assert!(answer["machine"].is_null(), "{options}: {answer}");
    }
}

/// `mcp_servers: []` is "none", kept apart from an absent list ("not chosen"): it is a Cloud option of its own.
#[test]
fn an_empty_mcp_server_list_is_none_not_unset() {
    let none: PlanRequest =
        serde_json::from_value(json!({"key": key(), "account": "user-leo/", "mcp_servers": []}))
            .unwrap();
    let options = none.cloud_options().unwrap();
    assert_eq!(options.mcp_servers, Some(vec![]));
    assert_ne!(options, CloudOptions::default());
    let unset: PlanRequest =
        serde_json::from_value(json!({"key": key(), "account": "user-leo/"})).unwrap();
    assert_eq!(unset.cloud_options().unwrap(), CloudOptions::default());
}

/// MCP servers apply per chat at `agent-session-start`, so picking them alone still binds a warm spare.
#[test]
fn mcp_servers_alone_still_allow_a_warm_spare() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let called = std::cell::Cell::new(false);
    let request = json!({"key": key(), "account": "user-leo/", "loaded": false,
        "credential_on_stdin": true, "reservation_key": key(),
        "mcp_servers": ["cmux-hosted", "mcps_linear"]});
    let _ = super::super::plan_with_calls(
        &path,
        &request.to_string(),
        &mut "token\n".as_bytes(),
        &|_, _| Err(crate::cli::PlatformCallError::Unreachable("no ensure".into())),
        &|_, _| {
            called.set(true);
            Err(crate::cli::PlatformCallError::Unreachable("stub bind".into()))
        },
    );
    assert!(called.get(), "picking MCP servers alone should still attempt the warm spare bind");
}
