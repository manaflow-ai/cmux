use std::sync::Arc;

use serde_json::json;

use crate::config::{Config, StoreMode};
use crate::hub::{Hub, SessionStatus};
use crate::store::{Lineage, MemoryStore, SessionMeta, SubsessionLink};

fn test_hub() -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({})).unwrap();
    cfg.store.mode = StoreMode::Memory;
    Hub::new(cfg, Box::new(MemoryStore::default()))
}

fn insert_session(
    hub: &Hub,
    id: &str,
    status: SessionStatus,
    subsession: Option<SubsessionLink>,
    lineage: Option<Lineage>,
    parent_id: Option<&str>,
) -> Arc<crate::hub::Session> {
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": id,
        "name": id,
        "harness": "claude",
        "cwd": "/tmp",
        "status": status.to_string(),
        "createdAt": 1,
        "updatedAt": 1
    }))
    .unwrap();
    meta.subsession = subsession.clone();
    meta.lineage = lineage;
    meta.parent_id = parent_id.map(str::to_owned);
    let session = hub.insert_test_session(meta);
    if let Some(link) = &subsession {
        hub.subsessions.note_status(&link.started_by, id, status);
        hub.subsessions.note_name(&link.started_by, &link.short_name);
    }
    hub.save_meta(&session);
    session
}

#[tokio::test]
async fn reparent_moves_open_subsessions_and_descendant_roots_leaving_closed_children_behind() {
    let hub = test_hub();
    let old_parent = insert_session(&hub, "parent-old", SessionStatus::Ready, None, None, None);
    let new_parent =
        insert_session(&hub, "parent-new", SessionStatus::Ready, None, None, Some("parent-old"));

    let open_child = insert_session(
        &hub,
        "child-open",
        SessionStatus::Waiting,
        Some(SubsessionLink {
            started_by: "parent-old".into(),
            short_name: "worker-a".into(),
            depth: 1,
            offered: false,
        }),
        Some(Lineage {
            parent: "parent-old".into(),
            root: "parent-old".into(),
            depth: 1,
            tool_call_id: None,
        }),
        Some("parent-old"),
    );
    let grandchild = insert_session(
        &hub,
        "grandchild-open",
        SessionStatus::Running,
        Some(SubsessionLink {
            started_by: "child-open".into(),
            short_name: "sub-1".into(),
            depth: 2,
            offered: false,
        }),
        Some(Lineage {
            parent: "child-open".into(),
            root: "parent-old".into(),
            depth: 2,
            tool_call_id: None,
        }),
        Some("child-open"),
    );
    let closed_child = insert_session(
        &hub,
        "child-closed",
        SessionStatus::Closed,
        Some(SubsessionLink {
            started_by: "parent-old".into(),
            short_name: "done-a".into(),
            depth: 1,
            offered: false,
        }),
        Some(Lineage {
            parent: "parent-old".into(),
            root: "parent-old".into(),
            depth: 1,
            tool_call_id: None,
        }),
        Some("parent-old"),
    );

    hub.lane_link(&old_parent.id, &open_child.id, true);
    hub.refresh_work_below(&old_parent);
    hub.refresh_asks_below(&old_parent);
    assert!(hub.work_below_since(&old_parent).is_some());
    assert_eq!(hub.subsessions_waiting(&old_parent).map(|(c, _)| c), Some(1));

    // Hold a run slot on the old parent for open_child; it must transfer and release cleanly.
    let prov = json!({"kind": crate::hub::subsessions::PROVENANCE_KIND});
    let slot = hub.take_run_slot(&open_child, Some(&prov)).expect("slot taken").expect("some slot");
    assert_eq!(hub.subsession_runs.running("parent-old"), 1);

    hub.reparent_open_subsessions(&old_parent, &new_parent);

    // Open child moved to new_parent.
    let cm = open_child.meta();
    assert_eq!(cm.subsession.as_ref().unwrap().started_by, "parent-new");
    assert_eq!(cm.lineage.as_ref().unwrap().parent, "parent-new");
    assert_eq!(cm.lineage.as_ref().unwrap().root, "parent-new");
    assert_eq!(cm.parent_id.as_deref(), Some("parent-new"));
    assert_eq!(hub.lane_report_parent(&open_child.id).as_deref(), Some("parent-new"));

    // Grandchild keeps child-open as direct parent, but its root updates to parent-new.
    let gm = grandchild.meta();
    assert_eq!(gm.subsession.as_ref().unwrap().started_by, "child-open");
    assert_eq!(gm.lineage.as_ref().unwrap().parent, "child-open");
    assert_eq!(gm.lineage.as_ref().unwrap().root, "parent-new");

    // Closed historical child remains on parent-old.
    let clm = closed_child.meta();
    assert_eq!(clm.subsession.as_ref().unwrap().started_by, "parent-old");
    assert_eq!(clm.lineage.as_ref().unwrap().parent, "parent-old");

    // Index, work-below, asks-below, and run slots all migrated.
    assert!(hub.subsessions.open_children("parent-old").is_empty());
    assert_eq!(hub.subsessions.open_children("parent-new"), vec!["child-open".to_owned()]);
    assert_eq!(hub.subsessions.live_count("parent-old"), 0);
    assert_eq!(hub.subsessions.live_count("parent-new"), 1);
    assert_eq!(hub.work_below_since(&old_parent), None);
    assert!(hub.work_below_since(&new_parent).is_some());
    assert_eq!(hub.subsessions_waiting(&old_parent), None);
    assert_eq!(hub.subsessions_waiting(&new_parent).map(|(c, _)| c), Some(1));
    assert_eq!(hub.subsession_runs.running("parent-old"), 0);
    assert_eq!(hub.subsession_runs.running("parent-new"), 1);

    // Dropping the in-flight RunSlot (which still carries parent-old) releases parent-new's slot!
    drop(slot);
    assert_eq!(hub.subsession_runs.running("parent-new"), 0);

    // Subsequent child turn result is appended to parent-new, NOT parent-old.
    let before_old = hub.store.events(&old_parent.id, 0, usize::MAX).unwrap().len();
    let before_new = hub.store.events(&new_parent.id, 0, usize::MAX).unwrap().len();
    hub.subsession_turn_ended(&open_child, &json!({"status": "completed", "turnId": "t1"}));
    let after_old = hub.store.events(&old_parent.id, 0, usize::MAX).unwrap();
    let after_new = hub.store.events(&new_parent.id, 0, usize::MAX).unwrap();
    assert_eq!(after_old.len(), before_old, "old parent must not receive post-reparent turn_ended");
    assert!(
        after_new[before_new..].iter().any(|r| r.kind == crate::hub::subsessions::RECORD_KIND
            && r.msg.get("event").and_then(|v| v.as_str()) == Some("turn_ended")
            && r.msg.get("childSessionId").and_then(|v| v.as_str()) == Some("child-open")
            && r.msg.get("startedBy").and_then(|v| v.as_str()) == Some("parent-new")),
        "new parent must receive reparented child's turn_ended: {after_new:?}"
    );
}

