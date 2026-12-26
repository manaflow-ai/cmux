#[path = "rpc_types.rs"]
mod rpc_types;
pub use rpc_types::*;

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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(transparent)]
pub struct WorkspaceId(pub String);

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(transparent)]
pub struct OperationId(pub String);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(transparent)]
pub struct RouteId(pub u64);

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(transparent)]
pub struct PageCursor(pub String);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum ServiceControl {
    Open { service: Service, metadata: BTreeMap<String, String> },
    Opened { service: Service },
    Rejected { code: String, message: String },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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
    /// The daemon serves method names, strict request schemas and response schemas.
    ApiDescribeV1,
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

#[cfg(all(test, feature = "schema"))]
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(tag = "type", rename_all = "kebab-case", deny_unknown_fields)]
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
    /// Return the complete method manifest, including strict request and response schemas.
    ApiList {},
    /// Return one method's schemas and capability metadata.
    ApiDescribe {
        method: String,
    },
    /// Return the human-readable method index for agents.
    ApiLlms {},
}

/// One value sealed to a daemon's static X25519 key with HPKE (RFC 9180 base
/// mode, DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, ChaCha20Poly1305). The
/// `info` binds the machine id, the purpose, `name` and `nonce`; the AAD is
/// `name`. The plaintext is the time it was sealed (Unix seconds, a
/// big-endian u64) and then the value. Only the daemon holding the key can
/// open it.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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
    ApiList {
        manifest: crate::api::WorkspaceApiManifest,
    },
    ApiDescription {
        method: crate::api::WorkspaceApiMethod,
    },
    ApiLlms {
        text: String,
    },
    /// A newer peer's response this build does not know: the caller treats it as an unexpected
    /// reply, never a decode error that drops the link (compat rules: readers ignore what they
    /// do not know).
    #[serde(other)]
    Unknown,
}

#[cfg(test)]
#[path = "rpc_tests.rs"]
mod tests;
