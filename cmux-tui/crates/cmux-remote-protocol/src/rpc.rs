use std::collections::BTreeMap;

use base64::Engine;
use serde::{Deserialize, Serialize};

/// Packet headers on an opened mux-control stream.
pub const MUX_INPUT_MAGIC: [u8; 4] = *b"CMXI";
pub const MUX_LINE_MAGIC: [u8; 4] = *b"CMXL";
pub const MUX_LINE_ZLIB_MAGIC: [u8; 4] = *b"CMXZ";

pub const MUX_INPUT_V1_FEATURE: &str = "mux-input-v1";

/// Optional `mux-control` open metadata key: the line codecs a client can read,
/// comma separated. A client that lists [`MUX_LINE_CODEC_ZLIB`] reads a
/// daemon-to-client line of [`MUX_LINE_ZLIB_MIN_BYTES`] or more as one zlib
/// stream (packets tagged `CMXZ` instead of `CMXL`) once the daemon's `opened`
/// answer lists [`MUX_LINE_ZLIB_V1_FEATURE`]. A daemon that never heard of the
/// key ignores it and a client that never sends it gets plain lines, so mixed
/// builds keep working.
pub const MUX_CONTROL_LINE_CODECS: &str = "line_codecs";
pub const MUX_LINE_CODEC_ZLIB: &str = "zlib";
/// The `opened` feature of a daemon that compresses large lines for this stream.
pub const MUX_LINE_ZLIB_V1_FEATURE: &str = "mux-line-zlib-v1";
/// Lines shorter than this stay plain: compressing them saves little.
pub const MUX_LINE_ZLIB_MIN_BYTES: usize = 16 << 10;

/// Optional `terminal-bytes-v1` open metadata key. With the value
/// [`TERMINAL_BYTES_VIEWER_SIZE_PRIORITY_PREFERRED`], the stream's renderer
/// negotiates terminal-host viewer-size priority when the host supports it.
/// Daemons without [`RemoteCapability::TerminalViewerSizePriorityV1`] reject
/// the key as `invalid-argument`.
pub const TERMINAL_BYTES_VIEWER_SIZE_PRIORITY: &str = "viewer_size_priority";
pub const TERMINAL_BYTES_VIEWER_SIZE_PRIORITY_PREFERRED: &str = "preferred";

/// The session feature both ends agree on at the handshake (the client's hello asks, the
/// daemon's link-ready answers): tunnel-lane frames replay across a carrier change like the
/// other lanes, a tunnel stream outlives its generation, and every tunnel stream is flow
/// controlled by [`crate::FrameFlags::WINDOW`] grants.
pub const TUNNEL_RESUME_V1: &str = "tunnel-resume-v1";

/// The link feature both ends agree on per link at the handshake (the client's hello asks, the
/// daemon's link-ready answers): each end's link reader answers a
/// [`crate::FrameFlags::LINK_PROBE`] itself, so the client can ask a silent carrier whether it
/// still carries without waiting on the peer's application.
pub const LINK_PROBE_V1: &str = "link-probe-v1";

/// `tcp-tunnel` open metadata of a `tunnel-resume-v1` session: instead of a route, a
/// connection to this loopback host and [`TCP_TUNNEL_LOOPBACK_PORT`] on the daemon's machine,
/// under the machine's loopback-forward policy (the browser's forwarded connections).
pub const TCP_TUNNEL_LOOPBACK_HOST: &str = "loopback-host";
pub const TCP_TUNNEL_LOOPBACK_PORT: &str = "loopback-port";
/// `"1"` on a [`TCP_TUNNEL_LOOPBACK_HOST`] open whose local client declared `remote-egress-v1`:
/// a host that is not loopback then goes through that capability's checks on the session
/// daemon, as `loopback-open` sends it there.
pub const TCP_TUNNEL_REMOTE_EGRESS: &str = "remote-egress";

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct ByteString(String);

impl ByteString {
    pub fn from_bytes(bytes: &[u8]) -> Self {
        Self(base64::engine::general_purpose::STANDARD.encode(bytes))
    }

