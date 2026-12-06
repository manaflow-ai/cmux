#![cfg(windows)]

use crate::transport::{BoxFuture, FrameTransport, NetError, PeerIdentity};
use cmuxd_proto::{
    BINARY_HEADER_BYTES, StreamFrame, decode_binary_json, encode_binary_json, parse_binary_header,
};
use std::io;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::task::{Context, Poll};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio::net::windows::named_pipe::{
    ClientOptions, NamedPipeClient, NamedPipeServer, ServerOptions,
};
use tokio::sync::Mutex;

/// Unified async stream over a Windows Named Pipe (client or accepted server end).
pub enum WindowsLocalStream {
    Server(NamedPipeServer),
    Client(NamedPipeClient),
}

impl AsyncRead for WindowsLocalStream {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Self::Server(s) => Pin::new(s).poll_read(cx, buf),
            Self::Client(c) => Pin::new(c).poll_read(cx, buf),
        }
    }
}

impl AsyncWrite for WindowsLocalStream {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        match self.get_mut() {
            Self::Server(s) => Pin::new(s).poll_write(cx, buf),
            Self::Client(c) => Pin::new(c).poll_write(cx, buf),
        }
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Self::Server(s) => Pin::new(s).poll_flush(cx),
            Self::Client(c) => Pin::new(c).poll_flush(cx),
        }
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Self::Server(s) => Pin::new(s).poll_shutdown(cx),
            Self::Client(c) => Pin::new(c).poll_shutdown(cx),
        }
    }
}

/// Normalize a local endpoint path into a valid Windows named pipe path (`\\.\pipe\...`).
pub fn normalize_pipe_path(path: &Path) -> String {
    let raw = path.to_string_lossy();
    if raw.starts_with(r"\\.\pipe\") || raw.starts_with("//./pipe/") {
        raw.into_owned()
    } else {
        let leaf = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("cmuxd-v2");
        format!(r"\\.\pipe\{leaf}")
    }
}

/// Local Windows Named Pipe server matching `UnixSocketServer`'s exact interface.
pub struct WindowsPipeServer {
    path: PathBuf,
    pipe_name: String,
    next_instance: Mutex<NamedPipeServer>,
}

impl WindowsPipeServer {
    /// Bind the first named-pipe instance with `first_pipe_instance(true)` so a live daemon
    /// already owning the pipe is never clobbered.
    pub fn bind(path: impl AsRef<Path>) -> Result<Self, NetError> {
        let pipe_name = normalize_pipe_path(path.as_ref());
        let first = ServerOptions::new()
            .first_pipe_instance(true)
            .reject_remote_clients(true)
            .create(&pipe_name)
            .map_err(|e| {
                if e.kind() == io::ErrorKind::PermissionDenied
                    || e.kind() == io::ErrorKind::AddrInUse
                {
                    NetError::SocketInUse(pipe_name.clone())
                } else {
                    NetError::Io(e)
                }
            })?;
        Ok(Self {
            path: PathBuf::from(&pipe_name),
            pipe_name,
            next_instance: Mutex::new(first),
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Accept the next local client connection and immediately arm a replacement pipe instance.
    pub async fn accept_raw(&self) -> io::Result<WindowsLocalStream> {
        let mut guard = self.next_instance.lock().await;
        guard.connect().await?;
        let replacement = ServerOptions::new()
            .reject_remote_clients(true)
            .create(&self.pipe_name)?;
        let connected = std::mem::replace(&mut *guard, replacement);
        Ok(WindowsLocalStream::Server(connected))
    }

    pub async fn accept_framed(&self) -> io::Result<WindowsPipeTransport> {
        let stream = self.accept_raw().await?;
        Ok(WindowsPipeTransport::new(stream, self.pipe_name.clone()))
    }
}

/// Connect to a local Windows Named Pipe daemon endpoint.
pub async fn connect_pipe_raw(path: impl AsRef<Path>) -> io::Result<WindowsLocalStream> {
    let pipe_name = normalize_pipe_path(path.as_ref());
    let client = ClientOptions::new().open(&pipe_name)?;
    Ok(WindowsLocalStream::Client(client))
}

/// Binary-framed `FrameTransport` over a Windows Named Pipe.
pub struct WindowsPipeTransport {
    stream: WindowsLocalStream,
    pipe_name: String,
}

impl WindowsPipeTransport {
    pub fn new(stream: WindowsLocalStream, pipe_name: String) -> Self {
        Self { stream, pipe_name }
    }

    pub async fn connect(path: impl AsRef<Path>) -> Result<Self, NetError> {
        let pipe_name = normalize_pipe_path(path.as_ref());
        let stream = connect_pipe_raw(&pipe_name).await?;
        Ok(Self::new(stream, pipe_name))
    }
}

impl FrameTransport for WindowsPipeTransport {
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
        PeerIdentity::LocalPipe {
            pipe_name: self.pipe_name.clone(),
        }
    }

    fn close(&mut self) -> BoxFuture<'_, Result<(), NetError>> {
        Box::pin(async move {
            self.stream.shutdown().await?;
            Ok(())
        })
    }
}
