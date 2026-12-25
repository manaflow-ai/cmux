//! `cmuxd-agent`: Unified ACP / Claude Code / Codex persistent agent session engine.

pub mod acp;
pub mod acp_format;
mod acp_proto;
pub mod adapter;
pub mod claude;
mod claude_proto;
pub mod codex;
mod codex_proto;
pub mod engine;
pub mod mock;
mod sandbox;
#[cfg(unix)]
mod sandbox_unix;
#[cfg(windows)]
mod sandbox_windows;
pub mod store;
mod worker;

pub use acp::AcpStdioAdapter;
pub use acp_format::{
    discover_harnesses, format_chat_row, format_session_info, harness_name, parse_harness_kind,
    transcript_entry_to_notifications,
};
pub use adapter::{
    AgentAdapter, AgentEvent, AgentSessionDriver, AgentStartSpec, BoxFuture, McpServerSpec,
    TranscriptEntry, TurnControl,
};
pub use claude::ClaudeCodeAdapter;
pub use codex::CodexAdapter;
pub use engine::{AgentEngine, AgentSessionStatus, SessionPhase};
pub use mock::MockAgentAdapter;
pub use store::{AgentSessionRecord, AgentStore, ChatSearchHit};
