use std::fmt;
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex as StdMutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::process::{Child, ChildStderr, ChildStdin, ChildStdout, Command};
use tokio::sync::{Mutex, OwnedSemaphorePermit, watch};

use crate::link::{FrameLink, LinkError};
use crate::observability::{TransportPathKind, TransportPathSnapshot, TransportSnapshot};
use crate::provider::{
    CarrierEvidence, ConnectRequest, LengthDelimitedLink, LinkGroup, LinkRequest,
    ProviderCapabilities, ProviderError, ROUTING_SSH_PROBE_INSTALLED, ROUTING_SSH_PROBE_LINK,
    SupportedClientAuthModes, TransportProvider, sanitized_route,
};
use crate::ssh_args::{background_ssh_arguments, caller_connect_timeout, jump_flag_as_option};
use crate::ssh_bootstrap::{BootstrapError, InstalledRule, RemoteProbe, posix_shell_command};
use crate::ssh_control::{MasterProof, SshConnectionShare, SshTarget, own_connection_arguments};

const SSH_GRACEFUL_CLOSE_TIMEOUT: Duration = Duration::from_secs(2);
/// ssh's ConnectTimeout for a redial (any open after the first). Short, so a
/// redial sent into a dead network gives up within a few seconds and the next
/// one starts on the network that came back, instead of waiting out TCP's SYN
/// backoff (the probe's 10 s drops: about 1.8 s of that per reconnect, with
/// the caller's 15 s). The redialer's budget, not ssh, decides how often.
/// acpmux's peer redial uses the same 3 s (`SSH_CONNECT_SECS`).
const SSH_REDIAL_CONNECT_SECS: u64 = 3;
/// What ssh says when the host answered TCP but not with its banner in time:
/// a slow host, not a dead network. Later redials keep the caller's timeout.
const SSH_BANNER_TIMEOUT: &str = "timed out during banner exchange";
/// How much of a captured ssh's stderr a link keeps: its last bytes.
const STDERR_TAIL_BYTES: usize = 2048;
/// How long a link that ended waits for ssh's last stderr words.
const STDERR_SETTLE: Duration = Duration::from_millis(250);
/// What a link's error says before a captured stderr tail, which follows
/// in double quotes (the tail holds none): `ssh stderr: "<tail>"`.
pub const SSH_STDERR_MARK: &str = "ssh stderr: ";
/// The longest `remote-probe --json` line a folded probe reads before the link's frames.
const FOLDED_PROBE_MAX_BYTES: usize = 64 * 1024;

/// `remote-probe` capability: `remote-link --mux-socket` attaches to that
/// daemon socket. A remote without it (protocol 5 before 2026-10-10) ignores
/// the flag and attaches to its default session daemon (cx-z3zh).
pub const REMOTE_LINK_MUX_SOCKET_CAPABILITY: &str = "remote-link-mux-socket";

/// `remote-probe` capability: `remote-link` refuses any flag it does not
/// know, so a client that passes a newer flag fails loudly, never silently.
pub const REMOTE_LINK_STRICT_FLAGS_CAPABILITY: &str = "remote-link-strict-flags";

#[derive(Debug, Clone)]
pub struct SshProviderConfig {
    pub ssh_binary: String,
    pub remote_binary: String,
    pub remote_session: String,
    pub remote_state_dir: Option<String>,
    /// An existing daemon socket on the host that `remote-link` attaches to
    /// (`--mux-socket`) instead of the session's own derived one; it never
    /// starts a daemon there (a paired server's Chief brain owns it).
    pub remote_mux_socket: Option<String>,
    pub extra_args: Vec<String>,
    pub maximum_frame_bytes: usize,
    /// Coding-agent providers whose hooks `remote-link` installs on the host
    /// before it attaches (`cmux-tui agent hook install <provider>...`).
    pub agent_hooks: Vec<String>,
    /// Capture each `ssh` run's stderr instead of passing it to this
    /// process's: for a caller whose own stderr is a machine-read contract
    /// (the Cloud carrier). The link keeps its last [`STDERR_TAIL_BYTES`],
    /// as one line, and an ended link's error carries it after
    /// [`SSH_STDERR_MARK`]. Off, ssh speaks to the person directly.
    pub capture_stderr: bool,
    /// One authenticated connection per host, shared by the bootstrap and
    /// every carrier link of this connect (issue 38157). Off by default.
    pub connection_share: SshConnectionShare,
}

impl Default for SshProviderConfig {
    fn default() -> Self {
        Self {
            ssh_binary: "ssh".into(),
            remote_binary: "~/.local/bin/cmux-tui".into(),
            remote_session: "main".into(),
            remote_state_dir: None,
            remote_mux_socket: None,
            extra_args: Vec::new(),
            maximum_frame_bytes: 65_535,
            agent_hooks: Vec::new(),
            capture_stderr: false,
            connection_share: SshConnectionShare::disabled(),
        }
    }
}

