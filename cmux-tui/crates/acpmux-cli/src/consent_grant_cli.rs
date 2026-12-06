//! CLI dispatch for `acpmux machine grantors list|rm ID`.

use acpmux::cli::cloud_join;
use acpmux::cli::consent_grant::{TrustError, list, trust};
use acpmux::cli::output;
use anyhow::Result;
use serde_json::Value;

pub(crate) fn run_grantors(cmd: crate::command_host::GrantorsCmd, json_out: bool) -> Result<()> {
    use crate::command_host::GrantorsCmd;
    let authority = cloud_join::authority()?;
    let value = match cmd {
        GrantorsCmd::List => list(&authority),
        GrantorsCmd::Rm { id } => {
            let account = cloud_join::machine_user_id();
            let now = acpmux::store::now_ms();
            trust(&authority, &id, false, account.as_deref(), now).map_err(|error| match error {
                TrustError::Invalid(message) => anyhow::anyhow!(message),
                TrustError::Store => anyhow::anyhow!("this machine's consent store is unavailable"),
            })?
        }
    };
    if json_out {
        output::print_json(&value);
        return Ok(());
    }
    if let Some(pins) = value.get("grantors").and_then(Value::as_array) {
        if pins.is_empty() {
            println!("no Mac may switch Control and Screen here");
        }
        for pin in pins {
            let text = |key: &str| pin.get(key).and_then(Value::as_str).unwrap_or_default();
            let words = pin.get("words").map(Value::to_string).unwrap_or_default();
            println!("{}  {}  {}  {words}", text("id"), text("name"), text("account"));
        }
        for ask in value.get("grantorAsks").and_then(Value::as_array).into_iter().flatten() {
            println!("pending ask (answer it in the cmux app here): {ask}");
        }
    } else {
        let unpinned = value.get("unpinned").and_then(Value::as_bool) == Some(true);
        println!("{}", if unpinned { "removed" } else { "no such Mac was trusted" });
    }
    Ok(())
}
