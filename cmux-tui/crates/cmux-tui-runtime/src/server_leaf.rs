//! Pure server wire, build-stamp, takeover, and relay-projection leaves.

pub mod agent_session_start_hosted_mcp;
pub mod agent_session_start_policy;
pub mod daemon_build;
pub mod remote_relay_project;
#[cfg(unix)]
pub mod takeover_in_flight;