impl SshProviderConfig {
    /// The `remote-probe` capabilities the remote must advertise before
    /// `remote-link` runs there with this configuration. A remote without
    /// one is older than this client: the bootstrap refuses it with
    /// `remote-protocol-older` instead of a link that drops the flag.
    ///
    /// Rule: a new `remote-link` flag whose absence changes what the link
    /// reaches adds its capability here and in `remote_link_command`, in the
    /// same change, and the remote advertises it in `remote-probe`.
    pub fn required_remote_capabilities(&self) -> Vec<String> {
        let mut required = Vec::new();
        if self.remote_mux_socket.is_some() {
            required.push(REMOTE_LINK_MUX_SOCKET_CAPABILITY.to_owned());
        }
        required
    }
}

#[derive(Debug, Clone)]
pub struct SshProvider {
    config: SshProviderConfig,
}

impl SshProvider {
    pub fn new(config: SshProviderConfig) -> Result<Self, ProviderError> {
        validate_remote_word(&config.remote_binary)?;
        validate_remote_word(&config.remote_session)?;
        if let Some(state_dir) = &config.remote_state_dir {
            validate_remote_word(state_dir)?;
        }
        if let Some(socket) = &config.remote_mux_socket {
            validate_remote_word(socket)?;
        }
        for provider in &config.agent_hooks {
            validate_agent_hook_provider(provider)?;
        }
        Ok(Self { config })
    }
}

#[async_trait]
impl TransportProvider for SshProvider {
    fn name(&self) -> &'static str {
        "ssh"
    }

    fn schemes(&self) -> &'static [&'static str] {
        &["ssh"]
    }

    fn supported_client_auth(&self) -> SupportedClientAuthModes {
        SupportedClientAuthModes::DeviceOrCarrier
    }

    async fn connect(&self, request: ConnectRequest) -> Result<Arc<dyn LinkGroup>, ProviderError> {
        if request.endpoint.password().is_some() {
            return Err(ProviderError::Configuration(
                "passwords are not allowed in SSH URLs; use SSH authentication".into(),
            ));
        }
        if !matches!(request.endpoint.path(), "" | "/")
            || request.endpoint.query().is_some()
            || request.endpoint.fragment().is_some()
        {
            return Err(ProviderError::Configuration(
                "SSH routes cannot contain a path, query, or fragment".into(),
            ));
        }
        let (destination, description) = ssh_destination(&request.endpoint)?;
        let probe = match request.routing.get(ROUTING_SSH_PROBE_INSTALLED) {
            Some(rule) => {
                Some(FoldedProbeRule::Installed(serde_json::from_str(rule).map_err(|error| {
                    ProviderError::Configuration(format!("folded probe rule: {error}"))
                })?))
            }
            None => request
                .routing
                .get(ROUTING_SSH_PROBE_LINK)
                .is_some_and(|value| value == "1")
                .then_some(FoldedProbeRule::Attachable),
        };
        Ok(Arc::new(SshLinkGroup {
            description: description.clone(),
            destination,
            port: request.endpoint.port(),
            config: self.config.clone(),
            evidence: CarrierEvidence::Ssh { destination: description },
            closed: AtomicBool::new(false),
            slow_banner: AtomicBool::new(false),
            last_stderr: StdMutex::new(None),
            answered: Arc::new(AtomicBool::new(false)),
            probe,
            wants_bootstrap: AtomicBool::new(false),
        }))
    }
}

fn ssh_destination(endpoint: &url::Url) -> Result<(String, String), ProviderError> {
    let host = match endpoint
        .host()
        .ok_or_else(|| ProviderError::Configuration("SSH endpoint is missing a host".into()))?
    {
        url::Host::Domain(host) => host.to_string(),
        url::Host::Ipv4(host) => host.to_string(),
        url::Host::Ipv6(host) => host.to_string(),
    };
    let username = endpoint.username();
    if !username.is_empty()
        && !username.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"_.+-".contains(&byte))
    {
        return Err(ProviderError::Configuration("SSH username is not shell-safe".into()));
    }
    if username.is_empty() && host.starts_with('-') {
        return Err(ProviderError::Configuration(
            "SSH host cannot start with '-' when no username is present".into(),
        ));
    }
    let destination = if username.is_empty() { host } else { format!("{username}@{host}") };
    if destination.starts_with('-') {
        return Err(ProviderError::Configuration(
            "SSH destination cannot begin with an option prefix".into(),
        ));
    }
    let description = sanitized_route(endpoint);
    Ok((destination, description))
}