#[tokio::test]
async fn inflight_reserved_start_follows_reparent_chain_on_settle() {
    let hub = test_hub();
    let parent1 = insert_session(&hub, "p1", SessionStatus::Ready, None, None, None);
    let parent2 = insert_session(&hub, "p2", SessionStatus::Ready, None, None, Some("p1"));
    let parent3 = insert_session(&hub, "p3", SessionStatus::Ready, None, None, Some("p2"));

    // Reserve a width slot on p1 while p1 has 0 open children (simulating start_subsession in flight).
    let slot = hub.subsessions.reserve(&parent1.id, 4, &[]).expect("width slot reserved");

    // Two chained account switches happen while the child start is still awaiting folder/harness setup.
    hub.reparent_open_subsessions(&parent1, &parent2);
    hub.reparent_open_subsessions(&parent2, &parent3);

    // Child finishes starting with p1 as its initial started_by, then settles its reservation.
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "child-inflight",
        "name": "child-inflight",
        "harness": "claude",
        "cwd": "/tmp",
        "status": "running",
        "createdAt": 1,
        "updatedAt": 1
    }))
    .unwrap();
    meta.subsession = Some(SubsessionLink {
        started_by: "p1".into(),
        short_name: "late".into(),
        depth: 1,
        offered: false,
    });
    meta.lineage =
        Some(Lineage { parent: "p1".into(), root: "p1".into(), depth: 1, tool_call_id: None });
    meta.parent_id = Some("p1".into());
    let child = hub.insert_test_session(meta);
    hub.lane_link(&parent1.id, &child.id, true);

    let effective = hub.settle_and_follow_reparent(slot, &parent1, &child);
    assert_eq!(effective.id, "p3");
    let cm = child.meta();
    assert_eq!(cm.subsession.as_ref().unwrap().started_by, "p3");
    assert_eq!(cm.lineage.as_ref().unwrap().parent, "p3");
    assert_eq!(cm.lineage.as_ref().unwrap().root, "p3");
    assert_eq!(cm.parent_id.as_deref(), Some("p3"));
    assert_eq!(hub.lane_report_parent(&child.id).as_deref(), Some("p3"));
    assert!(hub.subsessions.open_children("p1").is_empty());
    assert!(hub.subsessions.open_children("p2").is_empty());
    assert_eq!(hub.subsessions.open_children("p3"), vec!["child-inflight".to_owned()]);
    assert!(hub.work_below_since(&parent3).is_some());
}

