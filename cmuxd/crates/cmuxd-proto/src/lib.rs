//! `cmuxd-proto`: Schema-first, zero-async, minimal-dependency wire protocol for `cmuxd` v2.

pub mod codec;
pub mod events;
pub mod ids;
pub mod schema;
pub mod wire;

pub use codec::{
    BINARY_HEADER_BYTES, BINARY_MAGIC, BinaryKind, CodecError, MAX_FRAME_BYTES, decode_binary_json,
    decode_binary_payload, decode_json_line, encode_binary_json, encode_binary_payload,
    encode_json_line, fnv1a_32, fnv1a_64, parse_binary_header,
};
pub use events::{EventRecord, KernelEvent};
pub use ids::{
    AgentSessionId, ClientId, EventSeq, PaneId, ScreenId, TabId, TerminalId, WorkspaceId,
};
pub use schema::{MethodSpec, ProtocolCatalog};
pub use wire::{
    AgentKind, ErrorEnvelope, PROTOCOL_VERSION, PermissionDecision, Request, Response,
    SplitDirection, SplitPlacement, StreamFrame, TabKind, parse_split_spec,
};
