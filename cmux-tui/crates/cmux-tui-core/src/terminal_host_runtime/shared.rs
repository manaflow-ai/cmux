//! Platform-neutral parts of the terminal-host runtime (cx-ko2e): code that
//! the Unix host uses today and the Windows host will share. Nothing here
//! calls a Unix API; the OS edges stay in `mod unix` behind seams.

pub mod attachment;
pub mod clipboard_read;
pub mod codec;
pub mod control_responses;
pub mod exited_drain;
pub mod host_accept;
pub mod host_crash;
pub mod host_parser;
pub mod host_refusal;
pub mod host_serve;
pub mod host_shared;
pub mod host_start;
pub mod host_state;
pub mod metric_commits;
pub mod program_status_codec;
pub mod pty_replies;
pub mod record_mirror;
pub mod records;
pub mod renderer_grant;
pub mod unadoptable;

/// Stack for a host thread that only waits and does small, shallow work
/// (child wait, signal relay, record syncs, the record-root watch). Every
/// terminal runs its own host, so a thousand open tabs hold a thousand of
/// each; an explicit bound keeps their reservation small (goal
/// infinite-items-flat). The parser, PTY reader and client threads keep the
/// default stack: they run the terminal and its serialization.
pub const LIGHT_HOST_THREAD_STACK_BYTES: usize = 256 * 1024;