#[tokio::test]
async fn reparented_running_child_counts_toward_successor_max_running_limit() {
    let hub = test_hub();
    let old_parent = insert_session(&hub, "lim-old", SessionStatus::Ready, None, None, None);
    let new_parent =
        insert_session(&hub, "lim-new", SessionStatus::Ready, None, None, Some("lim-old"));
    // Cap new_parent to maxRunning = 1.
    new_parent.meta.lock().unwrap().subsession_limits.max_running = Some(1);

    let child_a = insert_session(
        &hub,
        "lim-child-a",
        SessionStatus::Running,
        Some(SubsessionLink {
            started_by: "lim-old".into(),
            short_name: "a".into(),
            depth: 1,
            offered: false,
        }),
        Some(Lineage {
            parent: "lim-old".into(),
            root: "lim-old".into(),
            depth: 1,
            tool_call_id: None,
        }),
        Some("lim-old"),
    );
    let child_b = insert_session(
        &hub,
        "lim-child-b",
        SessionStatus::Ready,
        Some(SubsessionLink {
            started_by: "lim-old".into(),
            short_name: "b".into(),
            depth: 1,
            offered: false,
        }),
        Some(Lineage {
            parent: "lim-old".into(),
            root: "lim-old".into(),
            depth: 1,
            tool_call_id: None,
        }),
        Some("lim-old"),
    );

    let prov = json!({"kind": crate::hub::subsessions::PROVENANCE_KIND});
    let slot_a = hub.take_run_slot(&child_a, Some(&prov)).expect("slot a").expect("some slot a");
    hub.reparent_open_subsessions(&old_parent, &new_parent);

    assert_eq!(hub.subsession_runs.running("lim-old"), 0);
    assert_eq!(hub.subsession_runs.running("lim-new"), 1);

    // Second reparented child must be refused while child_a holds new_parent's sole run slot.
    let err = hub
        .take_run_slot(&child_b, Some(&prov))
        .err()
        .expect("child_b must respect new_parent maxRunning=1");
    assert_eq!(err, "lim-new");

    // Once child_a finishes, child_b acquires the slot under new_parent.
    drop(slot_a);
    let _slot_b =
        hub.take_run_slot(&child_b, Some(&prov)).expect("child_b admitted").expect("some slot b");
    assert_eq!(hub.subsession_runs.running("lim-new"), 1);
}

#[tokio::test]
async fn settle_for_already_moved_child_does_not_readd_stale_entry_to_old_parent() {
    let hub = test_hub();
    let p1 = insert_session(&hub, "mv-p1", SessionStatus::Ready, None, None, None);
    let p2 = insert_session(&hub, "mv-p2", SessionStatus::Ready, None, None, Some("mv-p1"));

    // Reserve on p1, then simulate the child becoming Ready during startup and already being
    // reparented to p2 before start_subsession calls slot.settle(&child).
    let slot = hub.subsessions.reserve(&p1.id, 4, &[]).expect("width slot reserved");
    let child = insert_session(
        &hub,
        "mv-child",
        SessionStatus::Ready,
        Some(SubsessionLink {
            started_by: "mv-p1".into(),
            short_name: "early".into(),
            depth: 1,
            offered: false,
        }),
        Some(Lineage {
            parent: "mv-p1".into(),
            root: "mv-p1".into(),
            depth: 1,
            tool_call_id: None,
        }),
        Some("mv-p1"),
    );
    hub.reparent_open_subsessions(&p1, &p2);
    assert!(hub.subsessions.open_children("mv-p1").is_empty());
    assert_eq!(hub.subsessions.open_children("mv-p2"), vec!["mv-child".to_owned()]);

    // Now the original Reservation (which holds p1) settles: it must settle against mv-p2 and
    // leave zero stale entries on mv-p1.
    let effective = hub.settle_and_follow_reparent(slot, &p1, &child);
    assert_eq!(effective.id, "mv-p2");
    assert!(
        hub.subsessions.open_children("mv-p1").is_empty(),
        "old parent must never retain a stale open child entry after settle"
    );
    assert_eq!(hub.subsessions.live_count("mv-p1"), 0);
    assert_eq!(hub.subsessions.open_children("mv-p2"), vec!["mv-child".to_owned()]);
    assert_eq!(hub.subsessions.live_count("mv-p2"), 1);
}
