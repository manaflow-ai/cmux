//! Platform-neutral parts of the terminal-host runtime (cx-ko2e): code that
//! the Unix host uses today and the Windows host will share. Nothing here
//! calls a Unix API; the OS edges stay in `mod unix` behind seams.

pub(crate) mod attachment;
pub(crate) mod clipboard_read;
pub(crate) mod codec;
pub(crate) mod control_responses;
pub(crate) mod exited_drain;
pub(crate) mod host_accept;
pub(crate) mod host_crash;
pub(crate) mod host_parser;
pub(crate) mod host_refusal;
pub(crate) mod host_serve;
pub(crate) mod host_shared;
pub(crate) mod host_start;
pub(crate) mod host_state;
pub(crate) mod metric_commits;
pub(crate) mod program_status_codec;
pub(crate) use cmux_tui_runtime::terminal_host_shared::pty_replies;
pub(crate) mod record_mirror;
pub(crate) mod records;
pub(crate) mod renderer_grant;
pub(crate) mod unadoptable;

/// Stack for a host thread that only waits and does small, shallow work
/// (child wait, signal relay, record syncs, the record-root watch). Every
/// terminal runs its own host, so a thousand open tabs hold a thousand of
/// each; an explicit bound keeps their reservation small (goal
/// infinite-items-flat). The parser, PTY reader and client threads keep the
/// default stack: they run the terminal and its serialization.
pub(crate) const LIGHT_HOST_THREAD_STACK_BYTES: usize = 256 * 1024;
