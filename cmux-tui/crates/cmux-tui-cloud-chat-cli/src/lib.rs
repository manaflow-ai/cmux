//! Cloud chat start (`cmux cloud start-chat`), chat routing (`cmux chat`),
//! `cmux chat cd`, `cmux chat send`, `cmux vm new --wait`, and `cmux vm`
//! cleanup CLIs extracted from `cmux-tui` so they compile in parallel ahead
//! of the monolith with zero `ghostty-vt` / Zig, `cmux-tui-core`, or `acpmux`
//! dependency.

pub mod chat_cd;
pub mod chat_send;
pub mod chat_start;
pub mod cloud_start_chat;
pub mod host;
pub mod last_chat;
pub mod vm_cleanup;
pub mod vm_ready;
pub mod vm_words;

#[cfg(test)]
pub(crate) mod test_exec;

pub use host::{
    AuthRoute, ChatReadCommand, ExecAnswer, GlobalArgs, HostHooks, OutputMode, StartMarks,
    TurnBegin, TurnOutcome, UsageError, install_host,
};
