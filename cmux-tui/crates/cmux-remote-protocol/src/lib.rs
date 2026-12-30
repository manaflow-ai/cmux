//! Transport-neutral protocol types for cmux remote sessions.
//!
//! This crate intentionally contains no sockets, async runtime, cryptography,
//! filesystem access, or process management. Native transports and the
//! Cloudflare Durable Object relay share these types without sharing runtime
//! dependencies.

// The crash ratchet keeps this crate at zero production panics
// (plans/cmux-next/crash-elimination.md section 6).
#![cfg_attr(
    not(test),
    deny(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable,
        clippy::todo,
        clippy::unimplemented,
        clippy::exit
    )
)]

pub mod api;
mod frame;
mod relay;
pub mod reliable;
mod rpc;
mod version;

pub use api::{WorkspaceApiManifest, WorkspaceApiMethod};
pub use frame::{
    FrameDecodeError, FrameFlags, Lane, LanePolicy, MAX_FRAME_PAYLOAD, MAX_WIRE_FRAME_BYTES,
    REMOTE_PROTOCOL_VERSION, SessionId, WIRE_FRAME_HEADER_BYTES, WireFrame, WireFrameHeader,
};
pub use relay::{
    CircuitId, LaneToken, MAX_RELAY_BATCH_BYTES, RelayControl, RelayPermission, RelayRole,
    RelaySocketAttachment, RelayTicketClaims,
};
pub use rpc::{
    ByteString, ComputerUseAction, ComputerUseCapability, ComputerUseFeature,
    ComputerUseInvocation, ComputerUseInvocationId, ComputerUseOutput, ComputerUseResult,
    DiffFormat, DirectoryEntry, FileKind, FilePrecondition, FileStat, GitChange, GitStatus,
    KeyAction, MUX_CONTROL_LINE_CODECS, MUX_INPUT_MAGIC, MUX_INPUT_V1_FEATURE, MUX_LINE_CODEC_ZLIB,
    MUX_LINE_MAGIC, MUX_LINE_ZLIB_MAGIC, MUX_LINE_ZLIB_MIN_BYTES, MUX_LINE_ZLIB_V1_FEATURE,
    OperationId, PageCursor, PatchFileAction, PatchFileResult, PointerAction, ProcessDescriptor,
    ProcessEnvironment, ProcessEvent, ProcessId, ProcessIo, ProcessIoKind, ProcessLifetime,
    ProcessOutputStream, ProcessOutputTruncationReason, ProcessReplayRange, ProcessSignal,
    ProcessState, ProcessTerminalColor, ProcessTerminalCursor, ProcessTerminalCursorStyle,
    ProcessTerminalRow, ProcessTerminalSize, ProcessTerminalSnapshot, ProcessTerminalStyledRun,
    ProcessTerminalUnderline, PtyEofPolicy, RemoteCapability, RequestId, RouteId, RoutePolicy,
    RpcError, RpcErrorDetails, RpcEvent, RpcRequest, RpcResponse, SealedSecret, SearchMatch,
    Service, ServiceControl, StructuredDiffHunkV1, StructuredDiffLineKind, StructuredDiffLineV1,
    StructuredDiffV1, StructuredFileDiffV1, TERMINAL_BYTES_VIEWER_SIZE_PRIORITY,
    TERMINAL_BYTES_VIEWER_SIZE_PRIORITY_PREFERRED, WorkspaceId, WorkspaceRequest,
    WorkspaceResponse,
};
pub use version::{
    ProtocolRange, REMOTE_PROTOCOL_MIN, UpdateSide, VERSION_INCOMPATIBLE, VersionIncompatible,
};

/// Maximum serialized server-to-client message accepted by remote session
/// transports. Render attach and VT replay responses share this budget.
pub const REMOTE_SESSION_MESSAGE_MAX_BYTES: usize = 32 * 1024 * 1024;

/// Maximum serialized client-to-server JSON message accepted by Unix
/// JSON-lines and relay mux transports. The line delimiter is not included.
/// Keep this separate from [`REMOTE_SESSION_MESSAGE_MAX_BYTES`], because
/// render attach responses need the larger server-to-client budget.
pub const REMOTE_CLIENT_MESSAGE_MAX_BYTES: usize = 16 * 1024 * 1024;

#[cfg(all(test, feature = "schema"))]
mod wire_lockstep;

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn schemars_is_gated_behind_schema_feature() {
        let manifest = include_str!("../Cargo.toml");
        assert!(manifest.contains("schema = [\"dep:schemars\"]"));
        assert!(manifest.contains("optional = true"));
    }
}