struct SshLinkGroup {
    description: String,
    destination: String,
    port: Option<u16>,
    config: SshProviderConfig,
    evidence: CarrierEvidence,
    closed: AtomicBool,
    /// Set once an ssh run of this group timed out on the host's banner:
    /// redials then keep the caller's ConnectTimeout.
    slow_banner: AtomicBool,
    /// The newest run's generation and stderr, read by the next open for a
    /// banner timeout.
    last_stderr: StdMutex<Option<(u64, Arc<StderrTail>)>>,
    /// The connect asked for the probe folded into the link ([`ROUTING_SSH_PROBE_LINK`],
    /// [`ROUTING_SSH_PROBE_INSTALLED`]): the first open runs `remote-probe --json` and then
    /// `remote-link` in one remote exec, and the probe line is checked with this rule.
    probe: Option<FoldedProbeRule>,
    /// A first connect's folded probe refused its link ([`FoldedProbeRule::Installed`]).
    wants_bootstrap: AtomicBool,
    /// The newest link's run exited with the remote command's own status before it carried a
    /// frame ([`LinkGroup::answered_without_link`]).
    answered: Arc<AtomicBool>,
}

impl SshLinkGroup {
    /// Whether this open is a redial that must reach the host on a connection known to work now
    /// (`SshConnectionShare::shared_run`): any open after the first connect's generation 0,
    /// when no ssh of this process can prompt ([`SshConnectionShare::fresh_dials`]).
    ///
    /// A redial round dials groups beside one another and beside the link's own group
    /// (`ClientConnection::race_redial`), and the first whose handshake ends wins. Through the
    /// master they found they would all wait on one TCP connection: one the network dropped
    /// still looks alive until its keepalive gives up. So a redial opens a new master (the
    /// share's one dial for the host: it waits until the host's ssh port answers, then logs in
    /// once) unless the master it finds is known to reach the host now, and a relink after it
    /// rides that master: one ssh login for each recovery, not one for the redial and one for
    /// the relink.
    fn redials_through_a_new_master(&self, generation: u64, target: &SshTarget) -> bool {
        generation > 0 && self.config.connection_share.fresh_dials(target)
    }

    /// The ssh options this open adds before the caller's: a short
    /// ConnectTimeout on a redial (generation past the first connect's 0),
    /// unless the host was slow to send its banner or the caller already
    /// asked for a shorter one. OpenSSH keeps the first value it reads.
    async fn connect_timeout_args(&self, generation: u64) -> Vec<String> {
        if generation == 0 {
            return Vec::new();
        }
        let previous = self.last_stderr.lock().unwrap_or_else(PoisonError::into_inner).clone();
        if let Some((ran_for, tail)) = previous {
            // A run of an earlier generation has ended or is ending and may
            // still be writing why: its words are read once its stderr
            // closed or STDERR_SETTLE passed. Another lane of this generation
            // is live, so its stderr stays open: read what it said so far.
            if ran_for < generation {
                let _ = tail.settled().await;
            }
            if tail.said(SSH_BANNER_TIMEOUT) {
                self.slow_banner.store(true, Ordering::Release);
            }
        }
        if self.slow_banner.load(Ordering::Acquire)
            || caller_connect_timeout(&self.config.extra_args)
                .is_some_and(|seconds| seconds <= SSH_REDIAL_CONNECT_SECS)
        {
            return Vec::new();
        }
        vec!["-o".into(), format!("ConnectTimeout={SSH_REDIAL_CONNECT_SECS}")]
    }
}

