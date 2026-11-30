use std::ffi::OsString;
use std::io::{self, BufReader, Read, Write};
use std::net::Shutdown;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use cmux_tui_core::platform::transport;
use cmux_tui_core::server::PROTOCOL_VERSION;
use serde_json::Value;

const LOCAL_PROBE_TIMEOUT: Duration = Duration::from_secs(3);
const STREAM_IO_TIMEOUT: Duration = Duration::from_secs(10);

pub(super) trait ConnectionControl: Send + Sync {
    fn close(&self);
}

pub(super) struct DuplexConnection {
    pub reader: Box<dyn Read + Send>,
    pub writer: Box<dyn Write + Send>,
    pub control: Arc<dyn ConnectionControl>,
}

pub(super) trait CloudConnector: Send + Sync {
    fn connect(&self) -> io::Result<DuplexConnection>;
}

pub(super) trait LocalSessionConnector: Send + Sync {
    fn verify_protocol(&self) -> anyhow::Result<()>;
    fn open(&self) -> io::Result<DuplexConnection>;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct SshOptions {
    pub host: String,
    pub user: Option<String>,
    pub port: Option<u16>,
    pub identity_file: Option<PathBuf>,
}

pub(super) struct SshCloudConnector {
    options: SshOptions,
}

impl SshCloudConnector {
    pub(super) fn new(options: SshOptions) -> anyhow::Result<Self> {
        validate_ssh_component("host", &options.host)?;
        if let Some(user) = &options.user {
            validate_ssh_component("user", user)?;
        }
        if options.port == Some(0) {
            anyhow::bail!("machine-agent SSH port cannot be zero");
        }
        Ok(Self { options })
    }

