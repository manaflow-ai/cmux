//! Part of `Hub`; see `hub/mod.rs`. Harnesses whose chat permissions are cmux's own policy picks
//! (`server/requests/opencode_access.rs`: "Ask for approval" runs the `ask` policy, "Full access"
//! `approve-all`), never a mode sent to the agent: they offer no permission mode over ACP, yet
//! ask through `session/request_permission`, which the chat's policy answers.

/// The families whose chats take the composer's policy picks. OpenCode: Build and Plan are its
/// agents, not approval levels. DeepSeek Harness (`dsh --profile acp`, 0.3.0-rc.2) offers no mode
/// over ACP, and its `acp` profile runs the workspace-write sandbox with approval policy `ask`,
/// asking through `session/request_permission` (`allow-once`, `reject-once`) before what that
/// sandbox does not allow; `approve-all` answers those with its one-time allow.
const FAMILIES: [&str; 2] = ["opencode", "deepseek"];

/// Whether a chat of `family` takes the composer's policy picks.
pub(crate) fn family_has_access(family: &str) -> bool {
    FAMILIES.contains(&family)
}

#[cfg(test)]
#[path = "web_modes_policy_access_tests.rs"]
mod tests;