#[async_trait]
impl LinkGroup for SshLinkGroup {
    fn description(&self) -> &str {
        &self.description
    }

    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities::MULTI_STREAM
    }

    fn evidence(&self) -> &CarrierEvidence {
        &self.evidence
    }

    async fn transport_snapshot(&self) -> TransportSnapshot {
        TransportSnapshot {
            provider: "ssh".into(),
            route: self.description.clone(),
            selected_path: Some(TransportPathSnapshot {
                kind: TransportPathKind::Direct,
                remote: Some(self.description.clone()),
                rtt_micros: None,
                outer: None,
            }),
        }
    }

    async fn open(&self, request: LinkRequest) -> Result<Box<dyn FrameLink>, ProviderError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(ProviderError::Transport("SSH connection group is closed".into()));
        }
        // A first connect whose folded probe refused its link never opens another on this
        // group: a redial (no probe) would link to the binary the bootstrap did not take as
        // installed. Its caller bootstraps and connects on a new group.
        if self.wants_bootstrap.load(Ordering::Acquire) {
            return Err(ProviderError::Configuration(
                "the remote binary must be checked by the SSH bootstrap first".into(),
            ));
        }
        // With a shared connection the link is a client of its master (no
        // second authentication). Otherwise forwarding stays as configured
        // unless `extra_args` pin `ControlMaster=no`: this run can become the
        // shared master that interactive sessions reuse.
        // A redial's short ConnectTimeout goes to the shared master too when
        // this open has to start one: that master is the run that dials.
        let began = std::time::Instant::now();
        let connect_timeout = self.connect_timeout_args(request.generation).await;
        let target = SshTarget {
            ssh_binary: self.config.ssh_binary.clone(),
            destination: self.destination.clone(),
            port: self.port,
            extra_args: self.config.extra_args.clone(),
        };
        let redial = self.redials_through_a_new_master(request.generation, &target);
        let share = &self.config.connection_share;
        let run = share
            .shared_run(&target, &connect_timeout, redial.then_some(began))
            .await
            .map_err(|error| master_open_error(&error, request.generation))?;
        // A run with no master logs in on its own: it holds the host's login slot until its
        // login ended (its first frame, or its end), so it never logs in beside another.
        let (mut extra_args, proof, login) = match run {
            Some(run) => (run.arguments, Some(run.proof), None),
            // ssh could not listen on a control socket: a redial still dials on its own.
            None if redial => (own_connection_arguments(), None, share.login_slot(&target).await),
            None => (Vec::new(), None, share.login_slot(&target).await),
        };
        extra_args.extend(connect_timeout);
        if proof.is_some() {
            // Through the master, whose options forbid a later `-J`.
            extra_args.extend(jump_flag_as_option(&self.config.extra_args));
        } else {
            extra_args.extend(self.config.extra_args.iter().cloned());
        }
        let probing = self.probe.as_ref().filter(|_| request.generation == 0);
        let remote_command = if probing.is_some() {
            vec![folded_probe_command(&self.config, probing.is_some_and(FoldedProbeRule::gated))]
        } else {
            remote_link_command(&self.config)
        };
        let mut command = Command::new(&self.config.ssh_binary);
        command
            .args(background_ssh_arguments(self.port, &extra_args, &self.destination))
            .args(remote_command);
        // stderr is always read, for the banner timeout; uncaptured, every
        // byte still goes on to this process's stderr as ssh wrote it.
        command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        let mut child = command
            .spawn()
            .map_err(|error| ProviderError::Transport(format!("could not start ssh: {error}")))?;
        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| ProviderError::Transport("ssh stdin was not piped".into()))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| ProviderError::Transport("ssh stdout was not piped".into()))?;
        let tail = child
            .stderr
            .take()
            .map(|stderr| StderrTail::spawn(stderr, !self.config.capture_stderr));
        *self.last_stderr.lock().unwrap_or_else(PoisonError::into_inner) =
            tail.clone().map(|tail| (request.generation, tail));
        let stdout = if let Some(rule) = probing {
            match FoldedProbe::new(stdout).check(&self.config, rule).await {
                Ok(checked) if rule.gated() => {
                    if let Err(error) = stdin.write_all(FOLDED_PROBE_GO).await {
                        let _ = child.start_kill();
                        return Err(ProviderError::Link(LinkError::Transport(format!(
                            "the remote probe's link did not start: {error}"
                        ))));
                    }
                    checked.into_link_stdout()
                }
                Ok(checked) => checked.into_link_stdout(),
                Err(refusal) => {
                    // A first connect's probe that did not find the installed build: its
                    // bootstrap decides now (it may install), as without the fold.
                    if matches!(rule, FoldedProbeRule::Installed(_)) {
                        self.wants_bootstrap.store(true, Ordering::Release);
                    }
                    // A gated shell waits for its go on stdin: closed, it ends, and so does
                    // its stderr, which is then read whole without the settle's wait.
                    drop(stdin);
                    let said = match &tail {
                        Some(tail) => tail.settled().await,
                        None => None,
                    };
                    let _ = child.start_kill();
                    return Err(refusal.into_provider_error(said.as_deref()));
                }
            }
        } else {
            stdout
        };
        let (stderr, forwarding) =
            if self.config.capture_stderr { (tail, None) } else { (None, tail) };
        let inner = LengthDelimitedLink::new(
            self.description.clone(),
            self.config.maximum_frame_bytes,
            stdout,
            stdin,
        );
        Ok(Box::new(SshProcessLink {
            inner,
            child: Mutex::new(Some(child)),
            stderr,
            forwarding,
            proof,
            login: StdMutex::new(login),
            framed: AtomicBool::new(false),
            answered: self.answered.clone(),
        }))
    }

    fn answered_without_link(&self) -> bool {
        self.answered.swap(false, Ordering::AcqRel)
    }

    fn folded_probe_wants_bootstrap(&self) -> bool {
        self.wants_bootstrap.load(Ordering::Acquire)
    }

    async fn close(&self) -> Result<(), ProviderError> {
        self.closed.store(true, Ordering::Release);
        Ok(())
    }
}