    fn command_args(&self) -> Vec<OsString> {
        let mut args = vec![
            OsString::from("-T"),
            OsString::from("-o"),
            OsString::from("BatchMode=yes"),
            OsString::from("-o"),
            OsString::from("StrictHostKeyChecking=yes"),
            OsString::from("-o"),
            OsString::from("RequestTTY=no"),
            OsString::from("-o"),
            OsString::from("RemoteCommand=none"),
            // This link never becomes a ControlMaster, so turning forwarding
            // off can't reach an interactive session to the same host.
            OsString::from("-o"),
            OsString::from("ControlMaster=no"),
            OsString::from("-o"),
            OsString::from("ClearAllForwardings=yes"),
            OsString::from("-o"),
            OsString::from("ForwardAgent=no"),
            OsString::from("-o"),
            OsString::from("ForwardX11=no"),
            OsString::from("-o"),
            OsString::from("ServerAliveInterval=15"),
            OsString::from("-o"),
            OsString::from("ServerAliveCountMax=3"),
        ];
        if let Some(port) = self.options.port {
            args.push(OsString::from("-p"));
            args.push(OsString::from(port.to_string()));
        }
        if let Some(identity) = &self.options.identity_file {
            args.push(OsString::from("-i"));
            args.push(identity.as_os_str().to_owned());
            args.push(OsString::from("-o"));
            args.push(OsString::from("IdentitiesOnly=yes"));
        }
        let destination = self.options.user.as_ref().map_or_else(
            || self.options.host.clone(),
            |user| format!("{user}@{}", self.options.host),
        );
        args.push(OsString::from("--"));
        args.push(OsString::from(destination));
        // This is the complete and immutable server exec contract. User input
        // never contributes a remote command token.
        args.extend(["cmux", "machine", "register"].map(OsString::from));
        args
    }
}

impl CloudConnector for SshCloudConnector {
    fn connect(&self) -> io::Result<DuplexConnection> {
        let mut child = Command::new("ssh")
            .args(self.command_args())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()?;
        let writer =
            child.stdin.take().ok_or_else(|| io::Error::other("OpenSSH did not expose stdin"))?;
        let reader =
            child.stdout.take().ok_or_else(|| io::Error::other("OpenSSH did not expose stdout"))?;
        let control: Arc<dyn ConnectionControl> =
            Arc::new(ChildConnectionControl { child: Mutex::new(Some(child)) });
        Ok(DuplexConnection { reader: Box::new(reader), writer: Box::new(writer), control })
    }
}

fn validate_ssh_component(label: &str, value: &str) -> anyhow::Result<()> {
    if value.is_empty()
        || value.starts_with('-')
        || value.chars().any(|character| character.is_control() || character.is_whitespace())
    {
        anyhow::bail!("invalid machine-agent SSH {label}");
    }
    Ok(())
}

struct ChildConnectionControl {
    child: Mutex<Option<Child>>,
}

impl ConnectionControl for ChildConnectionControl {
    fn close(&self) {
        let Ok(mut child) = self.child.lock() else { return };
        if let Some(mut child) = child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

impl Drop for ChildConnectionControl {
    fn drop(&mut self) {
        self.close();
    }
}

pub(super) struct SocketSessionConnector {
    socket: PathBuf,
    socket_is_derived: bool,
}

impl SocketSessionConnector {
    pub(super) fn new(socket: PathBuf, socket_is_derived: bool) -> Self {
        Self { socket, socket_is_derived }
    }

    fn connect(&self) -> io::Result<Box<dyn transport::Stream>> {
        cmux_tui_core::server::connect_session_socket(&self.socket, self.socket_is_derived)
    }
}

/// The oldest cmux session protocol a machine agent still drives. Raising it is its own PR.
pub(crate) const OLDEST_SESSION_PROTOCOL: u64 = 12;

/// The protocol window, as the app's handshake (`cmux-daemon-conn-core` `protocol_verdict`) and
/// hq `docs/rfd/drafts/compat-rules-capabilities.md` set it: a session from
/// [`OLDEST_SESSION_PROTOCOL`] up connects, and so does a newer one whose `min_protocol` still
/// serves this agent. Equality refused a session one protocol ahead or behind, so a guest image
/// and a daemon at different versions could not pair (Leo, 2026-11-29: "ok well we need to add
/// better gracefulness for all our various version changes").
pub(crate) fn session_protocol_verdict(
    protocol: u64,
    min_protocol: Option<u64>,
) -> anyhow::Result<()> {
    if protocol < OLDEST_SESSION_PROTOCOL {
        anyhow::bail!(
            "selected cmux session speaks protocol {protocol}, older than the oldest this machine agent drives ({OLDEST_SESSION_PROTOCOL}): update the session"
        );
    }
    if let Some(min) = min_protocol.filter(|&min| min > u64::from(PROTOCOL_VERSION)) {
        anyhow::bail!(
            "selected cmux session needs protocol {min} or newer, this machine agent speaks {PROTOCOL_VERSION}: update the machine agent"
        );
    }
    Ok(())
}

impl LocalSessionConnector for SocketSessionConnector {
    fn verify_protocol(&self) -> anyhow::Result<()> {
        let mut stream = self.connect().map_err(|error| {
            anyhow::anyhow!(
                "cannot connect machine agent to cmux session socket {}: {error}",
                self.socket.display()
            )
        })?;
        stream.set_read_timeout(Some(LOCAL_PROBE_TIMEOUT))?;
        stream.set_write_timeout(Some(LOCAL_PROBE_TIMEOUT))?;
        stream.write_all(b"{\"id\":1,\"cmd\":\"identify\"}\n")?;
        stream.flush()?;
        let mut reader = BufReader::new(stream);
        let response = read_bounded_json_line(&mut reader, 64 * 1024)?;
        let value: Value = serde_json::from_slice(&response)?;
        if value.get("ok").and_then(Value::as_bool) != Some(true) {
            anyhow::bail!("selected cmux session rejected the protocol probe");
        }
        let protocol = value
            .pointer("/data/protocol")
            .and_then(Value::as_u64)
            .ok_or_else(|| anyhow::anyhow!("selected cmux session omitted its protocol version"))?;
        session_protocol_verdict(
            protocol,
            value.pointer("/data/min_protocol").and_then(Value::as_u64),
        )
    }

    fn open(&self) -> io::Result<DuplexConnection> {
        let writer = self.connect()?;
        writer.set_write_timeout(Some(STREAM_IO_TIMEOUT))?;
        let reader = writer.try_clone_box()?;
        reader.set_read_timeout(None)?;
        let control_stream = writer.try_clone_box()?;
        let control: Arc<dyn ConnectionControl> =
            Arc::new(StreamConnectionControl { stream: Mutex::new(Some(control_stream)) });
        Ok(DuplexConnection { reader: Box::new(reader), writer: Box::new(writer), control })
    }
}

struct StreamConnectionControl {
    stream: Mutex<Option<Box<dyn transport::Stream>>>,
}

impl ConnectionControl for StreamConnectionControl {
    fn close(&self) {
        let Ok(mut stream) = self.stream.lock() else { return };
        if let Some(stream) = stream.take() {
            let _ = stream.shutdown(Shutdown::Both);
        }
    }
}

impl Drop for StreamConnectionControl {
    fn drop(&mut self) {
        self.close();
    }
}

fn read_bounded_json_line<R: io::BufRead>(reader: &mut R, limit: usize) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    loop {
        let available = reader.fill_buf()?;
        if available.is_empty() {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "cmux session disconnected"));
        }
        if let Some(newline) = available.iter().position(|byte| *byte == b'\n') {
            if bytes.len().saturating_add(newline) > limit {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "cmux response is too large",
                ));
            }
            bytes.extend_from_slice(&available[..newline]);
            reader.consume(newline + 1);
            return Ok(bytes);
        }
        if bytes.len().saturating_add(available.len()) > limit {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "cmux response is too large"));
        }
        let consumed = available.len();
        bytes.extend_from_slice(available);
        reader.consume(consumed);
    }
}

#[cfg(test)]
pub(super) fn duplex_from_unix_stream(
    stream: std::os::unix::net::UnixStream,
) -> io::Result<DuplexConnection> {
    let reader = stream.try_clone()?;
    let control_stream = stream.try_clone()?;
    let control: Arc<dyn ConnectionControl> =
        Arc::new(TestStreamControl { stream: Mutex::new(Some(control_stream)) });
    Ok(DuplexConnection { reader: Box::new(reader), writer: Box::new(stream), control })
}

