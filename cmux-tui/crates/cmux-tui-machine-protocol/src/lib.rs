//! Versioned wire types for external cmux machine providers.
//!
//! The control protocol uses newline-delimited JSON. Provider control metadata
//! may gain new fields within v1, so envelopes, method parameters, results, events
//! and descriptors accept and ignore unknown fields: a peer one version newer is
//! never refused. A field that changes an operation's meaning needs a negotiated
//! client capability (`negotiate_client_capabilities`), not a strict decoder.
//! Only the transport handshake (bearer token and ticket) refuses unknown fields.

use std::collections::BTreeMap;
use std::fmt;

use serde::de::Error as _;
use serde::ser::SerializeMap as _;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use subtle::ConstantTimeEq;
use zeroize::Zeroize;

mod lane_microvm;
pub use lane_microvm::{
    LANE_MICROVM_CAPABILITY, LaneVmCreateParams, LaneVmCreateResult, LaneVmImage, LaneVmMoveParams,
    LaneVmMoveProgressEvent, LaneVmMoveResult, LaneVmMoveStage, LaneVmResumeParams,
    LaneVmResumeResult, LaneVmSuspendParams, LaneVmSuspendReason, LaneVmSuspendResult,
};
mod machine_metadata;
pub use machine_metadata::{
    MACHINE_METADATA_CLIENT_CAPABILITY, MachineDescriptor, MachinePlatform,
};
#[cfg(feature = "operations")]
pub mod operations;
mod version_range;
#[cfg(feature = "operations")]
pub use operations::{
    CreateMachineSpec, ExecOutput, ExecRequest, ExposedPort, ForkLatencyClass,
    InMemoryMachineProvider, MachineHandle, MachineOperation, MachineOperationCapabilities,
    MachineProvider, MachineProviderError, MachineRunState, PortProtocol, SnapshotHandle,
};
pub use version_range::{
    PROTOCOL_MAX, PROTOCOL_MIN, ProtocolRange, UpdateSide, VersionIncompatible, VersionPeek,
    negotiate_version,
};

pub const PROTOCOL_NAME: &str = "cmux.machine-provider";
pub const PROTOCOL_VERSION: u16 = 1;
/// Gates provider-owned external-machine enrollment.
///
/// The snapshot bit alone predates a complete provider request path. Clients
/// must require this negotiated capability before presenting that action.
pub const EXTERNAL_MACHINE_CONNECT_CAPABILITY: &str = "connect-external-machine-v1";
pub const MACHINE_LIFECYCLE_CAPABILITY: &str = "machine-lifecycle-v1";
pub const WORKSPACE_LIFECYCLE_CAPABILITY: &str = "workspace-lifecycle-v1";
pub const WORKSPACE_MIRROR_AUTHORITY_CAPABILITY: &str = "workspace-mirror-authority-v1";
pub const DURABLE_NOTICES_CAPABILITY: &str = "durable-notices-v1";
/// Lets a client explicitly enable additive response fields that older strict
/// v1 decoders cannot accept.
pub const CLIENT_CAPABILITY_NEGOTIATION_CAPABILITY: &str = "client-capability-negotiation-v1";
/// Enables non-scope `ProviderAction::target` values for one control
/// generation after client-capability negotiation succeeds.
pub const PROVIDER_ACTION_TARGETS_CLIENT_CAPABILITY: &str = "provider-action-targets-v1";
/// Lets the provider push `connection_progress` events while a machine opens
/// (for example "resuming the machine"), so the client can render a live
/// loading state instead of a generic "connecting". Gated because v1 event
/// decoders reject unknown event names.
pub const CONNECTION_PROGRESS_CLIENT_CAPABILITY: &str = "connection-progress-v1";
pub const MIN_WORKSPACE_MIRROR_AUTHORITY_BYTES: usize = 32;

const MAX_OPAQUE_ID_BYTES: usize = 512;
const MAX_ERROR_CODE_BYTES: usize = 64;
const MAX_EXTERNAL_MACHINE_SPECIFIER_BYTES: usize = 512;

/// A provider-owned identifier. Its contents have no meaning to cmux.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct OpaqueId(String);

impl OpaqueId {
    pub fn new(value: impl Into<String>) -> Result<Self, InvalidOpaqueId> {
        let value = value.into();
        validate_opaque(&value).then_some(Self(value)).ok_or(InvalidOpaqueId)
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub fn into_inner(self) -> String {
        self.0
    }
}

impl fmt::Debug for OpaqueId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_tuple("OpaqueId").field(&self.0).finish()
    }
}

