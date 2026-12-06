//! `lane-microvm-v1`: lane microVM lifecycle on the machine-provider v1 contract.
//!
//! A lane microVM is one more machine behind the provider (RFD 0202, option A).
//! It is placed, listed, opened and closed through the ordinary requests; these
//! five version-fenced mutations add create, suspend (snapshot), resume
//! (restore), move (suspend, ship, resume as one lease handoff) and delete.
//!
//! The provider advertises [`LANE_MICROVM_CAPABILITY`] on `hello`. A client
//! sends none of these requests unless it saw it for the current control
//! generation. The same name is also a client capability: only after the
//! provider accepts it in `negotiate_client_capabilities` may it emit
//! `lane_vm_move_progress` events. A suspended lane VM stays in `snapshot` as
//! a `sleeping` machine, the status every v1 decoder already reads, so an old
//! client sees a machine that wakes on open instead of a new status it rejects.

use serde::{Deserialize, Serialize};

use crate::{OpaqueId, ProviderNotice};

/// Provider and client capability for lane microVM lifecycle.
pub const LANE_MICROVM_CAPABILITY: &str = "lane-microvm-v1";

/// The guest image, by content digest, so one image boots the same everywhere.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaneVmImage {
    pub kernel_digest: OpaqueId,
    pub rootfs_digest: OpaqueId,
}

/// Creates one lane microVM in a scope.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaneVmCreateParams {
    pub scope_id: OpaqueId,
    pub image: LaneVmImage,
    pub vcpus: u16,
    pub mem_mib: u32,
    /// Balloon free page reporting, which returns guest-freed memory to the host.
    #[serde(default)]
    pub free_page_reporting: bool,
    pub mutation_id: OpaqueId,
}

/// The created machine, with its boot time in milliseconds.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaneVmCreateResult {
    pub machine_id: OpaqueId,
    pub version: u64,
    pub revision: u64,
    pub boot_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<ProviderNotice>,
}

/// Why a lane VM is suspended. The provider records it; `move` and `drain`
/// snapshots are kept until a resume answers with the same `state_digest`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LaneVmSuspendReason {
    Idle,
    Move,
    Drain,
}

/// Pauses one lane VM and writes its snapshot.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaneVmSuspendParams {
    pub scope_id: OpaqueId,
    pub machine_id: OpaqueId,
    pub expected_version: u64,
    pub reason: LaneVmSuspendReason,
    pub mutation_id: OpaqueId,
}

/// The snapshot and what it cost.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaneVmSuspendResult {
    pub machine_id: OpaqueId,
    pub snapshot_id: OpaqueId,
    pub version: u64,
    pub revision: u64,
    pub pause_ms: u64,
    pub create_ms: u64,
    pub mem_bytes: u64,
    /// Names the guest state exactly; a resume that answers another digest is not this lane.
    pub state_digest: OpaqueId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<ProviderNotice>,
}

/// Restores a suspended lane VM, on this host or on `target_host`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaneVmResumeParams {
    pub scope_id: OpaqueId,
    pub machine_id: OpaqueId,
    pub snapshot_id: OpaqueId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_host: Option<OpaqueId>,
    pub expected_version: u64,
    pub mutation_id: OpaqueId,
}

/// The running machine and its restore timings.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaneVmResumeResult {
    pub machine_id: OpaqueId,
    pub version: u64,
    pub revision: u64,
    pub restore_ms: u64,
    pub first_guest_line_ms: u64,
    pub state_digest: OpaqueId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<ProviderNotice>,
}

/// Suspends, ships and resumes one lane VM on `target_host` as one mutation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaneVmMoveParams {
    pub scope_id: OpaqueId,
    pub machine_id: OpaqueId,
    pub target_host: OpaqueId,
    pub expected_version: u64,
    pub mutation_id: OpaqueId,
}

/// The moved machine: the target answered with the source's `state_digest`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaneVmMoveResult {
    pub move_id: OpaqueId,
    pub machine_id: OpaqueId,
    pub version: u64,
    pub revision: u64,
    pub pause_ms: u64,
    pub ship_ms: u64,
    pub restore_ms: u64,
    pub state_digest: OpaqueId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<ProviderNotice>,
}

/// One step of a move, for a client that negotiated [`LANE_MICROVM_CAPABILITY`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LaneVmMoveStage {
    Suspending,
    Shipping,
    Resuming,
    Done,
    /// The source stays suspended and resumable.
    Failed,
    /// A stage a newer provider names; render it as in progress.
    #[serde(other)]
    Unknown,
}

/// Advisory progress of one `lane_vm_move`; the request's answer is the outcome.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaneVmMoveProgressEvent {
    pub move_id: OpaqueId,
    pub machine_id: OpaqueId,
    pub stage: LaneVmMoveStage,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes_shipped: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes_total: Option<u64>,
}

#[cfg(test)]
#[path = "lane_microvm_tests.rs"]
mod tests;
