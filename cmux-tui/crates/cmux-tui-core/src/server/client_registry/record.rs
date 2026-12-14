//! One connection's leases and identity. Dropping it expires its remote catalog.
use super::{
    AttachedSurface, BrowserPointerOwner, ClientIdentityWire, ClientTransport, MessageWriter,
    ResourceClientStream, ResourceClientWait, ResourceRequestId, SurfaceId,
};
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::time::Instant;

pub(in crate::server) struct ClientRecord {
    pub(in crate::server) transport: ClientTransport,
    /// Authenticated Native role, set by remote entry before the first frame,
    /// or the carrier grant's role a Cloud session host stamped on a unix
    /// carrier stream (`carrier_role.rs`).
    /// Outer None is a non-Native connection; Some(None) is a Native token
    /// without an owner claim and must never fall back to request fields.
    pub(in crate::server) native_vm_kind: Option<Option<cmux_link::token::VmKind>>,
    /// The phone the Cloud machine's cmux link admitted after its owner check and stamped on
    /// this unix stream (`owner_phone.rs`); its Cloud mobile prompts carry it to acpmux.
    pub(in crate::server) owner_phone: Option<String>,
    pub(in crate::server) connected_at: Instant,
    pub(in crate::server) name: Option<String>,
    pub(in crate::server) kind: Option<String>,
    /// Shared-sizing identity from `set-client-info`. `user_id` is asserted
    /// by the connection; this daemon has no Stack session to verify it.
    pub(in crate::server) identity: ClientIdentityWire,
    /// A remote device's spliced lane (`set-client-info remote:true`);
    /// sticky for the connection's life.
    pub(in crate::server) remote_device: bool,
    /// The paired phone whose daemon lane this is: the device id of the `set-client-info` that
    /// declared `phone-lane-v1` (the Mac's mobile host's, before any line of the phone's). Set
    /// once, never changed (`ClientRegistry::note_phone_lane`).
    pub(in crate::server) phone_lane: Option<String>,
    pub(in crate::server) capabilities: HashSet<String>,
    pub(in crate::server) browser_pointer_owner: Option<BrowserPointerOwner>,
    pub(in crate::server) attached: BTreeMap<SurfaceId, AttachedSurface>,
    pub(in crate::server) view_leases: HashMap<String, (SurfaceId, u64)>,
    pub(in crate::server) retired_view_leases: HashMap<String, SurfaceId>,
    pub(in crate::server) retired_view_lease_order: VecDeque<String>,
    pub(in crate::server) retired_surfaces: HashSet<SurfaceId>,
    pub(in crate::server) retired_surface_order: VecDeque<SurfaceId>,
    pub(in crate::server) resource_streams: HashMap<String, ResourceClientStream>,
    pub(in crate::server) resource_waits: HashMap<ResourceRequestId, ResourceClientWait>,
    pub(in crate::server) announced_attached: bool,
    pub(in crate::server) writer: MessageWriter,
    /// Hello role, peer and confirmations (request_origin.rs).
    pub(in crate::server) origin: crate::request_origin::ConnectionOrigin,
    /// A WebSocket connection that authenticated with a pairing-store
    /// credential (a human-approved pairing or the verified app's
    /// `page-credential`), not the static or file token: the person's own
    /// client for the Cloud lease (`ws-cloud-conversations-v1`).
    pub(in crate::server) person: bool,
    /// The connection comes from this owner's own journal plugin (its
    /// process group, checked before it registers): the bundled screen detector
    /// connects back at start and stays. It is not a client a person
    /// reattaches through, so the orphan exit does not count it
    /// (orphan_shutdown.rs).
    pub(in crate::server) owner_plugin: bool,
    #[cfg(unix)]
    pub(in crate::server) machine_catalog: Option<super::machine_catalog::Publication>,
    /// The tabs whose chat this connection's own `agent-session-start` bound: a phone's channel
    /// may close these (hostd's cleanup past its session limit, phone_carrier.rs).
    #[cfg(unix)]
    pub(in crate::server) started_tabs: HashSet<SurfaceId>,
}