#[cfg(test)]
struct TestStreamControl {
    stream: Mutex<Option<std::os::unix::net::UnixStream>>,
}

#[cfg(test)]
impl ConnectionControl for TestStreamControl {
    fn close(&self) {
        let Ok(mut stream) = self.stream.lock() else { return };
        if let Some(stream) = stream.take() {
            let _ = stream.shutdown(Shutdown::Both);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::ffi::OsStr;
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixListener;
    use std::path::Path;
    use std::thread;

    use super::*;

    #[test]
    fn ssh_exec_command_is_exact_and_user_input_only_selects_destination() {
        let connector = SshCloudConnector::new(SshOptions {
            host: "cmux.cloud".into(),
            user: Some("dev".into()),
            port: Some(2222),
            identity_file: Some(Path::new("/keys/cmux").into()),
        })
        .unwrap();
        let args = connector.command_args();
        assert_eq!(
            &args[args.len() - 5..],
            [
                OsStr::new("--"),
                OsStr::new("dev@cmux.cloud"),
                OsStr::new("cmux"),
                OsStr::new("machine"),
                OsStr::new("register"),
            ]
        );
        assert!(args.contains(&OsString::from("dev@cmux.cloud")));
        assert!(args.contains(&OsString::from("IdentitiesOnly=yes")));
        assert!(args.contains(&OsString::from("BatchMode=yes")));
        assert!(args.contains(&OsString::from("StrictHostKeyChecking=yes")));
        assert!(args.contains(&OsString::from("RemoteCommand=none")));
        assert!(args.contains(&OsString::from("ClearAllForwardings=yes")));
        assert!(args.contains(&OsString::from("ForwardAgent=no")));
        assert!(!args.iter().any(|argument| argument.to_string_lossy().contains("sh -c")));
        assert!(
            SshCloudConnector::new(SshOptions {
                host: "-oProxyCommand=bad".into(),
                user: None,
                port: None,
                identity_file: None,
            })
            .is_err()
        );
    }

    /// The registration link never becomes a ControlMaster, so turning its
    /// forwarding off cannot reach an interactive session.
    #[test]
    fn machine_agent_uses_hardened_ssh_argv() {
        let connector = SshCloudConnector::new(SshOptions {
            host: "cmux.cloud".into(),
            user: None,
            port: None,
            identity_file: None,
        })
        .unwrap();
        let args = connector.command_args();
        for option in
            ["ControlMaster=no", "ForwardAgent=no", "ForwardX11=no", "ClearAllForwardings=yes"]
        {
            let index = args
                .iter()
                .position(|argument| argument == option)
                .unwrap_or_else(|| panic!("missing -o {option}"));
            assert_eq!(args[index - 1], "-o");
        }
        let separator = args.iter().position(|argument| argument == "--").unwrap();
        assert_eq!(args[separator + 1], "cmux.cloud");
    }

    #[test]
    fn local_connector_accepts_any_session_protocol_in_the_window() {
        fn verify(version: u32, min: Option<u32>) -> anyhow::Result<()> {
            let path = std::env::temp_dir().join(format!(
                "cmux-machine-agent-probe-{}-{version}-{}.sock",
                std::process::id(),
                min.unwrap_or(0)
            ));
            let _ = std::fs::remove_file(&path);
            let listener = UnixListener::bind(&path).unwrap();
            let server = thread::spawn(move || {
                let (mut stream, _) = listener.accept().unwrap();
                let mut request = String::new();
                BufReader::new(stream.try_clone().unwrap()).read_line(&mut request).unwrap();
                assert_eq!(request, "{\"id\":1,\"cmd\":\"identify\"}\n");
                let min = min.map(|min| format!(",\"min_protocol\":{min}")).unwrap_or_default();
                writeln!(
                    stream,
                    "{{\"id\":1,\"ok\":true,\"data\":{{\"protocol\":{version}{min}}}}}"
                )
                .unwrap();
            });
            let result = SocketSessionConnector::new(path.clone(), false).verify_protocol();
            server.join().unwrap();
            std::fs::remove_file(path).unwrap();
            result
        }

        let oldest = u32::try_from(OLDEST_SESSION_PROTOCOL).unwrap();
        verify(PROTOCOL_VERSION, None).unwrap();
        verify(PROTOCOL_VERSION, Some(PROTOCOL_VERSION)).unwrap();
        // A newer session that still serves this agent connects.
        verify(PROTOCOL_VERSION + 1, Some(PROTOCOL_VERSION)).unwrap();
        verify(PROTOCOL_VERSION + 1, None).unwrap();
        // A session that needs a newer agent, or is older than the window, is refused.
        assert!(verify(PROTOCOL_VERSION + 1, Some(PROTOCOL_VERSION + 1)).is_err());
        assert!(verify(oldest - 1, None).is_err());
    }
}
