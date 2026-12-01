//! `lane-microvm-v1` request samples for `every_provider_request`, kept here so
//! `machine_provider_client_tests.rs` stays under the file line budget.

use cmux_tui_machine_protocol::{self as protocol, OpaqueId, ProviderRequest};

fn id(value: &str) -> OpaqueId {
    OpaqueId::new(value).unwrap()
}

pub(super) fn lane_vm_requests() -> Vec<ProviderRequest> {
    vec![
        ProviderRequest::LaneVmCreate(protocol::LaneVmCreateParams {
            scope_id: id("personal"),
            image: protocol::LaneVmImage {
                kernel_digest: id("sha256:kernel"),
                rootfs_digest: id("sha256:rootfs"),
            },
            vcpus: 2,
            mem_mib: 1536,
            free_page_reporting: true,
            mutation_id: id("mutation-1"),
        }),
        ProviderRequest::LaneVmSuspend(protocol::LaneVmSuspendParams {
            scope_id: id("personal"),
            machine_id: id("machine-1"),
            expected_version: 1,
            reason: protocol::LaneVmSuspendReason::Idle,
            mutation_id: id("mutation-1"),
        }),
        ProviderRequest::LaneVmResume(protocol::LaneVmResumeParams {
            scope_id: id("personal"),
            machine_id: id("machine-1"),
            snapshot_id: id("snapshot-1"),
            target_host: None,
            expected_version: 1,
            mutation_id: id("mutation-1"),
        }),
        ProviderRequest::LaneVmMove(protocol::LaneVmMoveParams {
            scope_id: id("personal"),
            machine_id: id("machine-1"),
            target_host: id("host-b"),
            expected_version: 1,
            mutation_id: id("mutation-1"),
        }),
        ProviderRequest::LaneVmDelete(protocol::MachineMutationParams {
            scope_id: id("personal"),
            machine_id: id("machine-1"),
            expected_version: 1,
            mutation_id: id("mutation-1"),
        }),
    ]
}

/// `request_kind_index` for the lane VM kinds, which follow `CloseMachine` (21).
pub(super) fn lane_vm_kind_index(request: &ProviderRequest) -> usize {
    match request {
        ProviderRequest::LaneVmCreate(_) => 22,
        ProviderRequest::LaneVmSuspend(_) => 23,
        ProviderRequest::LaneVmResume(_) => 24,
        ProviderRequest::LaneVmMove(_) => 25,
        ProviderRequest::LaneVmDelete(_) => 26,
        other => panic!("request_kind_index has no index for {other:?}"),
    }
}