struct SshProcessLink {
    inner: LengthDelimitedLink<ChildStdout, ChildStdin>,
    child: Mutex<Option<Child>>,
    /// The run's stderr, when the provider captures it.
    stderr: Option<Arc<StderrTail>>,
    /// The run's stderr, when it is passed on to this process's stderr: an
    /// ended link waits for it to settle, so ssh's last words are written
    /// before the caller reports the end.
    forwarding: Option<Arc<StderrTail>>,
    /// The shared master this run went through: a frame from the host, or an end with the
    /// remote command's own exit status, proves the master reaches the host, so the redial that
    /// follows keeps it.
    proof: Option<MasterProof>,
    /// The host's login slot, while this run logs in on its own (no master): let go at its
    /// first frame or its end.
    login: StdMutex<Option<OwnedSemaphorePermit>>,
    /// A frame came from the host.
    framed: AtomicBool,
    /// The group's [`SshLinkGroup::answered`].
    answered: Arc<AtomicBool>,
}

/// The last [`STDERR_TAIL_BYTES`] an `ssh` run wrote to its stderr, read
/// as it comes, so the pipe never fills and stalls the run.
struct StderrTail {
    bytes: StdMutex<std::collections::VecDeque<u8>>,
    /// True once stderr closed (the run, its ProxyCommand and the remote
    /// command all done with it).
    done: watch::Sender<bool>,
}

impl StderrTail {
    /// Reads `stderr` to its end; with `forward`, every chunk also goes on
    /// to this process's stderr.
    fn spawn(mut stderr: ChildStderr, forward: bool) -> Arc<Self> {
        let tail = Arc::new(Self {
            bytes: StdMutex::new(std::collections::VecDeque::with_capacity(STDERR_TAIL_BYTES)),
            done: watch::channel(false).0,
        });
        let writer = tail.clone();
        tokio::spawn(async move {
            let mut own = forward.then(tokio::io::stderr);
            let mut chunk = [0_u8; 512];
            loop {
                match stderr.read(&mut chunk).await {
                    Ok(0) | Err(_) => break,
                    Ok(read) => {
                        let read = chunk.get(..read).unwrap_or_default();
                        writer.keep(read);
                        if let Some(own) = own.as_mut() {
                            // A closed stderr of ours never stops the reading.
                            let _ = own.write_all(read).await;
                        }
                    }
                }
            }
            writer.done.send_replace(true);
        });
        tail
    }

    /// True when the tail so far holds `words`, compared case-insensitively.
    fn said(&self, words: &str) -> bool {
        let bytes: Vec<u8> =
            self.bytes.lock().unwrap_or_else(PoisonError::into_inner).iter().copied().collect();
        String::from_utf8_lossy(&bytes).to_ascii_lowercase().contains(&words.to_ascii_lowercase())
    }

    fn keep(&self, read: &[u8]) {
        let mut bytes = self.bytes.lock().unwrap_or_else(PoisonError::into_inner);
        bytes.extend(read);
        let over = bytes.len().saturating_sub(STDERR_TAIL_BYTES);
        bytes.drain(..over);
    }

    /// The tail as one line, once stderr closed or [`STDERR_SETTLE`]
    /// passed: `None` when ssh said nothing.
    async fn settled(&self) -> Option<String> {
        let mut done = self.done.subscribe();
        let _ = tokio::time::timeout(STDERR_SETTLE, done.wait_for(|done| *done)).await;
        let bytes: Vec<u8> =
            self.bytes.lock().unwrap_or_else(PoisonError::into_inner).iter().copied().collect();
        let line = one_line(&String::from_utf8_lossy(&bytes));
        (!line.is_empty()).then_some(line)
    }
}

/// `text` as one printable line: control characters and runs of
/// whitespace become one space, `"` becomes `'` and `\` becomes `/`, so it
/// sits inside a double-quoted log field as it is.
pub fn one_line(text: &str) -> String {
    let mut line = String::with_capacity(text.len());
    for character in text.chars() {
        let character = match character {
            '"' => '\'',
            '\\' => '/',
            c if c.is_control() || c.is_whitespace() => ' ',
            c => c,
        };
        if character == ' ' && (line.is_empty() || line.ends_with(' ')) {
            continue;
        }
        line.push(character);
    }
    line.truncate(line.trim_end().len());
    line
}

/// The captured ssh stderr an error's text carries (see
/// [`SSH_STDERR_MARK`]), if any.
pub fn ssh_stderr_of(detail: &str) -> Option<&str> {
    let (_, rest) = detail.split_once(SSH_STDERR_MARK)?;
    let rest = rest.strip_prefix('"')?;
    rest.split_once('"').map(|(said, _)| said)
}

impl SshProcessLink {
    /// Waits (at most STDERR_SETTLE) until a forwarded stderr is written out.
    async fn forwarded(&self) {
        if let Some(forwarding) = &self.forwarding {
            let _ = forwarding.settled().await;
        }
    }

