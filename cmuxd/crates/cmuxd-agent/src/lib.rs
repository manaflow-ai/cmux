//! `cmuxd-agent`: Unified ACP / Claude Code / Codex agent session engine.

pub mod acp;
pub mod adapter;
pub mod claude;
pub mod codex;
pub mod engine;
pub mod mock;

pub use acp::AcpStdioAdapter;
pub use adapter::{
    AgentAdapter, AgentEvent, AgentStartSpec, BoxFuture, TranscriptEntry, TurnControl,
};
pub use claude::ClaudeCodeAdapter;
pub use codex::CodexAdapter;
pub use engine::{AgentEngine, AgentSessionStatus, SessionPhase};
pub use mock::MockAgentAdapter;
