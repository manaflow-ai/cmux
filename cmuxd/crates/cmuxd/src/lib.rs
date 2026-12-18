//! `cmuxd`: Unified v2 microkernel daemon library & server entrypoint.

pub mod acp_server;
pub mod cli_ensure;
pub mod compat_v12;
#[cfg(unix)]
pub(crate) mod detach_unix;
#[cfg(windows)]
pub(crate) mod detach_windows;
pub use cmuxd_net::dev_reaper;
pub mod handlers;
pub mod noise_server;
pub mod runtime;
pub mod server;

pub use handlers::build_router;
pub use noise_server::{BoundNoiseListener, NoiseServerConfig};
pub use runtime::{DaemonRuntime, process_rss_bytes};
pub use server::{DaemonConfig, DaemonServer, default_socket_path};
