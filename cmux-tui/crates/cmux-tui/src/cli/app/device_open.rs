//! `cmux device NAME open`: shows one of your own Macs, signed in to the same account, in the
//! cmux app's sidebar with its live workspaces (`machine.open`). It makes nothing on that Mac.

use serde_json::json;

use super::{AppCommand, MACHINE_CALL_TIMEOUT, UsageError};

/// `cmux device NAME open`; the app reaches the Mac and answers `{machine, name}` or why not.
pub(in crate::cli) const OPEN_METHOD: &str = "machine.open";
const USAGE: &str = "usage: cmux device <name> open";

/// The app command for `args`, or `Ok(None)` when they are not `device NAME open`.
pub(super) fn parse(args: &[String]) -> Result<Option<AppCommand>, UsageError> {
    let [scope, name, verb, rest @ ..] = args else { return Ok(None) };
    // `device add open` adds a host called `open`.
    if scope != "device"
        || name.starts_with('-')
        || name == "add"
        || verb != "open"
        || !args.is_empty()
    {
        return Ok(None);
    }
    if !rest.is_empty() || name.trim().is_empty() {
        return Err(UsageError::new(USAGE));
    }
    Ok(Some(AppCommand::Call {
        method: OPEN_METHOD,
        params: json!({ "machine": name }),
        timeout: Some(MACHINE_CALL_TIMEOUT),
        pick: None,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(words: &[&str]) -> Vec<String> {
        words.iter().map(ToString::to_string).collect()
    }

    /// `cmux device NAME open` opens one of your Macs in the app; `device add open` adds a host.
    #[test]
    fn device_open_calls_the_apps_machine_open() {
        let command = super::super::parse(&args(&["device", "Studio", "open"])).unwrap();
        let Some(AppCommand::Call { method, params, .. }) = command else {
            panic!("expected a call, got {command:?}");
        };
        assert_eq!(method, "machine.open");
        assert_eq!(params, json!({ "machine": "Studio" }));
        assert!(parse(&args(&["device", "Studio", "open", "now"])).is_err());
        for other in
            [["device", "Studio", "show"], ["device", "--json", "open"], ["device", "add", "open"]]
        {
            assert!(parse(&args(&other)).unwrap().is_none(), "{other:?}");
        }
    }
}
