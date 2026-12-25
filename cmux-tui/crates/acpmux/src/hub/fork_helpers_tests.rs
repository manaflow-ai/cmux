use super::*;

fn work(helpers: &[&str], tasks: &[&str]) -> ParentWork {
    ParentWork {
        helpers: helpers.iter().map(|s| s.to_string()).collect(),
        tasks: tasks.iter().map(|s| s.to_string()).collect(),
    }
}

#[test]
fn the_note_names_the_parent_the_fork_and_what_stays() {
    let n = note("lead", "sid-1", "lead-fork", &work(&["reviewer (a1)"], &["bg-9 cargo test"]))
        .unwrap();
    for want in ["lead-fork", "lead (sid-1)", "reviewer (a1)", "bg-9 cargo test", "never to you"] {
        assert!(n.contains(want), "{want}: {n}");
    }
}

#[test]
fn a_parent_with_nothing_running_adds_no_note() {
    assert!(note("lead", "sid-1", "lead-fork", &work(&[], &[])).is_none());
}

#[test]
fn the_note_replaces_an_earlier_one_and_a_delivered_context_is_not_sent_again() {
    // struct-literal-ok: this fixture spells out every context field to exercise replacement.
    let part = |t: &str| ContextPart {
        id: SOURCE.into(),
        source: SOURCE.into(),
        label: "x".into(),
        tokens: 1,
        included: true,
        editable: false,
        measurement: "estimated".into(),
        source_bytes: None,
        channel: None,
        text: Some(t.to_owned().into()),
    };
    let other = ContextPart { id: "o".into(), source: "rules".into(), ..part("r") };
    let sent = with_part(Some(vec![other.clone(), part("old")]), false, part("new"));
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[1].text.as_deref(), Some("new"));
    let delivered = with_part(Some(vec![other]), true, part("new"));
    assert_eq!(delivered.len(), 1);
}

#[test]
fn a_fork_name_is_never_its_parents() {
    let name = super::super::new_request::unique_name_among(
        &Default::default(),
        &["lead-fork".to_owned()],
        "lead-fork",
    );
    assert_eq!(name, "lead-fork-1");
    assert_ne!(name, "lead");
}

/// A hub with two idle chats: the parent and a chat standing for its fork (its own id).
#[cfg(unix)]
fn hub_with_two(tag: &str) -> (Arc<Hub>, Arc<Session>, Arc<Session>) {
    let tag = format!("{tag}-{}", uuid::Uuid::new_v4().simple());
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    for name in [format!("{tag}-parent"), format!("{tag}-fork")] {
        let meta = json!({"schema": crate::store::META_SCHEMA, "id": name, "name": name,
            "harness": "claude", "cwd": "/tmp", "status": "idle", "turnCount": 3,
            "createdAt": 1, "updatedAt": 2});
        store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    }
    let hub = Hub::new(cfg, store);
    hub.begin_startup(false);
    let parent = hub.resolve(&format!("{tag}-parent")).unwrap();
    let fork = hub.resolve(&format!("{tag}-fork")).unwrap();
    (hub, parent, fork)
}

/// Completion notices and task ends are routed by the owning chat's id (its task folder, its
/// helper tracker): a fork has its own, empty, so none of the parent's reach it and the fork
/// never lists them as its own.
#[cfg(unix)]
#[tokio::test]
async fn the_parents_helpers_and_tasks_are_never_the_forks() {
    let (hub, parent, fork) = hub_with_two("fork-routing");
    let _lock = hub.bg_fake_running(&parent, true).unwrap();
    assert_ne!(hub.bg_dir(&parent), hub.bg_dir(&fork));
    assert!(!hub.parent_work(&parent, true).is_empty());
    assert!(hub.parent_work(&fork, true).is_empty());
    assert!(hub.parent_work(&fork, false).is_empty());
}
