//! Part of `Hub`; see `hub/mod.rs`. Harnesses whose chat permissions are cmux's own policy picks
//! (`server/requests/opencode_access.rs`: "Ask for approval" runs the `ask` policy, "Full access"
//! `approve-all`), never a mode sent to the agent: they offer no permission mode over ACP, yet
//! ask through `session/request_permission`, which the chat's policy answers.

/// Whether a chat of `family` takes the composer's policy picks.
pub(crate) fn family_has_access(family: &str) -> bool {
    family == "opencode"
}

#[cfg(test)]
#[path = "policy_access_tests.rs"]
mod tests;
