#![cfg(unix)]

use crate::transport::{BoxFuture, FrameTransport, NetError, PeerIdentity};
use cmuxd_proto::{
    BINARY_HEADER_BYTES, StreamFrame, decode_binary_json, encode_binary_json, parse_binary_header,
};
use std::fs;
use std::io;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};

/// Local Unix domain socket server with `0600` permissions and active stale-socket probing.
pub struct UnixSocketServer {
    path: PathBuf,
    listener: UnixListener,
    bound_identity: Option<(u64, u64)>,
}

impl UnixSocketServer {
    /// Bind a Unix domain socket at `path`.
    ///
    /// If `path` already exists, actively probes whether a live listener answers before
    /// unlinking so an existing running daemon is never clobbered.
    pub fn bind(path: impl AsRef<Path>) -> Result<Self, NetError> {
        let path = path.as_ref().to_path_buf();
        if let Some(parent) = path.parent()
            && !parent.as_os_str().is_empty()
            && !parent.exists()
        {
            fs::create_dir_all(parent)?;
            let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
        }

        if path.exists() {
            match std::os::unix::net::UnixStream::connect(&path) {
                Ok(_live) => {
                    return Err(NetError::SocketInUse(path.display().to_string()));
                }
                Err(_) => {
                    fs::remove_file(&path)?;
                }
            }
        }

        let listener = UnixListener::bind(&path)?;
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;
        let bound_identity = fs::symlink_metadata(&path).ok().map(|m| (m.dev(), m.ino()));
        Ok(Self {
            path,
            listener,
            bound_identity,
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Accept a raw `UnixStream` (used by `cmuxd` to support NDJSON CLI & Swift clients).
    pub async fn accept_raw(&self) -> io::Result<UnixStream> {
        let (stream, _) = self.listener.accept().await?;
        Ok(stream)
    }

    /// Accept a `CMX2`-framed `UnixFrameTransport`.
    pub async fn accept_framed(&self) -> io::Result<UnixFrameTransport> {
        let stream = self.accept_raw().await?;
        Ok(UnixFrameTransport::new(
            stream,
            self.path.display().to_string(),
        ))
    }
}

impl Drop for UnixSocketServer {
    fn drop(&mut self) {
        if let Some((dev, ino)) = self.bound_identity
            && let Ok(meta) = fs::symlink_metadata(&self.path)
            && (meta.dev() != dev || meta.ino() != ino)
        {
            return;
        }
        let _ = fs::remove_file(&self.path);
    }
}

/// Binary-framed `FrameTransport` over a local Unix domain socket.
pub struct UnixFrameTransport {
    stream: UnixStream,
    socket_path: String,
}

impl UnixFrameTransport {
    pub fn new(stream: UnixStream, socket_path: String) -> Self {
        Self {
            stream,
            socket_path,
        }
    }

    pub async fn connect(path: impl AsRef<Path>) -> Result<Self, NetError> {
        let path_ref = path.as_ref();
        let stream = UnixStream::connect(path_ref).await?;
        Ok(Self::new(stream, path_ref.display().to_string()))
    }
}

impl FrameTransport for UnixFrameTransport {
    fn send_frame<'a>(&'a mut self, frame: &'a StreamFrame) -> BoxFuture<'a, Result<(), NetError>> {
        Box::pin(async move {
            let encoded = encode_binary_json(frame).map_err(|e| NetError::Codec(e.to_string()))?;
            self.stream.write_all(&encoded).await?;
            self.stream.flush().await?;
            Ok(())
        })
    }

    fn recv_frame(&mut self) -> BoxFuture<'_, Result<Option<StreamFrame>, NetError>> {
        Box::pin(async move {
            let mut header = [0u8; BINARY_HEADER_BYTES];
            match self.stream.read_exact(&mut header).await {
                Ok(_) => {}
                Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
                Err(e) => return Err(NetError::Io(e)),
            }
            let (_, payload_len, _) =
                parse_binary_header(&header).map_err(|e| NetError::Codec(e.to_string()))?;
            let mut full = vec![0u8; BINARY_HEADER_BYTES + payload_len];
            full[..BINARY_HEADER_BYTES].copy_from_slice(&header);
            self.stream
                .read_exact(&mut full[BINARY_HEADER_BYTES..])
                .await?;
            let frame = decode_binary_json(&full).map_err(|e| NetError::Codec(e.to_string()))?;
            Ok(Some(frame))
        })
    }

    fn peer_identity(&self) -> PeerIdentity {
        PeerIdentity::LocalUnix {
            socket_path: self.socket_path.clone(),
        }
    }

    fn close(&mut self) -> BoxFuture<'_, Result<(), NetError>> {
        Box::pin(async move {
            self.stream.shutdown().await?;
            Ok(())
        })
    }
}
