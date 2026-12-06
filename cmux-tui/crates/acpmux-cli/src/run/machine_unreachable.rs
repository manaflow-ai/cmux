//! `acpmux machine unreachable NAME [--why TEXT] [--clear]`: records that a transfer could not
//! reach a machine, so `machine pick` passes it over for a while, or forgets that. Writes one
//! file in acpmux's home; no daemon (`placement/reach.rs`).

use super::*;
use acpmux::placement::reach::{COOLDOWN_MS, Failures};

pub(super) fn run(name: String, why: Option<String>, clear: bool, json_out: bool) -> Result<()> {
    let line = Failures::update(&acpmux::config::home(), |failures| {
        if clear {
            if failures.clear(&name) {
                format!("{name}: failure forgotten; machine pick weighs it again")
            } else {
                format!("{name}: no failure recorded")
            }
        } else {
            let why = why.as_deref().unwrap_or("a transfer failed");
            failures.record(&name, why, acpmux::store::now_ms());
            format!("{name}: machine pick passes it over for {} min", COOLDOWN_MS / 60_000)
        }
    })?;
    if json_out {
        print_json(&json!({"name": name, "unreachable": !clear, "message": line}));
    } else {
        println!("{line}");
    }
    Ok(())
}