impl fmt::Display for OpaqueId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl Serialize for OpaqueId {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_str(&self.0)
    }
}

impl<'de> Deserialize<'de> for OpaqueId {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = String::deserialize(deserializer)?;
        Self::new(value).map_err(D::Error::custom)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidOpaqueId;

impl fmt::Display for InvalidOpaqueId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("opaque IDs must be non-empty, bounded strings without control bytes")
    }
}

impl std::error::Error for InvalidOpaqueId {}

/// An address or one-use pairing code interpreted only by the provider.
///
/// Debug output is redacted because a pairing code can be a bearer
/// credential. Internal whitespace is retained so providers can define their
/// own human-readable pairing-code format.
#[derive(Clone)]
pub struct ExternalMachineSpecifier(String);

impl ExternalMachineSpecifier {
    pub fn new(value: impl Into<String>) -> Result<Self, InvalidExternalMachineSpecifier> {
        let mut value = value.into();
        if valid_external_machine_specifier(&value) {
            Ok(Self(value))
        } else {
            value.zeroize();
            Err(InvalidExternalMachineSpecifier)
        }
    }

    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for ExternalMachineSpecifier {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("ExternalMachineSpecifier([redacted])")
    }
}

impl Drop for ExternalMachineSpecifier {
    fn drop(&mut self) {
        self.0.zeroize();
    }
}

impl PartialEq for ExternalMachineSpecifier {
    fn eq(&self, other: &Self) -> bool {
        bool::from(self.0.as_bytes().ct_eq(other.0.as_bytes()))
    }
}

impl Eq for ExternalMachineSpecifier {}

impl Serialize for ExternalMachineSpecifier {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_str(&self.0)
    }
}

impl<'de> Deserialize<'de> for ExternalMachineSpecifier {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = String::deserialize(deserializer)?;
        Self::new(value).map_err(D::Error::custom)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidExternalMachineSpecifier;

impl fmt::Display for InvalidExternalMachineSpecifier {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(
            "external machine addresses and pairing codes must be non-empty, bounded strings without surrounding whitespace or control bytes",
        )
    }
}

impl std::error::Error for InvalidExternalMachineSpecifier {}

/// A bearer credential. Debug output is deliberately redacted.
#[derive(Clone)]
pub struct BearerToken(String);

impl BearerToken {
    pub fn new(value: impl Into<String>) -> Result<Self, InvalidOpaqueId> {
        let mut value = value.into();
        if validate_opaque(&value) {
            Ok(Self(value))
        } else {
            value.zeroize();
            Err(InvalidOpaqueId)
        }
    }

    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for BearerToken {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("BearerToken([redacted])")
    }
}

impl Drop for BearerToken {
    fn drop(&mut self) {
        // Replacing every byte with NUL preserves UTF-8 validity while
        // clearing the credential's owned allocation before it is released.
        self.0.zeroize();
    }
}

impl PartialEq for BearerToken {
    fn eq(&self, other: &Self) -> bool {
        bool::from(self.0.as_bytes().ct_eq(other.0.as_bytes()))
    }
}

impl Eq for BearerToken {}

impl Serialize for BearerToken {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_str(&self.0)
    }
}

impl<'de> Deserialize<'de> for BearerToken {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = String::deserialize(deserializer)?;
        Self::new(value).map_err(D::Error::custom)
    }
}

fn validate_opaque(value: &str) -> bool {
    !value.is_empty() && value.len() <= MAX_OPAQUE_ID_BYTES && !value.chars().any(char::is_control)
}

fn valid_external_machine_specifier(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= MAX_EXTERNAL_MACHINE_SPECIFIER_BYTES
        && value.trim() == value
        && !value.chars().any(char::is_control)
}

fn is_false(value: &bool) -> bool {
    !*value
}

/// Serializes as the fixed protocol name and rejects every other name.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Protocol;

impl Serialize for Protocol {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_str(PROTOCOL_NAME)
    }
}

impl<'de> Deserialize<'de> for Protocol {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = String::deserialize(deserializer)?;
        if value == PROTOCOL_NAME {
            Ok(Self)
        } else {
            Err(D::Error::custom(format!("unsupported protocol {value:?}")))
        }
    }
}

