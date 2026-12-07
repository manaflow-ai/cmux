//! `cmuxd-net`: Cross-platform local IPC (Unix 0600 socket / Windows Named Pipe)
//! + Noise XX encrypted remote link + `EventSeq` reconnect resume.

pub mod dev_reaper;
pub mod keys;
pub mod local;
pub mod noise;
pub mod paths;
pub mod process_mem;
pub mod resume;
pub mod transport;
#[cfg(unix)]
pub mod unix;
#[cfg(windows)]
pub mod windows_pipe;
pub mod ws;

pub use keys::{NOISE_PATTERN, PeerAuthStore, StaticKeypair, key_fingerprint};
pub use local::{LocalFrameTransport, LocalServer, LocalStream, connect_local_raw};
pub use noise::NoiseTransport;
pub use paths::{
    EnsureLockGuard, acquire_ensure_lock, create_startup_log_file, default_local_endpoint,
    default_state_dir, resolve_state_dir, sanitize_component, session_socket_path,
};
pub use process_mem::process_rss_bytes;
pub use resume::{ResumeCursor, handle_resume_subscribe, send_resume_subscribe};
pub use transport::{BoxFuture, FrameTransport, NetError, PeerIdentity};
#[cfg(unix)]
pub use unix::{UnixFrameTransport, UnixSocketServer};
#[cfg(windows)]
pub use windows_pipe::{WindowsLocalStream, WindowsPipeServer, WindowsPipeTransport};
pub use ws::WsStream;
