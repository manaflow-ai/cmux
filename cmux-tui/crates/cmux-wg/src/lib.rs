//! In-process WireGuard for cmux clients.
//!
//! A cmux Cloud machine sits on its owner's private network and opens no
//! public port. Reaching its daemon therefore needs a WireGuard peer, and the
//! usual way to get one is a system interface: root on macOS, the
//! NetworkExtension entitlement plus a VPN prompt on iOS. This crate is the
//! alternative: the WireGuard peer and a small TCP/IP stack run inside the
//! client process, over one plain UDP socket. Only the client's own
//! connections travel through it, nothing else on the machine changes, and no
//! privilege is needed.
//!
//! Two sans-IO engines are wired together by one driver task:
//!
//! - `boringtun::noise::Tunn` holds the WireGuard session (handshake,
//!   encryption, timers, keepalive) and speaks in datagrams.
//! - `smoltcp` holds the IP interface and its TCP sockets and speaks in IP
//!   packets.
//!
//! The driver moves bytes between the underlay (one UDP socket, or several
//! paths to the same peer), the tunnel, and a virtual
//! device that smoltcp polls. Each TCP connection is bridged to a
//! `WgStream`, which implements Tokio's `AsyncRead` and `AsyncWrite` so the
//! rest of the client cannot tell it apart from a kernel socket.
//!
//! Crypto-key routing is enforced on receive: a decrypted packet whose source
//! address lies outside the peer's `AllowedIPs` is dropped.
//!
//! `WgNet` is one client reaching one network through one peer. `WgMesh`
//! is the same engine for a `cmux link` agent: one key, one UDP socket, and
//! a session with each of several paired peers, routed by their allowed IPs.

mod config;
#[cfg(feature = "stack")]
mod delay_window;
#[cfg(feature = "stack")]
mod device;
#[cfg(feature = "stack")]
mod error;
#[cfg(feature = "stack")]
mod handshake_retry;
#[cfg(feature = "stack")]
mod mesh;
#[cfg(feature = "stack")]
mod mesh_driver;
#[cfg(feature = "stack")]
mod mesh_paths;
#[cfg(feature = "stack")]
mod mesh_peers;
#[cfg(feature = "stack")]
mod mesh_route;
#[cfg(feature = "stack")]
mod multipath;
#[cfg(feature = "stack")]
mod net;
#[cfg(feature = "stack")]
mod pacing;
#[cfg(feature = "stack")]
mod probe_schedule;
#[cfg(feature = "stack")]
mod probing;
#[cfg(feature = "stack")]
mod send_gate;
#[cfg(all(test, feature = "stack"))]
mod send_gate_tests;
#[cfg(feature = "stack")]
mod single_path;
#[cfg(feature = "stack")]
mod stall_trace;
#[cfg(feature = "stack")]
mod stream;
#[cfg(all(test, feature = "stack"))]
mod tcp_model_tests;
#[cfg(feature = "stack")]
mod tcp_stack;
/// Two-peer loopback harness. Test support for this crate and its dependents;
/// it links no code into a binary that does not call it.
#[cfg(feature = "stack")]
pub mod testing;
mod timers;
#[cfg(feature = "stack")]
mod udp;
#[cfg(feature = "stack")]
mod ultra;
#[cfg(feature = "stack")]
mod ultra_auto;
#[cfg(feature = "stack")]
mod ultra_hello;
#[cfg(feature = "stack")]
mod ultra_loss;
mod ultra_mode;
#[cfg(feature = "stack")]
mod ultra_period;
#[cfg(feature = "stack")]
mod ultra_rs;
#[cfg(feature = "stack")]
mod underlay;
#[cfg(feature = "stack")]
mod underlay_batch;
#[cfg(feature = "stack")]
mod watchdog;
#[cfg(feature = "stack")]
mod wire;

#[cfg(feature = "stack")]
pub use cmux_transport::{Medium, PathId, PathKind, PathState, SelectorConfig};
pub use config::{
    ConfigError, DEFAULT_MTU, Endpoint, InterfaceAddress, OVERHEAD_V4, OVERHEAD_V6,
    SMALLEST_CLOUD_PATH_MTU, WgConfig, inner_mtu_for_path,
};
pub use ip_network::IpNetwork;
#[cfg(feature = "stack")]
pub use mesh::{WgMesh, WgMeshConfig, WgMeshListener, WgPeer};
#[cfg(feature = "stack")]
pub use mesh_paths::{MeshPathView, PeerCandidate};
#[cfg(feature = "stack")]
pub use mesh_route::PeerRoute;
#[cfg(feature = "stack")]
pub use multipath::{Multipath, MultipathControl, PathEvent, PathStats, silence_window};
#[cfg(feature = "stack")]
pub use net::{Datagram, DatagramDrops, WgDatagramSocket, WgError, WgListener, WgNet};
#[cfg(feature = "stack")]
pub use pacing::{
    ABSOLUTE_RANKS, GUARD_SHARE_ENV, GUARD_SHARE_PERCENT, Priority, STRICT_RANKS, UNRANKED,
};
#[cfg(feature = "stack")]
pub use probe_schedule::{PathWatch, ProbeConfig, WatchStep};
#[cfg(feature = "stack")]
pub use single_path::MIN_SEND_BUFFER;
#[cfg(feature = "stack")]
pub use stream::WgStream;
#[cfg(feature = "stack")]
pub use tcp_stack::{LINK_PORTS, STREAM_WINDOW_ENV, SYN_DATA_ENV, is_link_port};
pub use timers::TimerSchedule;
#[cfg(feature = "stack")]
pub use ultra::{RepairState, RepairWatch, RepairWhy, UltraStats, is_parity as is_ultra_parity};
pub use ultra_mode::{UltraChoice, UltraMode};
#[cfg(feature = "stack")]
pub use underlay::{
    DatagramSocket, DueProbes, Origin, RECEIVE_BUFFER, ReceiveBatch, Received, SendBatch,
    SocketPath, UdpUnderlay, Underlay,
};