/// Serializes as [`PROTOCOL_VERSION`] and reads any version in [`ProtocolRange::OURS`]. A frame
/// from outside the range fails here; a reader that wants the typed refusal checks
/// [`VersionPeek`] first.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Version;

impl Serialize for Version {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_u16(PROTOCOL_VERSION)
    }
}

impl<'de> Deserialize<'de> for Version {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = u16::deserialize(deserializer)?;
        if ProtocolRange::OURS.contains(value) {
            Ok(Self)
        } else {
            Err(D::Error::custom(format!(
                "unsupported machine-provider protocol version {value} (this build speaks {})",
                ProtocolRange::OURS
            )))
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RequestEnvelope {
    pub protocol: Protocol,
    pub version: Version,
    pub id: OpaqueId,
    #[serde(flatten)]
    pub request: ProviderRequest,
}

impl RequestEnvelope {
    pub fn new(id: OpaqueId, request: ProviderRequest) -> Self {
        Self { protocol: Protocol, version: Version, id, request }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "method", content = "params", rename_all = "snake_case")]
pub enum ProviderRequest {
    Hello(HelloParams),
    NegotiateClientCapabilities(NegotiateClientCapabilitiesParams),
    SubscribeNotices(SubscribeNoticesParams),
    AcknowledgeNotice(AcknowledgeNoticeParams),
    Snapshot(SnapshotParams),
    OpenMachine(OpenMachineParams),
    SelectScope(SelectScopeParams),
    CreateMachine(CreateMachineParams),
    ConnectExternalMachine(ConnectExternalMachineParams),
    MachineLifecycleSnapshot(MachineLifecycleSnapshotParams),
    RenameMachine(RenameMachineParams),
    DeleteMachine(MachineMutationParams),
    RestoreMachine(MachineMutationParams),
    PurgeMachine(MachineMutationParams),
    CreateWorkspace(CreateWorkspaceParams),
    WorkspaceSnapshot(WorkspaceSnapshotParams),
    RenameWorkspace(RenameWorkspaceParams),
    DeleteWorkspace(WorkspaceMutationParams),
    RestoreWorkspace(WorkspaceMutationParams),
    PurgeWorkspace(WorkspaceMutationParams),
    InvokeAction(InvokeActionParams),
    CloseMachine(CloseMachineParams),
    /// `lane-microvm-v1` (RFD 0202): lane microVM lifecycle, each version-fenced.
    LaneVmCreate(LaneVmCreateParams),
    LaneVmSuspend(LaneVmSuspendParams),
    LaneVmResume(LaneVmResumeParams),
    LaneVmMove(LaneVmMoveParams),
    LaneVmDelete(MachineMutationParams),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResponseEnvelope<T> {
    pub protocol: Protocol,
    pub version: Version,
    pub id: OpaqueId,
    /// Additive provider features available for this authenticated generation.
    ///
    /// Providers advertise these on the successful `hello` response. Unknown
    /// names are retained so future capabilities remain forward compatible.
    pub capabilities: Vec<String>,
    pub response: ProviderResponse<T>,
}

impl<T> ResponseEnvelope<T> {
    pub fn success(id: OpaqueId, result: T) -> Self {
        Self {
            protocol: Protocol,
            version: Version,
            id,
            capabilities: Vec::new(),
            response: ProviderResponse::Success(result),
        }
    }

    pub fn failure(id: OpaqueId, error: ProviderError) -> Self {
        Self {
            protocol: Protocol,
            version: Version,
            id,
            capabilities: Vec::new(),
            response: ProviderResponse::Failure(error),
        }
    }

    pub fn with_capabilities<I, S>(mut self, capabilities: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        self.capabilities = capabilities.into_iter().map(Into::into).collect();
        self
    }
}

impl<T> Serialize for ResponseEnvelope<T>
where
    T: Serialize,
{
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        let mut map =
            serializer.serialize_map(Some(4 + usize::from(!self.capabilities.is_empty())))?;
        map.serialize_entry("protocol", &self.protocol)?;
        map.serialize_entry("version", &self.version)?;
        map.serialize_entry("id", &self.id)?;
        if !self.capabilities.is_empty() {
            map.serialize_entry("capabilities", &self.capabilities)?;
        }
        match &self.response {
            ProviderResponse::Success(result) => map.serialize_entry("result", result)?,
            ProviderResponse::Failure(error) => map.serialize_entry("error", error)?,
        }
        map.end()
    }
}

impl<'de, T> Deserialize<'de> for ResponseEnvelope<T>
where
    T: Deserialize<'de>,
{
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let raw = RawResponseEnvelope::<T>::deserialize(deserializer)?;
        let response = match (raw.result, raw.error) {
            (Some(result), None) => ProviderResponse::Success(result),
            (None, Some(error)) => ProviderResponse::Failure(error),
            (Some(_), Some(_)) => {
                return Err(D::Error::custom("provider response contains both result and error"));
            }
            (None, None) => {
                return Err(D::Error::custom(
                    "provider response contains neither result nor error",
                ));
            }
        };
        Ok(Self {
            protocol: raw.protocol,
            version: raw.version,
            id: raw.id,
            capabilities: raw.capabilities,
            response,
        })
    }
}

#[derive(Deserialize)]
#[serde(bound(deserialize = "T: Deserialize<'de>"))]
struct RawResponseEnvelope<T> {
    protocol: Protocol,
    version: Version,
    id: OpaqueId,
    #[serde(default)]
    capabilities: Vec<String>,
    #[serde(default)]
    result: Option<T>,
    #[serde(default)]
    error: Option<ProviderError>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProviderResponse<T> {
    Success(T),
    Failure(ProviderError),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EventEnvelope {
    pub protocol: Protocol,
    pub version: Version,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delivery: Option<NoticeDelivery>,
    #[serde(flatten)]
    pub event: ProviderEvent,
}

impl EventEnvelope {
    pub fn new(event: ProviderEvent) -> Self {
        Self { protocol: Protocol, version: Version, delivery: None, event }
    }

    pub fn with_delivery(event: ProviderEvent, delivery: NoticeDelivery) -> Self {
        Self { protocol: Protocol, version: Version, delivery: Some(delivery), event }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "event", content = "params", rename_all = "snake_case")]
pub enum ProviderEvent {
    SnapshotChanged(SnapshotChangedEvent),
    ConnectionClosed(ConnectionClosedEvent),
    ConnectionProgress(ConnectionProgressEvent),
    Notice(ProviderNotice),
    /// Sent only to a client whose `lane-microvm-v1` the provider accepted.
    LaneVmMoveProgress(LaneVmMoveProgressEvent),
    /// An event a newer provider sends that this client doesn't know: skipped, never a parse failure.
    Unknown,
}

const KNOWN_EVENTS: [&str; 5] = [
    "snapshot_changed",
    "connection_closed",
    "connection_progress",
    "notice",
    "lane_vm_move_progress",
];

/// `{"event": NAME, "params": ...}`; a NAME this build doesn't know reads as [`ProviderEvent::Unknown`]
/// whatever its params (`#[serde(other)]` takes only a variant with no content).
impl<'de> Deserialize<'de> for ProviderEvent {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(tag = "event", content = "params", rename_all = "snake_case")]
        enum Known {
            SnapshotChanged(SnapshotChangedEvent),
            ConnectionClosed(ConnectionClosedEvent),
            ConnectionProgress(ConnectionProgressEvent),
            Notice(ProviderNotice),
            LaneVmMoveProgress(LaneVmMoveProgressEvent),
        }
        /// Any other name; its params are skipped unread.
        #[derive(Deserialize)]
        struct Other {
            event: String,
            #[serde(default, rename = "params")]
            _params: serde::de::IgnoredAny,
        }
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum Frame {
            Known(Known),
            Other(Other),
        }
        Ok(match Frame::deserialize(deserializer)? {
            Frame::Known(Known::SnapshotChanged(event)) => Self::SnapshotChanged(event),
            Frame::Known(Known::ConnectionClosed(event)) => Self::ConnectionClosed(event),
            Frame::Known(Known::ConnectionProgress(event)) => Self::ConnectionProgress(event),
            Frame::Known(Known::Notice(event)) => Self::Notice(event),
            Frame::Known(Known::LaneVmMoveProgress(event)) => Self::LaneVmMoveProgress(event),
            // A known name whose params don't read is a broken frame, not a newer event.
            Frame::Other(Other { event, .. }) if KNOWN_EVENTS.contains(&event.as_str()) => {
                return Err(D::Error::custom(format!(
                    "invalid params for provider event `{event}`"
                )));
            }
            Frame::Other(_) => Self::Unknown,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientDescriptor {
    pub name: String,
    pub version: String,
    pub supported_versions: Vec<u16>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HelloParams {
    pub token: BearerToken,
    pub client: ClientDescriptor,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HelloResult {
    pub provider_id: OpaqueId,
    pub provider_name: String,
    pub negotiated_version: Version,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NegotiateClientCapabilitiesParams {
    pub capabilities: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NegotiateClientCapabilitiesResult {
    pub capabilities: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SubscribeNoticesParams {
    pub consumer_id: OpaqueId,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct SubscribeNoticesResult {
    pub sequence: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AcknowledgeNoticeParams {
    pub notice_id: OpaqueId,
    pub sequence: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct AcknowledgeNoticeResult {
    pub sequence: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SnapshotParams {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub known_revision: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SnapshotResult {
    pub revision: u64,
    pub scopes: Vec<ScopeDescriptor>,
    pub selected_scope_id: OpaqueId,
    pub machines: Vec<MachineDescriptor>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selected_machine_id: Option<OpaqueId>,
    pub capabilities: ProviderCapabilities,
    #[serde(default)]
    pub actions: Vec<ProviderAction>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<ProviderNotice>,
}

impl SnapshotResult {
    /// Removes unnegotiated additive fields and action shapes for strict v1
    /// decoders. The name is kept for source compatibility. Providers call this
    /// before every snapshot-shaped response,
    /// using the capabilities accepted for that control generation.
    pub fn retain_actions_for_client_capabilities(&mut self, capabilities: &[String]) {
        if !capabilities.iter().any(|capability| capability == MACHINE_METADATA_CLIENT_CAPABILITY) {
            for machine in &mut self.machines {
                machine.platform = None;
                machine.capabilities.clear();
            }
        }
        if !capabilities
            .iter()
            .any(|capability| capability == PROVIDER_ACTION_TARGETS_CLIENT_CAPABILITY)
        {
            self.actions.retain(|action| action.target == ProviderActionTarget::Scope);
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScopeDescriptor {
    pub id: OpaqueId,
    pub display_name: String,
    pub kind: ScopeKind,
    pub can_admin: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScopeKind {
    Personal,
    Team,
    /// A newer provider's scope kind: the scope still lists, labelled as shared.
    #[serde(other)]
    Unsupported,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MachineStatus {
    Running,
    Connecting,
    Sleeping,
    Stopped,
    Unavailable,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "owner", rename_all = "snake_case")]
pub enum WorkspaceCreatePolicy {
    Session,
    Provider { default_mode: WorkspaceCreateMode, modes: Vec<WorkspaceCreateMode> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkspaceCreateMode {
    Isolated,
    Host,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderCapabilities {
    #[serde(default)]
    pub create_machine: bool,
    #[serde(default)]
    pub connect_external_machine: bool,
}

pub mod provider_action_id {
    pub const LIST_WORKSPACE_PORTS: &str = "workspace.ports.list";
    pub const MAKE_WORKSPACE_PORT_PUBLIC: &str = "workspace.port.make_public";
    pub const MAKE_WORKSPACE_PORT_PRIVATE: &str = "workspace.port.make_private";
    pub const OPEN_PRIVATE_WORKSPACE_PORT: &str = "workspace.port.open_private";
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderActionTarget {
    #[default]
    Scope,
    SelectedMachine,
    SelectedWorkspace,
    #[serde(other)]
    Unsupported,
}

fn provider_action_target_is_scope(target: &ProviderActionTarget) -> bool {
    *target == ProviderActionTarget::Scope
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderAction {
    pub id: OpaqueId,
    pub label: String,
    #[serde(default, skip_serializing_if = "provider_action_target_is_scope")]
    pub target: ProviderActionTarget,
    #[serde(default)]
    pub destructive: bool,
    #[serde(default)]
    pub fields: Vec<ActionField>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActionField {
    pub id: String,
    pub kind: ActionFieldKind,
    pub label: String,
    #[serde(default)]
    pub required: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_length: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub minimum: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub maximum: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ActionFieldKind {
    Text,
    Email,
    Integer,
    /// A newer provider's field kind: an action with one is not offered (like
    /// [`ProviderActionTarget::Unsupported`]).
    #[serde(other)]
    Unsupported,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OpenMachineParams {
    pub machine_id: OpaqueId,
    /// Set only after the provider advertises
    /// `workspace-mirror-authority-v1`. Omitting this field keeps v1
    /// requests compatible with providers built before that capability.
    #[serde(default, skip_serializing_if = "is_false")]
    pub workspace_mirror_authority: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OpenMachineResult {
    pub connection_id: OpaqueId,
    pub transport: TransportDescriptor,
    /// Per-mux secret used only for post-provider workspace mirror commits.
    /// Providers return it only when `workspace-mirror-authority-v1` was
    /// advertised and must provision the same value into the remote mux.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_mirror_authority: Option<BearerToken>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SelectScopeParams {
    pub scope_id: OpaqueId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SelectScopeResult {
    pub snapshot: SnapshotResult,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CreateMachineParams {
    pub scope_id: OpaqueId,
    pub mutation_id: OpaqueId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CreateMachineResult {
    pub machine_id: OpaqueId,
    pub revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<ProviderNotice>,
}

/// Enrolls and selects one machine from an address or pairing code.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConnectExternalMachineParams {
    pub scope_id: OpaqueId,
    pub specifier: ExternalMachineSpecifier,
    pub mutation_id: OpaqueId,
}

/// The durable, idempotently replayable result of external-machine enrollment.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConnectExternalMachineResult {
    pub machine_id: OpaqueId,
    pub revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<ProviderNotice>,
}

/// Selects the provider-owned machine lifecycle catalog for one scope.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MachineLifecycleSnapshotParams {
    pub scope_id: OpaqueId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub known_revision: Option<u64>,
}

/// Active and recoverable machines whose durable lifecycle is provider-owned.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MachineLifecycleSnapshotResult {
    pub revision: u64,
    pub scope_id: OpaqueId,
    pub machines: Vec<MachineLifecycleDescriptor>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MachineLifecycleDescriptor {
    pub id: OpaqueId,
    pub display_name: String,
    pub status: MachineLifecycleStatus,
    pub version: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recoverable_until: Option<String>,
    pub capabilities: MachineLifecycleCapabilities,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MachineLifecycleStatus {
    Active,
    Recoverable,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct MachineLifecycleCapabilities {
    #[serde(default)]
    pub rename: bool,
    #[serde(default)]
    pub delete: bool,
    #[serde(default)]
    pub restore: bool,
    #[serde(default)]
    pub purge: bool,
}

/// Renames one provider-owned machine under an optimistic version fence.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RenameMachineParams {
    pub scope_id: OpaqueId,
    pub machine_id: OpaqueId,
    pub expected_version: u64,
    pub display_name: String,
    pub mutation_id: OpaqueId,
}

/// Deletes, restores, or permanently purges one provider-owned machine.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MachineMutationParams {
    pub scope_id: OpaqueId,
    pub machine_id: OpaqueId,
    pub expected_version: u64,
    pub mutation_id: OpaqueId,
}

/// Durable result shared by provider-owned machine lifecycle mutations.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MachineMutationResult {
    pub machine_id: OpaqueId,
    pub version: u64,
    pub revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<ProviderNotice>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CreateWorkspaceParams {
    pub machine_id: OpaqueId,
    pub mode: WorkspaceCreateMode,
    pub mutation_id: OpaqueId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CreateWorkspaceResult {
    pub revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<ProviderNotice>,
}

/// Selects the provider-owned workspace catalog for one machine.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceSnapshotParams {
    pub machine_id: OpaqueId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub known_revision: Option<u64>,
}

/// The provider-owned workspace catalog for one machine.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceSnapshotResult {
    pub revision: u64,
    pub machine_id: OpaqueId,
    pub workspaces: Vec<WorkspaceLifecycleDescriptor>,
}

/// A workspace whose durable lifecycle is owned by the provider.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceLifecycleDescriptor {
    pub id: OpaqueId,
    pub display_name: String,
    pub mode: WorkspaceCreateMode,
    pub status: WorkspaceLifecycleStatus,
    pub version: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recoverable_until: Option<String>,
    pub capabilities: WorkspaceLifecycleCapabilities,
}

/// Provider lifecycle state independent of the nested cmux session state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkspaceLifecycleStatus {
    Active,
    Recoverable,
}

/// Mutations currently allowed for a workspace after server-side authorization.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceLifecycleCapabilities {
    #[serde(default)]
    pub rename: bool,
    #[serde(default)]
    pub delete: bool,
    #[serde(default)]
    pub restore: bool,
    #[serde(default)]
    pub purge: bool,
}

/// Renames one provider-owned workspace under an optimistic version fence.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RenameWorkspaceParams {
    pub machine_id: OpaqueId,
    pub workspace_id: OpaqueId,
    pub expected_version: u64,
    pub display_name: String,
    pub mutation_id: OpaqueId,
}

/// Deletes, restores, or permanently purges one provider-owned workspace.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceMutationParams {
    pub machine_id: OpaqueId,
    pub workspace_id: OpaqueId,
    pub expected_version: u64,
    pub mutation_id: OpaqueId,
}

/// Durable result shared by provider-owned workspace mutations.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceMutationResult {
    pub workspace_id: OpaqueId,
    pub version: u64,
    pub revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<ProviderNotice>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum ActionValue {
    Text(String),
    Integer(i64),
    Boolean(bool),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InvokeActionParams {
    pub action_id: OpaqueId,
    #[serde(default)]
    pub values: BTreeMap<String, ActionValue>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_id: Option<OpaqueId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_id: Option<OpaqueId>,
    pub mutation_id: OpaqueId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InvokeActionResult {
    pub revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<ProviderNotice>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selected_scope_id: Option<OpaqueId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selected_machine_id: Option<OpaqueId>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloseMachineParams {
    pub connection_id: OpaqueId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloseMachineResult {
    pub revision: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum TransportDescriptor {
    ProviderStream { ticket: BearerToken, expires_at: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TransportRole {
    Transport,
}

/// The first and only provider-protocol frame on a transport connection.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
// skew: strict auth frame: a bearer token and ticket, nothing else is read before auth
#[serde(deny_unknown_fields)]
pub struct TransportHandshake {
    pub protocol: Protocol,
    pub version: Version,
    pub role: TransportRole,
    pub token: BearerToken,
    pub ticket: BearerToken,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct TransportHandshakeResult {
    pub accepted: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SnapshotChangedEvent {
    pub revision: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConnectionClosedEvent {
    pub connection_id: OpaqueId,
    pub machine_id: OpaqueId,
    pub reason: String,
}

/// A transient human-readable step while the provider opens a machine
/// ("resuming the machine", "waiting for the agent"). Push-only and
/// presentation-only: the newest message per machine wins, and the client
/// drops it once the connection settles or fails.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConnectionProgressEvent {
    pub machine_id: OpaqueId,
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderNotice {
    pub level: NoticeLevel,
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NoticeDelivery {
    pub notice_id: OpaqueId,
    pub sequence: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NoticeLevel {
    Info,
    Warning,
    Error,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderError {
    pub code: ProviderErrorCode,
    pub message: String,
    pub retryable: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProviderErrorCode {
    InvalidInput,
    PermissionDenied,
    NotFound,
    Conflict,
    Unavailable,
    Timeout,
    UnsupportedVersion,
    /// No protocol version in common (RFD 0224): the message names which side to update. A
    /// build from before it reads the code as `Other("version.incompatible")`.
    VersionIncompatible,
    Internal,
    Other(String),
}

impl ProviderErrorCode {
    pub fn as_str(&self) -> &str {
        match self {
            Self::InvalidInput => "invalid_input",
            Self::PermissionDenied => "permission_denied",
            Self::NotFound => "not_found",
            Self::Conflict => "conflict",
            Self::Unavailable => "unavailable",
            Self::Timeout => "timeout",
            Self::UnsupportedVersion => "unsupported_version",
            Self::VersionIncompatible => "version.incompatible",
            Self::Internal => "internal",
            Self::Other(value) => value,
        }
    }
}

impl Serialize for ProviderErrorCode {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_str(self.as_str())
    }
}

impl<'de> Deserialize<'de> for ProviderErrorCode {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = String::deserialize(deserializer)?;
        let code = match value.as_str() {
            "invalid_input" => Self::InvalidInput,
            "permission_denied" => Self::PermissionDenied,
            "not_found" => Self::NotFound,
            "conflict" => Self::Conflict,
            "unavailable" => Self::Unavailable,
            "timeout" => Self::Timeout,
            "unsupported_version" => Self::UnsupportedVersion,
            "version.incompatible" => Self::VersionIncompatible,
            "internal" => Self::Internal,
            _ if valid_error_code(&value) => Self::Other(value),
            _ => return Err(D::Error::custom("provider error code is invalid")),
        };
        Ok(code)
    }
}

fn valid_error_code(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= MAX_ERROR_CODE_BYTES
        && value.bytes().all(|byte| {
            byte.is_ascii_lowercase() || byte.is_ascii_digit() || matches!(byte, b'_' | b'-' | b'.')
        })
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