    /// An ended link's error, with what ssh said and how it exited when
    /// it was captured. A quiet run that exited 0 (the remote command
    /// ended cleanly) keeps the plain end; a quiet run that exited
    /// otherwise names its exit, so a Nightly row says `ssh_exit_255`
    /// (ssh itself failed) or `ssh_exit_1` (the remote command failed)
    /// instead of `ssh_link_closed`.
    async fn with_stderr(&self, error: Option<LinkError>) -> Option<LinkError> {
        let said = match &self.stderr {
            Some(stderr) => stderr.settled().await,
            None => None,
        };
        let exit = self.exit().await;
        let ended = match &exit {
            Some(exit) => format!("the ssh link ended ({exit})"),
            None => "the ssh link ended".to_owned(),
        };
        match (said, error) {
            (None, None | Some(LinkError::Closed)) if exit.as_deref().is_some_and(failed) => {
                Some(LinkError::Transport(ended))
            }
            (None, error) => error,
            (Some(said), None | Some(LinkError::Closed)) => {
                Some(LinkError::Transport(format!("{ended}; {SSH_STDERR_MARK}\"{said}\"")))
            }
            (Some(said), Some(LinkError::Transport(detail))) => {
                let detail = match &exit {
                    Some(exit) => format!("{detail} ({exit})"),
                    None => detail,
                };
                Some(LinkError::Transport(format!("{detail}; {SSH_STDERR_MARK}\"{said}\"")))
            }
            (Some(_), Some(error)) => Some(error),
        }
    }

    /// How the ssh run exited (`ssh exit 255`, `ssh signal 9`), waiting at
    /// most [`STDERR_SETTLE`]; `None` while it still runs or when a close
    /// holds it.
    async fn exit(&self) -> Option<String> {
        let mut child = self.child.try_lock().ok()?;
        let child = child.as_mut()?;
        let status = match child.try_wait() {
            Ok(Some(status)) => status,
            Ok(None) => tokio::time::timeout(STDERR_SETTLE, child.wait()).await.ok()?.ok()?,
            Err(_) => return None,
        };
        if let Some(code) = status.code() {
            if let Some(proof) = &self.proof {
                proof.run_exited(code);
            }
            // ssh exits 255 for its own failures; any other status is the remote command's. Only
            // a run through a master counts: a quick wave then rides it, with no login.
            if code != 255 && self.proof.is_some() && !self.framed.load(Ordering::Acquire) {
                self.answered.store(true, Ordering::Release);
            }
        }
        exit_words(status)
    }
}

/// An exit status as words a why code is read from: `ssh exit N`, or
/// `ssh signal N` for a run a signal ended.
fn exit_words(status: std::process::ExitStatus) -> Option<String> {
    if let Some(code) = status.code() {
        return Some(format!("ssh exit {code}"));
    }
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt as _;
        if let Some(signal) = status.signal() {
            return Some(format!("ssh signal {signal}"));
        }
    }
    None
}

/// True for an exit that is not a clean `ssh exit 0`.
fn failed(exit: &str) -> bool {
    exit != "ssh exit 0"
}

impl fmt::Debug for SshProcessLink {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("SshProcessLink").field("inner", &self.inner).finish_non_exhaustive()
    }
}

#[async_trait]
impl FrameLink for SshProcessLink {
    fn description(&self) -> &str {
        self.inner.description()
    }

    fn maximum_frame_bytes(&self) -> usize {
        self.inner.maximum_frame_bytes()
    }

    async fn send(&self, frame: Bytes) -> Result<(), LinkError> {
        match self.inner.send(frame).await {
            Ok(()) => Ok(()),
            Err(error) => {
                self.forwarded().await;
                Err(self.with_stderr(Some(error)).await.unwrap_or(LinkError::Closed))
            }
        }
    }

    async fn receive(&self) -> Result<Option<Bytes>, LinkError> {
        match self.inner.receive().await {
            Ok(Some(frame)) => {
                if let Some(proof) = &self.proof {
                    proof.heard();
                }
                if !self.framed.swap(true, Ordering::AcqRel) {
                    self.login.lock().unwrap_or_else(PoisonError::into_inner).take();
                }
                Ok(Some(frame))
            }
            ended => {
                self.login.lock().unwrap_or_else(PoisonError::into_inner).take();
                // A forwarded stderr is written out first; a captured one
                // (and the run's exit, either way) goes into the error.
                self.forwarded().await;
                match ended {
                    Ok(_) => self.with_stderr(None).await.map_or(Ok(None), Err),
                    Err(error) => {
                        Err(self.with_stderr(Some(error)).await.unwrap_or(LinkError::Closed))
                    }
                }
            }
        }
    }

