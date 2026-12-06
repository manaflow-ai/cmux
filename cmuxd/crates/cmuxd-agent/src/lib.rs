//! `cmuxd-agent`: Unified ACP / Claude Code / Codex persistent agent session engine.

pub mod acp;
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
pub use adapter::{
    AgentAdapter, AgentEvent, AgentSessionDriver, AgentStartSpec, BoxFuture, McpServerSpec,
    TranscriptEntry, TurnControl,
};
pub use claude::ClaudeCodeAdapter;
pub use codex::CodexAdapter;
pub use engine::{AgentEngine, AgentSessionStatus, SessionPhase};
pub use mock::MockAgentAdapter;
pub use store::{AgentSessionRecord, AgentStore, ChatSearchHit};
