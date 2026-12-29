//! Post-relaunch update health decisions.

use super::{OpError, de};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Check {
    pub name: String,
    pub ok: bool,
    #[serde(default)]
    pub reason: String,
    #[serde(default)]
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Decision {
    pub failed: Vec<Check>,
    pub can_go_back: bool,
    pub offer_go_back: bool,
    pub summary: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Request {
    ok: bool,
    checks: Vec<Check>,
    previous_kept: bool,
    runs_picked_build: bool,
}

pub fn decide(
    ok: bool,
    checks: Vec<Check>,
    previous_kept: bool,
    runs_picked_build: bool,
) -> Decision {
    let failed = if ok {
        Vec::new()
    } else {
        checks
            .into_iter()
            .filter(|check| !check.ok && check.reason != "skipped")
            .collect::<Vec<_>>()
    };
    let mut summary = String::with_capacity(
        failed
            .iter()
            .map(|c| c.name.len().saturating_add(c.reason.len()).saturating_add(4))
            .fold(0usize, usize::saturating_add),
    );
    for (i, check) in failed.iter().enumerate() {
        if i > 0 {
            summary.push_str(", ");
        }
        summary.push_str(&check.name);
        summary.push_str(": ");
        summary.push_str(&check.reason);
    }
    let can_go_back = !failed.is_empty() && previous_kept;
    Decision { failed, can_go_back, offer_go_back: can_go_back && !runs_picked_build, summary }
}

pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    match op {
        "health.decide" => {
            let request: Request = de(request)?;
            Ok(json!(decide(
                request.ok,
                request.checks,
                request.previous_kept,
                request.runs_picked_build,
            )))
        }
        _ => Err(OpError::Unknown),
    }
}

#[cfg(test)]
#[path = "health_tests.rs"]
mod tests;