    async fn close(&self) -> Result<(), LinkError> {
        let _ = self.inner.close().await;
        if let Some(mut child) = self.child.lock().await.take() {
            let exited = matches!(
                tokio::time::timeout(SSH_GRACEFUL_CLOSE_TIMEOUT, child.wait()).await,
                Ok(Ok(_))
            );
            if !exited {
                let _ = child.kill().await;
                let _ = child.wait().await;
            }
        }
        Ok(())
    }
}

/// The remote command line for one link: `<binary> remote-link --stdio ...`.
fn remote_link_command(config: &SshProviderConfig) -> Vec<String> {
    let mut command = vec![
        config.remote_binary.clone(),
        "remote-link".into(),
        "--stdio".into(),
        "--session".into(),
        config.remote_session.clone(),
    ];
    if let Some(state_dir) = &config.remote_state_dir {
        command.extend(["--state-dir".into(), state_dir.clone()]);
    }
    if let Some(socket) = &config.remote_mux_socket {
        command.extend(["--mux-socket".into(), socket.clone()]);
    }
    if !config.agent_hooks.is_empty() {
        command.extend(["--agent-hooks".into(), login_shell_word(&config.agent_hooks.join(","))]);
    }
    command
}

/// One remote exec that probes the binary and, only when the probe ran, becomes its link:
/// `remote-probe --json` prints one JSON line, then `exec` replaces the shell with `remote-link`,
/// whose frames follow on the same stdout. A relink after a daemon restart or an update checks
/// the binary it reaches (a downgrade may lack a capability this link needs) without a separate
/// ssh run and its round trips. Every word is shell-safe (`validate_remote_word`).
///
/// `gated` (a first connect's fold): the shell then waits for the client's `link` line on stdin
/// before it becomes the link, so a binary the client refuses never starts `remote-link` (which
/// may start a daemon of that build). The shell reads stdin one byte at a time, so the frames
/// the client writes right after that line reach the link.
fn folded_probe_command(config: &SshProviderConfig, gated: bool) -> String {
    let probe = format!("{} remote-probe --json", config.remote_binary);
    let link = remote_link_command(config).join(" ");
    // No double quote: PowerShell before 7.3 strips one inside a native program's argument.
    let script = if gated {
        format!("{probe} && read -r go && case $go in link) exec {link};; esac; exit 1")
    } else {
        format!("{probe} && exec {link}")
    };
    posix_shell_command(&script)
}

/// The line a gated folded probe waits for ([`folded_probe_command`]).
const FOLDED_PROBE_GO: &[u8] = b"link\n";

/// How a folded probe's line is checked.
#[derive(Debug)]
enum FoldedProbeRule {
    /// A relink's: the binary serves this link ([`RemoteProbe::attachable`]).
    Attachable,
    /// A first connect's: its bootstrap would take the binary as installed
    /// ([`InstalledRule::serves`]).
    Installed(InstalledRule),
}

impl FoldedProbeRule {
    /// The remote shell waits for the client's go before it runs the link
    /// ([`folded_probe_command`]).
    fn gated(&self) -> bool {
        matches!(self, Self::Installed(_))
    }
}

/// A folded probe's run before its link: the probe line is read and checked first
/// ([`FoldedProbe::check`]); only a checked run hands its stdout to the link.
struct FoldedProbe<State> {
    stdout: ChildStdout,
    state: State,
}

/// The probe line is not read yet.
struct Probing;

/// The probe line was read and the binary may serve this link.
struct Checked;

/// Why a folded probe refused its link.
#[derive(Debug)]
enum ProbeRefusal {
    /// stdout ended before the probe line: ssh or the remote command failed.
    Ended,
    Io(std::io::Error),
    TooLong,
    Invalid(serde_json::Error),
    Incompatible(BootstrapError),
}

impl FoldedProbe<Probing> {
    fn new(stdout: ChildStdout) -> Self {
        Self { stdout, state: Probing }
    }

    /// Reads the probe line one byte at a time, so no frame byte after it is consumed, and
    /// checks it with the first connect's rule ([`RemoteProbe::attachable`]).
    async fn check(
        mut self,
        config: &SshProviderConfig,
        rule: &FoldedProbeRule,
    ) -> Result<FoldedProbe<Checked>, ProbeRefusal> {
        let Probing = self.state;
        let mut line = Vec::with_capacity(512);
        loop {
            let mut byte = [0_u8; 1];
            match self.stdout.read(&mut byte).await {
                Ok(0) => return Err(ProbeRefusal::Ended),
                Ok(_) => {
                    let [read] = byte;
                    if read == b'\n' {
                        break;
                    }
                    line.push(read);
                }
                Err(error) => return Err(ProbeRefusal::Io(error)),
            }
            if line.len() > FOLDED_PROBE_MAX_BYTES {
                return Err(ProbeRefusal::TooLong);
            }
        }
        let probe: RemoteProbe = serde_json::from_slice(&line).map_err(ProbeRefusal::Invalid)?;
        let verdict = match rule {
            FoldedProbeRule::Attachable => probe.attachable(&config.required_remote_capabilities()),
            FoldedProbeRule::Installed(rule) => rule.serves(&probe),
        };
        verdict.map_err(|reason| {
            ProbeRefusal::Incompatible(BootstrapError::incompatible(&probe, reason))
        })?;
        Ok(FoldedProbe { stdout: self.stdout, state: Checked })
    }
}

