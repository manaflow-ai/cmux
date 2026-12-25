use serde::{Deserialize, Serialize};

use super::{ByteString, ComputerUseInvocationId, OperationId, ProcessId, WorkspaceId};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum FilePrecondition {
    Any,
    Missing,
    ContentHash(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum PatchFileAction {
    Created,
    Modified,
    Deleted,
    Renamed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum FileKind {
    File,
    Directory,
    Symlink,
    /// Any other kind, including one a newer peer names that this build does not know.
    #[serde(other)]
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct FileStat {
    pub path: String,
    pub kind: FileKind,
    pub size: u64,
    pub modified_unix_ms: Option<u64>,
    pub executable: bool,
    pub content_hash: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct DirectoryEntry {
    pub name: String,
    pub path: String,
    pub kind: FileKind,
    pub size: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct SearchMatch {
    pub path: String,
    pub line: u64,
    pub column: u64,
    pub text: String,
    pub before: Vec<String>,
    pub after: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum DiffFormat {
    Unified,
    /// Legacy structured JSON encoded inside `ByteString`.
    Structured,
    StructuredV1,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct StructuredDiffV1 {
    pub version: u16,
    pub files: Vec<StructuredFileDiffV1>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct StructuredFileDiffV1 {
    pub old_path: Option<String>,
    pub new_path: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub metadata: Vec<String>,
    pub hunks: Vec<StructuredDiffHunkV1>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct StructuredDiffHunkV1 {
    pub header: String,
    pub lines: Vec<StructuredDiffLineV1>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct StructuredDiffLineV1 {
    pub kind: StructuredDiffLineKind,
    pub text: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct GitStatus {
    pub branch: Option<String>,
    pub head: Option<String>,
    pub changes: Vec<GitChange>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct GitChange {
    pub path: String,
    pub original_path: Option<String>,
    pub index_status: char,
    pub worktree_status: char,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum ProcessIoKind {
    Pipes,
    Pty,
    /// A newer peer's I/O kind this build does not know.
    #[serde(other)]
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum ProcessState {
    Running,
    Exited { code: Option<i32>, signal: Option<i32> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct ProcessTerminalSize {
    pub cols: u16,
    pub rows: u16,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct ProcessTerminalColor {
    pub r: u8,
    pub g: u8,
    pub b: u8,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum ProcessTerminalCursorStyle {
    Bar,
    Block,
    Underline,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum ProcessTerminalUnderline {
    Single,
    Double,
    Curly,
    Dotted,
    Dashed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct ProcessTerminalRow {
    pub row: u16,
    pub runs: Vec<ProcessTerminalStyledRun>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct ProcessTerminalCursor {
    pub x: u16,
    pub y: u16,
    pub style: ProcessTerminalCursorStyle,
    pub blink: bool,
    pub visible: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<ProcessTerminalColor>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum ProcessLifetime {
    Operation,
    Workspace,
    Detached,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum ProcessSignal {
    Interrupt,
    Terminate,
    Kill,
    Hangup,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct ProcessReplayRange {
    pub first_available: Option<u64>,
    pub last_produced: u64,
    pub exited: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum ProcessOutputTruncationReason {
    DrainIdleTimeout { idle_timeout_ms: u64 },
    DrainTotalTimeout { total_timeout_ms: u64 },
    ReadError { stream: ProcessOutputStream, message: String },
    ReaderTaskFailed { message: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum ProcessOutputStream {
    Stdout,
    Stderr,
    Pty,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum RoutePolicy {
    LoopbackOnly,
    PrivateNetwork,
    Any,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum ComputerUseFeature {
    Screenshot,
    AccessibilityTree,
    Pointer,
    Keyboard,
    TextInput,
    Scroll,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct ComputerUseCapability {
    pub feature: ComputerUseFeature,
    pub version: u16,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct ComputerUseInvocation {
    pub id: ComputerUseInvocationId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<WorkspaceId>,
    pub action: ComputerUseAction,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_ms: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum PointerAction {
    Move,
    LeftDown,
    LeftUp,
    RightDown,
    RightUp,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "kebab-case")]
pub enum KeyAction {
    Down,
    Up,
    Press,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
pub struct ComputerUseResult {
    pub invocation: ComputerUseInvocationId,
    pub output: ComputerUseOutput,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum ComputerUseOutput {
    Acknowledged,
    Screenshot { mime_type: String, data: ByteString, width: u32, height: u32 },
    AccessibilityTree { format: String, data: ByteString },
}
