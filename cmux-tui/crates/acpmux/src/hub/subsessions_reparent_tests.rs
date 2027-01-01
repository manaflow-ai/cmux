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
            && r.data.get("event").and_then(|v| v.as_str()) == Some("turn_ended")
            && r.data.get("childSessionId").and_then(|v| v.as_str()) == Some("child-open")
            && r.data.get("startedBy").and_then(|v| v.as_str()) == Some("parent-new")),
        "new parent must receive reparented child's turn_ended: {after_new:?}"
    );
}
