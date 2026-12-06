//! CLI argument conversion for `acpmux send --notice`.

pub use acpmux::cli::send_notice::*;

use acpmux::cli::errors::AppError;
use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use crate::command::SendNotice;

/// The notice `acpmux send` sends, from its flags: `None` without `--notice`.
pub(crate) fn of_args(
    args: SendNotice,
    from: Option<&str>,
    env: impl Fn(&str) -> Option<String>,
) -> Result<Option<Notice>, AppError> {
    if !args.notice {
        return Ok(None);
    }
    let sender = args.sender.or_else(|| default_sender(from, &env)).ok_or_else(|| {
        AppError::usage("send --notice needs a sender: --sender NAME, --from NAME or ACPMUX_FROM")
    })?;
    let mut raw = json!({"sender": sender, "severity": args.severity, "title": args.title});
    match args.host {
        Some(host) => {
            raw.set("host", json!(host));
        }
        None => {
            let here = acpmux::host_pressure::host_name();
            let here = here.strip_suffix(".local").unwrap_or(&here).to_owned();
            if checked(json!({"sender": "x", "severity": "info", "title": "x", "host": here}))
                .is_ok()
            {
                raw.set("host", json!(here));
            }
        }
    }
    if !args.links.is_empty() {
        let links: Vec<Value> =
            args.links.iter().map(|l| acpmux::prompt_provenance::notice_link(l)).collect();
        raw.set("links", json!(links));
    }
    checked(raw).map(Some).map_err(|e| AppError::usage(format!("send --notice: {e}")))
}

#[cfg(test)]
#[path = "send_notice_tests.rs"]
mod tests;
