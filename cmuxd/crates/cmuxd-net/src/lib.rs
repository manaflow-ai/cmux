//! `cmuxd-net`: Unified Unix domain socket (0600) + Noise XX encrypted transport & resume.

pub mod keys;
pub mod noise;
pub mod resume;
pub mod transport;
pub mod unix;

pub use keys::{NOISE_PATTERN, PeerAuthStore, StaticKeypair, key_fingerprint};
pub use noise::NoiseTransport;
pub use resume::{ResumeCursor, handle_resume_subscribe, send_resume_subscribe};
pub use transport::{BoxFuture, FrameTransport, NetError, PeerIdentity};
pub use unix::{UnixFrameTransport, UnixSocketServer};
