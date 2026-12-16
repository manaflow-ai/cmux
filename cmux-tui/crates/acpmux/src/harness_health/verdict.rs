//! One detection verdict per harness, from its health row (Leo 2026-12-08: "the logic in here/in
//! settings/in the model picker and wherever else should be the same"; "Install" showed for Claude
//! and Codex though both were installed). The picker, Settings > Harnesses and onboarding read this
//! verdict from `_acpmux/harness/health` (`verdict` on each row) and decide nothing of their own:
//!
//! - `missing`: its program is not on this Mac (Install);
//! - `installed-signed-out`: installed, and acpmux has evidence it is signed out or its sign-in
//!   expired (Sign in);
//! - `needs-update`: installed and signed in (or not known signed out), and a newer version exists;
//!   it still runs (Update);
//! - `ready`: installed, not known signed out, current.
//!
//! Sign-in is only reported from evidence (`harness_health/mod.rs`): an `unknown` sign-in is not a
//! signed-out one, so it never hides a harness that runs.

use super::channel::Channel;
use super::{Auth, HarnessHealth};
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verdict {
    #[serde(rename = "missing")]
    Missing,
    #[serde(rename = "installed-signed-out")]
    SignedOut,
    #[serde(rename = "needs-update")]
    NeedsUpdate,
    #[serde(rename = "ready")]
    Ready,
}

impl HarnessHealth {
    /// This harness's one verdict.
    pub fn verdict(&self) -> Verdict {
        // A launcher (`npx`, `uvx`) runs a program it fetches: found or not, nothing is missing.
        let launcher = matches!(self.channel, Channel::Launcher);
        if matches!(self.channel, Channel::Missing) || (self.path.is_none() && !launcher) {
            return Verdict::Missing;
        }
        if matches!(self.auth, Auth::SignedOut | Auth::Expired) {
            return Verdict::SignedOut;
        }
        if self.outdated {
            return Verdict::NeedsUpdate;
        }
        Verdict::Ready
    }
}

/// `rows` as `_acpmux/harness/health` answers them: each row with its `verdict`.
pub fn with_verdicts(rows: &[HarnessHealth]) -> Vec<Value> {
    rows.iter()
        .map(|row| {
            let mut value = serde_json::to_value(row).unwrap_or(Value::Null);
            if let Some(object) = value.as_object_mut() {
                let verdict = serde_json::to_value(row.verdict()).unwrap_or(Value::Null);
                object.insert("verdict".to_owned(), verdict);
            }
            value
        })
        .collect()
}

/// `rows`, a health check that may predate the harness's model probe, with each probe refusal
/// since: a row whose sign-in reads unknown takes the sign-in a later probe's error names.
pub fn with_probe_refusals(
    mut rows: Vec<HarnessHealth>,
    probe_errors: &std::collections::HashMap<String, String>,
) -> Vec<HarnessHealth> {
    for row in &mut rows {
        let Some(error) = probe_errors.get(&row.id) else {
            continue;
        };
        // The same rule a check applies to the probe error it sees (`mod.rs`): a sign-in the
        // message names, never a transport failure; a known sign-in stays the check's.
        if row.auth != Auth::Unknown
            || (!super::names_sign_in(error) && !crate::recovery::probe_needs_person(error))
        {
            continue;
        }
        let auth = super::auth_failure(error);
        if auth != Auth::Unknown {
            row.auth = auth;
            row.auth_detail = Some(error.clone());
        }
    }
    rows
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "verdict_tests.rs"]
mod tests;