    pub fn decode(&self) -> Result<Vec<u8>, base64::DecodeError> {
        base64::engine::general_purpose::STANDARD.decode(&self.0)
    }

    pub fn encoded(&self) -> &str {
        &self.0
    }
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
/// Opaque UUID allocated once per request and never reused during an
/// authenticated client session. The JSON string form preserves identity in
/// JavaScript clients.
pub struct RequestId(uuid::Uuid);

impl RequestId {
    pub const fn from_uuid(value: uuid::Uuid) -> Self {
        Self(value)
    }

    pub const fn from_u128(value: u128) -> Self {
        Self(uuid::Uuid::from_u128(value))
    }

    /// Returns the opaque UUID bits for local request routing.
    pub const fn as_u128(self) -> u128 {
        self.0.as_u128()
    }
}

impl std::fmt::Display for RequestId {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(formatter)
    }
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct WorkspaceId(pub String);

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct OperationId(pub String);

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct ProcessId(pub uuid::Uuid);

impl ProcessId {
    pub const fn from_u128(value: u128) -> Self {
        Self(uuid::Uuid::from_u128(value))
    }

    pub fn parse_str(value: &str) -> Result<Self, uuid::Error> {
        uuid::Uuid::parse_str(value).map(Self)
    }

    pub fn is_nil(self) -> bool {
        self.0.is_nil()
    }
}

impl std::fmt::Display for ProcessId {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(formatter)
    }
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct RouteId(pub u64);

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct PageCursor(pub String);

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct ComputerUseInvocationId(pub uuid::Uuid);

impl ComputerUseInvocationId {
    pub const fn from_u128(value: u128) -> Self {
        Self(uuid::Uuid::from_u128(value))
    }
}

impl std::fmt::Display for ComputerUseInvocationId {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(formatter)
    }
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Service {
    MuxControl,
    WorkspaceRpc,
    ProcessStream,
    /// A dedicated, ordered binary CMTH terminal renderer stream.
    ///
    /// Each service stream names exactly one cmux surface. The daemon uses a
    /// short-lived renderer capability to bridge that surface's terminal host;
    /// carriers, authentication, reconnect, and replay remain properties of
    /// the enclosing remote session.
    #[serde(rename = "terminal-bytes-v1")]
    TerminalBytes,
    TcpTunnel,
    ComputerUse,
    /// A byte stream to a Unix socket on the daemon's host. The client names
    /// the socket with metadata `path`, which must equal one entry of the
    /// allowlist the daemon was started with; a daemon with none refuses
    /// every open. Only a session whose carrier grant marks the machine's
    /// owner holds this service (the Cloud desktop, `/run/cmux-rd/desktop.sock`).
    LocalSocket,
    /// acpmux's JSON-RPC, one message per line, bridged by the daemon to
    /// acpmux's carrier socket. Only a session whose carrier grant names
    /// `acpmux` holds it; the daemon tells acpmux who the person is from that
    /// grant, never from the stream.
    Acpmux,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum ServiceControl {
    Open { service: Service, metadata: BTreeMap<String, String> },
    Opened { service: Service },
    Rejected { code: String, message: String },
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum RemoteCapability {
    MuxControlV9,
    WorkspaceFilesV1,
    WorkspaceSearchV1,
    WorkspacePatchV1,
    WorkspaceDiffV1,
    ProcessPipesV1,
    ProcessPtyV1,
    TcpRoutesV1,
    ComputerUseNegotiationV1,
    WorkspacePaginationV1,
    WorkspacePatchV2,
    WorkspacePatchV3,
    StructuredDiffV1,
    ProcessLifecycleV2,
    ProcessReplayV1,
    ProcessHandlesV2,
    ProcessCatalogV1,
    ProcessTerminalSnapshotV1,
    RequestControlV1,
    ComputerUseV1,
    /// `terminal-bytes-v1` accepts [`TERMINAL_BYTES_VIEWER_SIZE_PRIORITY`].
    TerminalViewerSizePriorityV1,
    /// `secrets-v1`: the daemon opens [`SealedSecret`]s sealed to its static
    /// key and writes them (`replace-machine-secrets`).
    SecretsV1,
    /// `git-host-tokens-v1`: the daemon opens one [`SealedSecret`] (purpose
    /// `git-host`) and writes it as the person's own token for one git host
    /// (`~/.config/cmux/git-hosts/<host>`), or removes it
    /// (`replace-git-host-token`).
    GitHostTokensV1,
    /// `paused-reads-v1`: the session daemon answers `list-directory`, `read-file` and `search`
    /// for a paused machine from its replica and write journal, with no wake (RFD 0144 piece 2).
    /// A peer without it wakes the machine for those requests, as before.
    PausedReadsV1,
    /// A capability introduced by a newer peer.
    ///
    /// Capabilities are versioned wire strings, so clients must be able to
    /// retain values they do not understand yet instead of rejecting the
    /// complete capabilities response.
    #[serde(untagged)]
    Unknown(String),
}

#[cfg(test)]
#[path = "capability_contract.rs"]
mod capability_contract;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RpcRequest {
    pub id: RequestId,
    /// Maximum server-side execution time after the request is received.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_ms: Option<u64>,
    pub request: WorkspaceRequest,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RpcResponse {
    pub id: RequestId,
    pub result: Result<WorkspaceResponse, RpcError>,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RpcEvent {
    pub sequence: u64,
    pub event: ProcessEvent,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RpcError {
    pub code: String,
    pub message: String,
    pub retryable: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<RpcErrorDetails>,
}

impl RpcError {
    pub fn new(code: impl Into<String>, message: impl Into<String>) -> Self {
        Self { code: code.into(), message: message.into(), retryable: false, details: None }
    }

    pub fn with_details(mut self, details: RpcErrorDetails) -> Self {
        self.details = Some(details);
        self
    }
}

impl std::fmt::Display for RpcError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for RpcError {}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum RpcErrorDetails {
    PatchRollback { failed_paths: Vec<String> },
    ProcessReplayGap { requested_after: u64, range: ProcessReplayRange },
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum WorkspaceRequest {
    Capabilities,
    OpenWorkspace {
        root: String,
    },
    ListWorkspaces,
    Stat {
        workspace: WorkspaceId,
        path: String,
        follow_symlinks: bool,
    },
    ReadFile {
        workspace: WorkspaceId,
        path: String,
        offset: u64,
        limit: u32,
    },
    WriteFile {
        workspace: WorkspaceId,
        path: String,
        data: ByteString,
        precondition: FilePrecondition,
        create_parents: bool,
    },
    ListDirectory {
        workspace: WorkspaceId,
        path: String,
        include_hidden: bool,
        limit: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cursor: Option<PageCursor>,
    },
    Search {
        workspace: WorkspaceId,
        query: String,
        paths: Vec<String>,
        globs: Vec<String>,
        include_hidden: bool,
        max_results: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cursor: Option<PageCursor>,
    },
    ApplyPatch {
        workspace: WorkspaceId,
        patch: String,
        dry_run: bool,
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        preconditions: BTreeMap<String, FilePrecondition>,
    },
    GitStatus {
        workspace: WorkspaceId,
    },
    Diff {
        workspace: WorkspaceId,
        paths: Vec<String>,
        staged: bool,
        context: u16,
        format: DiffFormat,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cursor: Option<PageCursor>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max_bytes: Option<u32>,
    },
    SpawnProcess {
        workspace: WorkspaceId,
        argv: Vec<String>,
        cwd: Option<String>,
        env: BTreeMap<String, String>,
        #[serde(default)]
        io: ProcessIo,
        lifetime: ProcessLifetime,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        operation: Option<OperationId>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        timeout_ms: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        retained_output_bytes: Option<u32>,
        #[serde(default, skip_serializing_if = "ProcessEnvironment::is_inherit")]
        environment: ProcessEnvironment,
    },
    /// Spawn with a caller-generated daemon-wide handle. Clients can reserve a
    /// process stream for this handle before starting the command, so output
    /// cannot race the spawn response.
    SpawnProcessWithHandle {
        process: ProcessId,
        workspace: WorkspaceId,
        argv: Vec<String>,
        cwd: Option<String>,
        env: BTreeMap<String, String>,
        #[serde(default)]
        io: ProcessIo,
        lifetime: ProcessLifetime,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        operation: Option<OperationId>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        timeout_ms: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        retained_output_bytes: Option<u32>,
        #[serde(default, skip_serializing_if = "ProcessEnvironment::is_inherit")]
        environment: ProcessEnvironment,
        /// Maximum idle time after the direct child exits while inherited
        /// stdout/stderr descriptors remain open.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        output_drain_idle_timeout_ms: Option<u64>,
        /// Absolute output-drain deadline after the direct child exits.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        output_drain_total_timeout_ms: Option<u64>,
    },
    WriteProcess {
        process: ProcessId,
        write_id: u64,
        data: ByteString,
        eof: bool,
    },
    ResizeProcess {
        process: ProcessId,
        cols: u16,
        rows: u16,
    },
    SignalProcess {
        process: ProcessId,
        signal: ProcessSignal,
    },
    WaitProcess {
        process: ProcessId,
    },
    ReadProcessEvents {
        process: ProcessId,
        after_sequence: u64,
        limit: u32,
    },
    /// Discover every active and recently completed process retained by this
    /// fully authorized daemon. Client scopes are lifecycle leases, not an
    /// authorization boundary, so this catalog is intentionally daemon-wide.
    ListProcesses,
    SnapshotProcessTerminal {
        process: ProcessId,
    },
    FinishOperation {
        operation: OperationId,
    },
    CloseWorkspace {
        workspace: WorkspaceId,
    },
    CancelRequest {
        request: RequestId,
    },
    CreateRoute {
        workspace: WorkspaceId,
        host: String,
        port: u16,
        policy: RoutePolicy,
    },
    CloseRoute {
        route: RouteId,
    },
    ComputerUseCapabilities,
    ComputerUseCapabilitiesV1,
    InvokeComputerUse {
        invocation: ComputerUseInvocation,
    },
    CancelComputerUse {
        invocation: ComputerUseInvocationId,
    },
    /// `secrets-v1`: replace `~/.config/cmux/machine-secrets.env` with exactly
    /// these items (an empty list clears it). Purpose `secret`.
    ReplaceMachineSecrets {
        items: Vec<SealedSecret>,
    },
    /// `git-host-tokens-v1`: the person's own token for `host` (a lowercase
    /// host with an optional port, `github.com`), sealed with purpose
    /// `git-host` and named `host`, replaces
    /// `~/.config/cmux/git-hosts/<host>`; `None` removes it.
    ReplaceGitHostToken {
        host: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        item: Option<SealedSecret>,
    },
}

/// One value sealed to a daemon's static X25519 key with HPKE (RFC 9180 base
/// mode, DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, ChaCha20Poly1305). The
/// `info` binds the machine id, the purpose, `name` and `nonce`; the AAD is
/// `name`. The plaintext is the time it was sealed (Unix seconds, a
/// big-endian u64) and then the value. Only the daemon holding the key can
/// open it.
#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SealedSecret {
    pub name: String,
    /// 32 lowercase hex digits, fresh per item: the daemon refuses one it has
    /// already opened.
    pub nonce: String,
    /// The HPKE encapsulated key (32 bytes).
    pub enc: ByteString,
    /// The AEAD ciphertext with its tag.
    pub ciphertext: ByteString,
}

impl std::fmt::Debug for SealedSecret {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("SealedSecret")
            .field("name", &self.name)
            .field("nonce", &self.nonce)
            .finish_non_exhaustive()
    }
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum WorkspaceResponse {
    Capabilities {
        capabilities: Vec<RemoteCapability>,
    },
    Workspace {
        id: WorkspaceId,
        root: String,
    },
    Workspaces {
        workspaces: Vec<(WorkspaceId, String)>,
    },
    Stat {
        stat: FileStat,
    },
    File {
        data: ByteString,
        offset: u64,
        eof: bool,
        content_hash: String,
    },
    Written {
        bytes: u64,
        content_hash: String,
    },
    Directory {
        entries: Vec<DirectoryEntry>,
        truncated: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        next_cursor: Option<PageCursor>,
    },
    Search {
        matches: Vec<SearchMatch>,
        truncated: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        next_cursor: Option<PageCursor>,
    },
    Patch {
        changed_paths: Vec<String>,
        applied: bool,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        files: Vec<PatchFileResult>,
    },
    GitStatus {
        status: GitStatus,
    },
    Diff {
        data: ByteString,
        format: DiffFormat,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        next_cursor: Option<PageCursor>,
    },
    StructuredDiff {
        diff: StructuredDiffV1,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        next_cursor: Option<PageCursor>,
    },
    ProcessStarted {
        process: ProcessId,
        pid: Option<u32>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        operation: Option<OperationId>,
    },
    ProcessWriteAccepted {
        process: ProcessId,
        write_id: u64,
    },
    ProcessResized {
        process: ProcessId,
        cols: u16,
        rows: u16,
    },
    ProcessSignaled {
        process: ProcessId,
        signal: ProcessSignal,
    },
    ProcessExit {
        process: ProcessId,
        code: Option<i32>,
        signal: Option<i32>,
    },
    ProcessEvents {
        process: ProcessId,
        range: ProcessReplayRange,
        events: Vec<RpcEvent>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        next_cursor: Option<u64>,
    },
    ProcessReplayGap {
        process: ProcessId,
        requested_after: u64,
        range: ProcessReplayRange,
    },
    Processes {
        processes: Vec<ProcessDescriptor>,
    },
    ProcessTerminalSnapshot {
        snapshot: ProcessTerminalSnapshot,
    },
    OperationFinished {
        operation: OperationId,
        processes_signaled: u32,
    },
    WorkspaceClosed {
        workspace: WorkspaceId,
    },
    RequestCanceled {
        request: RequestId,
        accepted: bool,
    },
    RouteCreated {
        route: RouteId,
        host: String,
        port: u16,
    },
    Closed,
    ComputerUseCapabilities {
        capabilities: Vec<String>,
    },
    ComputerUseCapabilitiesV1 {
        capabilities: Vec<ComputerUseCapability>,
    },
    ComputerUseAccepted {
        invocation: ComputerUseInvocationId,
    },
    ComputerUseResult {
        result: ComputerUseResult,
    },
    ComputerUseCanceled {
        invocation: ComputerUseInvocationId,
        accepted: bool,
    },
    MachineSecretsReplaced {
        count: u32,
    },
    /// `replace-git-host-token`'s answer: whether the host now has a token.
    GitHostTokenReplaced {
        host: String,
        present: bool,
    },
    /// A newer peer's response this build does not know: the caller treats it as an unexpected
    /// reply, never a decode error that drops the link (compat rules: readers ignore what they
    /// do not know).
    #[serde(other)]
    Unknown,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum FilePrecondition {
    Any,
    Missing,
    ContentHash(String),
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum PatchFileAction {
    Created,
    Modified,
    Deleted,
    Renamed,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PatchFileResult {
    pub path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub previous_path: Option<String>,
    pub action: PatchFileAction,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub old_content_hash: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub new_content_hash: Option<String>,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum FileKind {
    File,
    Directory,
    Symlink,
    /// Any other kind, including one a newer peer names that this build does not know.
    #[serde(other)]
    Other,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileStat {
    pub path: String,
    pub kind: FileKind,
    pub size: u64,
    pub modified_unix_ms: Option<u64>,
    pub executable: bool,
    pub content_hash: Option<String>,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DirectoryEntry {
    pub name: String,
    pub path: String,
    pub kind: FileKind,
    pub size: u64,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SearchMatch {
    pub path: String,
    pub line: u64,
    pub column: u64,
    pub text: String,
    pub before: Vec<String>,
    pub after: Vec<String>,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum DiffFormat {
    Unified,
    /// Legacy structured JSON encoded inside `ByteString`.
    Structured,
    StructuredV1,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StructuredDiffV1 {
    pub version: u16,
    pub files: Vec<StructuredFileDiffV1>,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StructuredFileDiffV1 {
    pub old_path: Option<String>,
    pub new_path: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub metadata: Vec<String>,
    pub hunks: Vec<StructuredDiffHunkV1>,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StructuredDiffHunkV1 {
    pub header: String,
    pub lines: Vec<StructuredDiffLineV1>,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StructuredDiffLineV1 {
    pub kind: StructuredDiffLineKind,
    pub text: String,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum StructuredDiffLineKind {
    Context,
    #[serde(rename = "add")]
    Added,
    #[serde(rename = "delete")]
    Deleted,
    Metadata,
    /// A newer peer's line kind: shown as plain text.
    #[serde(other)]
    Unknown,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitStatus {
    pub branch: Option<String>,
    pub head: Option<String>,
    pub changes: Vec<GitChange>,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitChange {
    pub path: String,
    pub original_path: Option<String>,
    pub index_status: char,
    pub worktree_status: char,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum ProcessIo {
    Pipes {
        stdin: bool,
    },
    Pty {
        cols: u16,
        rows: u16,
        term: String,
        #[serde(default, skip_serializing_if = "PtyEofPolicy::is_reject")]
        eof: PtyEofPolicy,
    },
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ProcessIoKind {
    Pipes,
    Pty,
    /// A newer peer's I/O kind this build does not know.
    #[serde(other)]
    Unknown,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessDescriptor {
    pub process: ProcessId,
    pub workspace: WorkspaceId,
    /// A bounded, control-character-escaped basename suitable for display.
    pub command_label: String,
    /// A bounded, control-character-escaped argv preview. This is display
    /// metadata and must never be treated as an executable command.
    pub display_argv: Vec<String>,
    pub display_argv_truncated: bool,
    /// Resolved daemon-side cwd, escaped and bounded for display.
    pub cwd: String,
    pub lifetime: ProcessLifetime,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub operation: Option<OperationId>,
    pub pid: Option<u32>,
    pub io: ProcessIoKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pty_size: Option<ProcessTerminalSize>,
    pub state: ProcessState,
    pub replay: ProcessReplayRange,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum ProcessState {
    Running,
    Exited { code: Option<i32>, signal: Option<i32> },
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessTerminalSize {
    pub cols: u16,
    pub rows: u16,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessTerminalColor {
    pub r: u8,
    pub g: u8,
    pub b: u8,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ProcessTerminalCursorStyle {
    Bar,
    Block,
    Underline,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ProcessTerminalUnderline {
    Single,
    Double,
    Curly,
    Dotted,
    Dashed,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessTerminalStyledRun {
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fg: Option<ProcessTerminalColor>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bg: Option<ProcessTerminalColor>,
    pub attrs: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub underline: Option<ProcessTerminalUnderline>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width_hint: Option<u16>,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessTerminalRow {
    pub row: u16,
    pub runs: Vec<ProcessTerminalStyledRun>,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessTerminalCursor {
    pub x: u16,
    pub y: u16,
    pub style: ProcessTerminalCursorStyle,
    pub blink: bool,
    pub visible: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<ProcessTerminalColor>,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessTerminalSnapshot {
    pub process: ProcessId,
    pub size: ProcessTerminalSize,
    pub rows: Vec<ProcessTerminalRow>,
    pub cursor: ProcessTerminalCursor,
    pub default_fg: ProcessTerminalColor,
    pub default_bg: ProcessTerminalColor,
    pub scrollback_rows: u32,
    /// Highest process output sequence applied to this terminal model. A
    /// reconnecting client subscribes after this cursor; after a replay gap it
    /// takes a fresh snapshot and retries from the new cursor.
    pub through_sequence: u64,
}

impl Default for ProcessIo {
    fn default() -> Self {
        Self::Pipes { stdin: true }
    }
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum PtyEofPolicy {
    #[default]
    Reject,
    ControlD,
    Hangup,
}

impl PtyEofPolicy {
    pub fn is_reject(&self) -> bool {
        *self == Self::Reject
    }
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ProcessEnvironment {
    #[default]
    Inherit,
    Clean,
}

impl ProcessEnvironment {
    pub fn is_inherit(&self) -> bool {
        *self == Self::Inherit
    }
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ProcessLifetime {
    Operation,
    Workspace,
    Detached,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ProcessSignal {
    Interrupt,
    Terminate,
    Kill,
    Hangup,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessReplayRange {
    pub first_available: Option<u64>,
    pub last_produced: u64,
    pub exited: bool,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum ProcessOutputTruncationReason {
    DrainIdleTimeout { idle_timeout_ms: u64 },
    DrainTotalTimeout { total_timeout_ms: u64 },
    ReadError { stream: ProcessOutputStream, message: String },
    ReaderTaskFailed { message: String },
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ProcessOutputStream {
    Stdout,
    Stderr,
    Pty,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum ProcessEvent {
    Stdout {
        process: ProcessId,
        sequence: u64,
        data: ByteString,
    },
    Stderr {
        process: ProcessId,
        sequence: u64,
        data: ByteString,
    },
    OutputTruncated {
        process: ProcessId,
        sequence: u64,
        reason: ProcessOutputTruncationReason,
    },
    /// A stream control marker. `RpcEvent.sequence` is the latest sequence
    /// known when the gap was detected and is not a newly produced event.
    ReplayGap {
        process: ProcessId,
        requested_after: u64,
        range: ProcessReplayRange,
    },
    Exit {
        process: ProcessId,
        code: Option<i32>,
        signal: Option<i32>,
    },
    /// A newer peer's event this build does not know: skipped by the reader, never an error
    /// (compat rules: readers ignore what they do not know).
    #[serde(other)]
    Unknown,
}

impl ProcessEvent {
    pub fn is_terminal(&self) -> bool {
        matches!(self, Self::ReplayGap { .. } | Self::Exit { .. })
    }
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum RoutePolicy {
    LoopbackOnly,
    PrivateNetwork,
    Any,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ComputerUseFeature {
    Screenshot,
    AccessibilityTree,
    Pointer,
    Keyboard,
    TextInput,
    Scroll,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComputerUseCapability {
    pub feature: ComputerUseFeature,
    pub version: u16,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComputerUseInvocation {
    pub id: ComputerUseInvocationId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<WorkspaceId>,
    pub action: ComputerUseAction,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_ms: Option<u64>,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum ComputerUseAction {
    Screenshot {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        display: Option<u32>,
    },
    AccessibilityTree {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        root: Option<String>,
    },
    Pointer {
        x: i32,
        y: i32,
        action: PointerAction,
    },
    Keyboard {
        key: String,
        action: KeyAction,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        modifiers: Vec<String>,
    },
    TextInput {
        text: String,
    },
    Scroll {
        x: i32,
        y: i32,
        delta_x: i32,
        delta_y: i32,
    },
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum PointerAction {
    Move,
    LeftDown,
    LeftUp,
    RightDown,
    RightUp,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum KeyAction {
    Down,
    Up,
    Press,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComputerUseResult {
    pub invocation: ComputerUseInvocationId,
    pub output: ComputerUseOutput,
}

#[cfg_attr(test, derive(schemars::JsonSchema))]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum ComputerUseOutput {
    Acknowledged,
    Screenshot { mime_type: String, data: ByteString, width: u32, height: u32 },
    AccessibilityTree { format: String, data: ByteString },
}

#[cfg(test)]
#[path = "rpc_tests.rs"]
mod tests;
