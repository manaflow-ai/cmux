//! `cmux app access [list] | revoke <key> [--use <use>]`: the programs the person allowed to use the
//! app control socket's sensitive requests (terminal commands, browser cookies, the account
//! sign-in, ...) on cmux's card, and what for. The app keeps the list in its Keychain item; this
//! reads it (`socket.approvals.list`) and takes an answer back (`socket.approvals.revoke`). Nothing
//! here adds a program: only the person's click on the card does.

use serde_json::{Map, Value, json};

use super::options::Options;
use super::{AppCommand, READ_TIMEOUT, UsageError};

pub(in crate::cli) const USAGE: &str = "\
usage: cmux app access [list]
       cmux app access revoke <key> [--use <use>]
Programs you allowed to use the cmux control socket's sensitive requests (run
terminal commands, read browser cookies, use your account sign-in, ...) and
what for, as you answered cmux's card. `revoke` takes back one use, or every
use of the program without --use: the next request asks you again. <key> is a
program's key from `cmux app access list`.";

/// The command for `rest`, the words after `app access`.
pub(super) fn parse(rest: &[String]) -> Result<AppCommand, UsageError> {
    let call = |method, params| AppCommand::Call {
        method,
        params,
        timeout: Some(READ_TIMEOUT),
        pick: None,
    };
    match rest.split_first() {
        None => Ok(call("socket.approvals.list", json!({}))),
        Some((verb, tail)) if verb == "list" => {
            Options::parse(tail, &[], &[])?;
            Ok(call("socket.approvals.list", json!({})))
        }
        Some((verb, tail)) if verb == "revoke" => {
            let Some((key, tail)) = tail.split_first().filter(|(key, _)| !key.starts_with('-'))
            else {
                return Err(UsageError::new(USAGE));
            };
            let options = Options::parse(tail, &["use"], &[])?;
            let mut params = Map::new();
            params.insert("key".into(), json!(key));
            if let Some(use_) = options.value("use") {
                params.insert("use".into(), json!(use_));
            }
            Ok(call("socket.approvals.revoke", Value::Object(params)))
        }
        Some(_) => Err(UsageError::new(USAGE)),
    }
}

#[cfg(test)]
#[path = "access_tests.rs"]
mod tests;