impl FoldedProbe<Checked> {
    fn into_link_stdout(self) -> ChildStdout {
        self.stdout
    }
}

impl ProbeRefusal {
    /// A run that ended before its probe line is a lost carrier the link redials, unless ssh's
    /// stderr says the binary is not there (a person must install it). Any other refusal is
    /// terminal: the binary on the host cannot serve this link.
    fn into_provider_error(self, said: Option<&str>) -> ProviderError {
        let said_suffix =
            said.map(|said| format!("; {SSH_STDERR_MARK}\"{said}\"")).unwrap_or_default();
        match self {
            Self::Ended | Self::Io(_) => {
                let missing = said.is_some_and(|said| {
                    let said = said.to_ascii_lowercase();
                    said.contains("not found") || said.contains("no such file")
                });
                let read = match &self {
                    Self::Io(error) => format!(" ({error})"),
                    _ => String::new(),
                };
                let message =
                    format!("the remote probe before the link did not answer{read}{said_suffix}");
                if missing {
                    ProviderError::Configuration(message)
                } else {
                    ProviderError::Link(LinkError::Transport(message))
                }
            }
            Self::TooLong => ProviderError::Configuration(format!(
                "the remote probe before the link printed more than {FOLDED_PROBE_MAX_BYTES} bytes"
            )),
            Self::Invalid(error) => {
                ProviderError::Configuration(format!("remote probe was invalid: {error}"))
            }
            Self::Incompatible(error) => ProviderError::Configuration(error.to_string()),
        }
    }
}

/// One word of the remote command as every login shell of an OpenSSH host
/// reads it: POSIX sh, and on a Windows host cmd or PowerShell. The words are
/// already shell-safe (`validate_remote_word`, `validate_agent_hook_provider`)
/// except that PowerShell reads a bare `a,b` as an array and passes it to a
/// native program as separate arguments. A word with a comma is double-quoted:
/// sh, cmd (through the program's argument parser) and PowerShell all pass
/// `"a,b"` as the one argument `a,b`. Other words stay bare, so sh still
/// expands a leading `~`.
fn login_shell_word(word: &str) -> String {
    if word.contains(',') { format!("\"{word}\"") } else { word.to_owned() }
}

/// Provider ids travel inside the remote shell command, so they stay plain words.
fn validate_agent_hook_provider(value: &str) -> Result<(), ProviderError> {
    if value.is_empty()
        || value.len() > 64
        || !value.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
    {
        return Err(ProviderError::Configuration(
            "agent hook provider must be a plain provider id".into(),
        ));
    }
    Ok(())
}

fn validate_remote_word(value: &str) -> Result<(), ProviderError> {
    if value.is_empty()
        || !value.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"_./~:-".contains(&byte))
    {
        return Err(ProviderError::Configuration(
            "remote SSH binary must be a shell-safe path".into(),
        ));
    }
    Ok(())
}

/// The error of a shared SSH connection that did not open. On a redial (`generation` above 0) the
/// route has worked before, so an `ssh` that exits before it authenticates is first of all a lost
/// network: with no route `ssh` fails at once ("Network is unreachable", exit 255), which used to
/// end the link for good. It is a carrier failure the link redials (on network events and capped
/// backoff, showing the reason), never a configuration error. A first connect redials it only
/// when ssh's stderr says the network or the host is not there (`SshConnectionError::is_transient`):
/// a refused key, a changed host key, a bad configuration or an ssh that says nothing stays
/// terminal there, since a person must act.
fn master_open_error(
    error: &crate::ssh_control::SshConnectionError,
    generation: u64,
) -> ProviderError {
    use crate::ssh_control::SshConnectionError;
    match error {
        SshConnectionError::Exited { .. }
        | SshConnectionError::Timeout
        | SshConnectionError::Unreachable { .. }
            if generation > 0 =>
        {
            ProviderError::Link(LinkError::Transport(error.to_string()))
        }
        _ if error.is_transient() => ProviderError::Link(LinkError::Transport(error.to_string())),
        _ => ProviderError::Transport(error.to_string()),
    }
}

#[cfg(test)]
#[path = "ssh_tests.rs"]
mod tests;
