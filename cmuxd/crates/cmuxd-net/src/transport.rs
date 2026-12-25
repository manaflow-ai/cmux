use cmuxd_proto::StreamFrame;
use std::fmt;
use std::future::Future;
use std::io;
use std::pin::Pin;

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Authenticated peer identity exposed by every `FrameTransport`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PeerIdentity {
    LocalUnix {
        socket_path: String,
    },
    LocalPipe {
        pipe_name: String,
    },
    NoisePeer {
        fingerprint: String,
        label: Option<String>,
    },
}

/// Transport-level error covering local IPC, Noise handshakes, auth, and framing.
#[derive(Debug)]
pub enum NetError {
    Io(io::Error),
    Handshake(String),
    UntrustedPeer { fingerprint: String },
    Codec(String),
    SocketInUse(String),
}

impl fmt::Display for NetError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "io error: {e}"),
            Self::Handshake(m) => write!(f, "noise handshake error: {m}"),
            Self::UntrustedPeer { fingerprint } => {
                write!(f, "untrusted remote static key fingerprint: {fingerprint}")
            }
            Self::Codec(m) => write!(f, "frame codec error: {m}"),
            Self::SocketInUse(p) => write!(f, "local endpoint already owned by live daemon: {p}"),
        }
    }
}

impl std::error::Error for NetError {}

impl From<io::Error> for NetError {
    fn from(value: io::Error) -> Self {
        Self::Io(value)
    }
}

/// Single 4-method unified transport trait implemented by local IPC and Noise XX links.
pub trait FrameTransport: Send {
    fn send_frame<'a>(&'a mut self, frame: &'a StreamFrame) -> BoxFuture<'a, Result<(), NetError>>;
    fn recv_frame(&mut self) -> BoxFuture<'_, Result<Option<StreamFrame>, NetError>>;
    fn peer_identity(&self) -> PeerIdentity;
    fn close(&mut self) -> BoxFuture<'_, Result<(), NetError>>;
}
