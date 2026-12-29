//! Consolidated live integration test harness for `cmux-daemon-client`.

#[cfg(unix)]
#[path = "../mirror_agent_tabs_live.rs"]
mod mirror_agent_tabs_live;
#[cfg(unix)]
#[path = "../mirror_live.rs"]
mod mirror_live;
#[cfg(unix)]
#[path = "../session_deltas_live.rs"]
mod session_deltas_live;
#[cfg(unix)]
#[path = "../spaces_live.rs"]
mod spaces_live;
