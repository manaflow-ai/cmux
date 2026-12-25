//! `cmux api`: discover and invoke the connected daemon's versioned API.
//!
//! Discovery uses the workspace RPC because it is available through every
//! connected daemon, including a daemon reached through a remote route.

use std::io::Read;

use cmux_remote_protocol::WorkspaceRequest;
use serde_json::json;

const USAGE: &str = "usage: cmux api list|llms [--json]\n       cmux api describe METHOD [--json]\n       cmux api call [REQUEST_JSON]\n\napi call reads a WorkspaceRequest JSON object from stdin when REQUEST_JSON is omitted.\n";

/// Handles `cmux api ...` before the resource command parser sees the words.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, words) = super::super::parse_globals(args).ok()?;
    let [scope, rest @ ..] = words.as_slice() else { return None };
    if scope != "api" {
        return None;
    }
    if rest.is_empty() || rest.iter().any(|word| word == "--help" || word == "-h") {
        print!("{USAGE}");
        return Some(0);
    }
    let Some((verb, tail)) = rest.split_first() else {
        return Some(2);
    };
    let request = match verb.as_str() {
        "list" if tail.is_empty() => WorkspaceRequest::ApiList {},
        "llms" if tail.is_empty() => WorkspaceRequest::ApiLlms {},
        "describe" if tail.len() == 1 && !tail[0].starts_with('-') => {
            WorkspaceRequest::ApiDescribe { method: tail[0].clone() }
        }
        "call" => return call(tail),
        _ => {
            let _ = global;
            eprintln!("cmux api: invalid arguments\n{USAGE}");
            return Some(2);
        }
    };
    let encoded = match serde_json::to_string(&request) {
        Ok(encoded) => encoded,
        Err(error) => {
            eprintln!("cmux api: cannot encode request: {error}");
            return Some(1);
        }
    };
    let rpc_args = vec!["rpc".to_owned(), "--request".to_owned(), encoded];
    Some(crate::remote_cli::run(&rpc_args, USAGE, crate::config::StartupConfigSnapshot::load))
}

fn call(tail: &[String]) -> Option<i32> {
    if tail.len() > 1 {
        eprintln!("cmux api call accepts one JSON request, or reads it from stdin\n{USAGE}");
        return Some(2);
    }
    let input = if let Some(encoded) = tail.first() {
        encoded.clone()
    } else {
        let mut input = String::new();
        if std::io::stdin().read_to_string(&mut input).is_err() {
            eprintln!("cmux api call: could not read stdin");
            return Some(2);
        }
        input
    };
    let request: WorkspaceRequest = match serde_json::from_str(&input) {
        Ok(request) => request,
        Err(error) => {
            eprintln!("cmux api call: invalid WorkspaceRequest JSON: {error}");
            return Some(2);
        }
    };
    let encoded = serde_json::to_string(&request).unwrap_or_else(|_| json!({}).to_string());
    let rpc_args = vec!["rpc".to_owned(), "--request".to_owned(), encoded];
    Some(crate::remote_cli::run(&rpc_args, USAGE, crate::config::StartupConfigSnapshot::load))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn api_is_not_claimed_by_other_commands() {
        assert_eq!(run_if_requested(&["workspace".into(), "list".into()]), None);
    }

    #[test]
    fn invalid_api_arguments_are_usage_errors() {
        assert_eq!(run_if_requested(&["api".into(), "describe".into()]), Some(2));
    }
}
