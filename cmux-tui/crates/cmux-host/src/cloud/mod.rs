//! The Cloud machine agent, a role of `cmux host run` (vm-image.md 6.3,
//! 11 step 2): bind with the driver's one-time token, then
//! `cloud.vm.status.report` and `cloud.vm.event.emit` for the life of the
//! machine (plans/cmux-next/cloud-client-contract.md 1.7,
//! cloud-automation.md 27). It replaces the interim Bun agent
//! (`images/cmux-vm/guest/vm-agent.ts`) with the same file contracts, wire
//! shapes and timing:
//!
//! - first report right after bind and after every agent start; changes
//!   at most once per 10 s (latest wins, every reason named); a heartbeat
//!   deadline 1 h after the last accepted report; failures back off from
//!   5 s to 10 min, `retry_after_ms` honored;
//! - activity from the daemon's `subscribe-activity` stream (sessions =
//!   attached clients + live agents) plus acpmux's sessions at work
//!   (`acp_activity` socket lines, held 90 s unless renewed), `activity`
//!   advertised only while the stream is live and `activity-turns` with it
//!   only while acpmux's lines arrive;
//! - workload: every 30 s a probe of the machine's processes using CPU,
//!   listening sockets and timers that are not the system's ([`workload`]),
//!   reported as `activity.workload` with `activity-workload` while it reads;
//!   the Cloud reads a machine as idle only when it counts none;
//! - resume: the supervisor's `Resumed` event (clock-set wake, id
//!   confirmed) sends one report named `resume`.
//!
//! Modules: [`wire`] (contracts, pure), [`workload`] (the workload probe), [`sender`] (the two senders, sans
//! I/O), [`session`] (inputs to requests, sans I/O), [`client`] (bind and
//! auth over the [`client::Http`] and [`client::Store`] traits), [`github`]
//! (GitHub tokens for the machine's git and `gh` over the agent socket),
//! [`github_repos`] (repository discovery through cmux-api, as the machine),
//! [`github_status`] (the person's connected GitHub account, no token),
//! [`carrier_ticket`] (the session host's relay Register ticket),
//! `carrier_server` (the thread and socket that answer it off the poll loop),
//! [`handoff`] (hand-off reports for the machine's agent sessions, over the
//! same socket), [`mcp_call`] (cmux Cloud's hosted MCP server for the machine's agent
//! sessions, the bearer kept here), `github_minter` (the thread that answers both off the poll
//! loop), [`auto_session`] (Auto mode's store for the machine's daemon: one line per store
//! route) and `auto_session_server` (its own socket and threads),
//! [`additions`] (a person's image additions list, sent at idle only under their usage-sharing
//! choice), `additions_thread` (its listing and send, off the poll loop),
//! [`page_cache`] (the sync and clean page-cache drop the platform runs before a pause),
//! [`page_in`] (the harness executables read back in right after a resume),
//! [`vault`] (the cmux vault's machine side: values devices sealed to this machine, into
//! `machine-secrets.env`), `vault_file` (its files) and `vault_thread` (its pull),
//! `role` (the Linux worker), [`trajectory`] (ACP chats kept in cmux
//! Cloud and restored into a replacement machine, #25584),
//! and `trajectory_thread` (its thread). A person's Claude or Codex login is
//! never sent to a cmux server: it stays in the harness's own files on the
//! machine, and their next machine gets it from their own machine's snapshot.

pub mod additions;
#[cfg(all(test, target_os = "linux"))]
mod additions_tests;
#[cfg(target_os = "linux")]
pub mod additions_thread;
#[cfg(unix)]
pub mod agent_home_pull;
#[cfg(all(test, unix))]
mod agent_home_pull_tests;
pub mod agent_risk;
pub mod agent_scope;
#[cfg(target_os = "linux")]
mod agent_socket;
pub mod apps_call;
#[cfg(all(test, unix))]
mod apps_call_tests;
#[cfg(unix)]
pub mod apps_spawn;
#[cfg(all(test, unix))]
mod apps_spawn_tests;
pub mod auto_session;
#[cfg(unix)]
pub mod auto_session_server;
#[cfg(all(test, unix))]
mod auto_session_tests;
#[cfg(target_os = "linux")]
mod bootstrap_role;
#[cfg(unix)]
pub mod carrier_keyset;
#[cfg(unix)]
pub mod carrier_server;
pub mod carrier_ticket;
pub mod client;
pub mod clone_mark;
pub mod daemon_noise_key;
pub mod gateway_token;
pub mod github;
#[cfg(unix)]
pub mod github_minter;
pub mod github_repos;
pub mod github_status;
pub mod handoff;
#[cfg(unix)]
pub mod hostname;
pub mod hotplug;
#[cfg(test)]
mod hotplug_tests;
pub mod keep_warm;
pub mod machine_preview;
pub mod machine_request;
pub mod machine_resize;
pub mod machine_self;
pub mod mcp_call;
#[cfg(all(test, unix))]
mod mcp_call_tests;
pub mod page_cache;
pub mod page_in;
#[cfg(all(test, unix))]
mod page_in_tests;
pub mod pausing_mark;
#[cfg(test)]
mod pausing_mark_tests;
#[cfg(target_os = "linux")]
mod poster_http;
pub mod pressure;
#[cfg(test)]
mod pressure_tests;
pub mod preview;
pub mod resume_prefetch;
#[cfg(target_os = "linux")]
pub mod role;
pub mod sender;
pub mod session;
pub mod trajectory;
#[cfg(unix)]
pub mod trajectory_thread;
pub mod vault;
#[cfg(unix)]
pub mod vault_file;
#[cfg(target_os = "linux")]
pub mod vault_thread;
pub mod wake_echo;
#[cfg(test)]
mod wake_echo_tests;
pub mod wake_sockets;
#[cfg(test)]
mod wake_sockets_tests;
pub mod wire;
#[cfg(test)]
mod wire_origin_tests;
pub mod workload;

#[cfg(all(test, unix))]
mod github_tests;
#[cfg(all(test, unix))]
mod handoff_tests;
#[cfg(test)]
mod tests;
#[cfg(test)]
mod trajectory_tests;

#[cfg(test)]
mod github_repos_tests;
#[cfg(test)]
mod github_status_tests;
#[cfg(test)]
mod preview_tests;
