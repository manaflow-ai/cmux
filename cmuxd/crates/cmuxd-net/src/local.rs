use std::io;
use std::path::Path;

#[cfg(unix)]
pub type LocalServer = crate::unix::UnixSocketServer;
#[cfg(unix)]
pub type LocalFrameTransport = crate::unix::UnixFrameTransport;
#[cfg(unix)]
pub type LocalStream = tokio::net::UnixStream;

#[cfg(windows)]
pub type LocalServer = crate::windows_pipe::WindowsPipeServer;
#[cfg(windows)]
pub type LocalFrameTransport = crate::windows_pipe::WindowsPipeTransport;
#[cfg(windows)]
pub type LocalStream = crate::windows_pipe::WindowsLocalStream;

/// Connect to a local `cmuxd` daemon over the OS-native IPC channel
/// (Unix domain socket on Linux/macOS; Named Pipe on Windows).
pub async fn connect_local_raw(endpoint: impl AsRef<Path>) -> io::Result<LocalStream> {
    #[cfg(unix)]
    {
        tokio::net::UnixStream::connect(endpoint).await
    }
    #[cfg(windows)]
    {
        crate::windows_pipe::connect_pipe_raw(endpoint).await
    }
}
