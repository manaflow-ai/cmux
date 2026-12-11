use serde_json::{Value, json};

use super::*;
use crate::{EventEnvelope, MachineMutationParams, ProviderEvent, ProviderRequest};

fn id(value: &str) -> OpaqueId {
    OpaqueId::new(value).unwrap()
}

fn round_trip_request(request: ProviderRequest, wire: Value) {
    assert_eq!(serde_json::to_value(&request).unwrap(), wire);
    let back: ProviderRequest = serde_json::from_value(wire).unwrap();
    assert_eq!(back, request);
}

#[test]
fn lane_vm_requests_match_the_wire_documents() {
    round_trip_request(
        ProviderRequest::LaneVmCreate(LaneVmCreateParams {
            scope_id: id("team"),
            image: LaneVmImage {
                kernel_digest: id("sha256:kernel"),
                rootfs_digest: id("sha256:rootfs"),
            },
            vcpus: 2,
            mem_mib: 1536,
            free_page_reporting: true,
            mutation_id: id("m-create"),
        }),
        json!({"method": "lane_vm_create", "params": {
            "scope_id": "team",
            "image": {"kernel_digest": "sha256:kernel", "rootfs_digest": "sha256:rootfs"},
            "vcpus": 2, "mem_mib": 1536, "free_page_reporting": true, "mutation_id": "m-create"
        }}),
    );
    round_trip_request(
        ProviderRequest::LaneVmSuspend(LaneVmSuspendParams {
            scope_id: id("team"),
            machine_id: id("lane-1"),
            expected_version: 4,
            reason: LaneVmSuspendReason::Idle,
            mutation_id: id("m-suspend"),
        }),
        json!({"method": "lane_vm_suspend", "params": {
            "scope_id": "team", "machine_id": "lane-1", "expected_version": 4,
            "reason": "idle", "mutation_id": "m-suspend"
        }}),
    );
    round_trip_request(
        ProviderRequest::LaneVmResume(LaneVmResumeParams {
            scope_id: id("team"),
            machine_id: id("lane-1"),
            snapshot_id: id("snap-1"),
            target_host: None,
            expected_version: 5,
            mutation_id: id("m-resume"),
        }),
        json!({"method": "lane_vm_resume", "params": {
            "scope_id": "team", "machine_id": "lane-1", "snapshot_id": "snap-1",
            "expected_version": 5, "mutation_id": "m-resume"
        }}),
    );
    round_trip_request(
        ProviderRequest::LaneVmMove(LaneVmMoveParams {
            scope_id: id("team"),
            machine_id: id("lane-1"),
            target_host: id("host-b"),
            expected_version: 6,
            mutation_id: id("m-move"),
        }),
        json!({"method": "lane_vm_move", "params": {
            "scope_id": "team", "machine_id": "lane-1", "target_host": "host-b",
            "expected_version": 6, "mutation_id": "m-move"
        }}),
    );
    round_trip_request(
        ProviderRequest::LaneVmDelete(MachineMutationParams {
            scope_id: id("team"),
            machine_id: id("lane-1"),
            expected_version: 7,
            mutation_id: id("m-delete"),
        }),
        json!({"method": "lane_vm_delete", "params": {
            "scope_id": "team", "machine_id": "lane-1", "expected_version": 7,
            "mutation_id": "m-delete"
        }}),
    );
}

#[test]
fn lane_vm_create_defaults_free_page_reporting_off() {
    let request: ProviderRequest =
        serde_json::from_value(json!({"method": "lane_vm_create", "params": {
            "scope_id": "team",
            "image": {"kernel_digest": "k", "rootfs_digest": "r"},
            "vcpus": 2, "mem_mib": 1536, "mutation_id": "m"
        }}))
        .unwrap();
    let ProviderRequest::LaneVmCreate(params) = request else { panic!("not lane_vm_create") };
    assert!(!params.free_page_reporting);
}

#[test]
fn an_unknown_suspend_reason_is_refused_not_guessed() {
    let result =
        serde_json::from_value::<ProviderRequest>(json!({"method": "lane_vm_suspend", "params": {
            "scope_id": "team", "machine_id": "lane-1", "expected_version": 1,
            "reason": "hibernate-forever", "mutation_id": "m"
        }}));
    assert!(result.is_err());
}

#[test]
fn lane_vm_results_carry_their_timings_and_accept_future_fields() {
    let suspend: LaneVmSuspendResult = serde_json::from_value(json!({
        "machine_id": "lane-1", "snapshot_id": "snap-1", "version": 5, "revision": 30,
        "pause_ms": 1, "create_ms": 7500, "mem_bytes": 1_073_741_824u64,
        "state_digest": "sha256:state", "future_field": true
    }))
    .unwrap();
    assert_eq!((suspend.pause_ms, suspend.create_ms), (1, 7500));
    let resume: LaneVmResumeResult = serde_json::from_value(json!({
        "machine_id": "lane-1", "version": 6, "revision": 31, "restore_ms": 23,
        "first_guest_line_ms": 23, "state_digest": "sha256:state"
    }))
    .unwrap();
    assert_eq!(resume.state_digest, suspend.state_digest, "the lease hands off on one digest");
    let moved = LaneVmMoveResult {
        move_id: id("move-1"),
        machine_id: id("lane-1"),
        version: 8,
        revision: 33,
        pause_ms: 1,
        ship_ms: 900,
        restore_ms: 140,
        state_digest: id("sha256:state"),
        notice: None,
    };
    let back: LaneVmMoveResult =
        serde_json::from_value(serde_json::to_value(&moved).unwrap()).unwrap();
    assert_eq!(back, moved);
    let created = LaneVmCreateResult {
        machine_id: id("lane-1"),
        version: 1,
        revision: 29,
        boot_ms: 125,
        notice: None,
    };
    assert_eq!(
        serde_json::to_value(&created).unwrap(),
        json!({"machine_id": "lane-1", "version": 1, "revision": 29, "boot_ms": 125})
    );
}

#[test]
fn move_progress_round_trips_and_a_newer_stage_reads_as_unknown() {
    let event = EventEnvelope::new(ProviderEvent::LaneVmMoveProgress(LaneVmMoveProgressEvent {
        move_id: id("move-1"),
        machine_id: id("lane-1"),
        stage: LaneVmMoveStage::Shipping,
        bytes_shipped: Some(512),
        bytes_total: Some(1024),
    }));
    let wire = serde_json::to_value(&event).unwrap();
    assert_eq!(wire["event"], "lane_vm_move_progress");
    assert_eq!(wire["params"]["stage"], "shipping");
    let back: EventEnvelope = serde_json::from_value(wire).unwrap();
    assert_eq!(back, event);

    let newer: ProviderEvent = serde_json::from_value(json!({
        "event": "lane_vm_move_progress",
        "params": {"move_id": "move-1", "machine_id": "lane-1", "stage": "verifying"}
    }))
    .unwrap();
    let ProviderEvent::LaneVmMoveProgress(progress) = newer else { panic!("not move progress") };
    assert_eq!(progress.stage, LaneVmMoveStage::Unknown);

    let broken = serde_json::from_value::<ProviderEvent>(json!({
        "event": "lane_vm_move_progress", "params": {"move_id": "move-1"}
    }));
    assert!(broken.is_err(), "a known event with bad params stays an error");
}
