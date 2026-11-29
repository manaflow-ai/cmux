use super::*;

/// The hello is the bytes hostd always sent, its capability names now from the registry.
#[test]
fn cache_hello_is_unchanged() {
    assert_eq!(
        cache_hello(),
        "{\"cmd\":\"set-client-info\",\"id\":\"cache-hello\",\"name\":\"cmux-mobile-host\",\"kind\":\"cli\",\"capabilities\":[\"conversation-tabs-v1\",\"page-tabs-v1\"]}\n{\"cmd\":\"subscribe\",\"id\":\"cache-subscribe\",\"tree_events\":\"deltas\"}\n"
    );
}

#[tokio::test]
async fn one_worker_per_socket_lives_only_while_handles_exist() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("daemon.sock");
    let first = WorkspaceCache::start(path.clone());
    let second = WorkspaceCache::start(path);
    assert!(Arc::ptr_eq(&first.inner, &second.inner));
    let worker = Arc::downgrade(&first.inner);
    let copy = first.clone();
    drop(first);
    drop(second);
    assert!(worker.upgrade().is_some());
    drop(copy);
    assert!(worker.upgrade().is_none());
}

#[tokio::test]
async fn readiness_wait_wakes_on_publication_and_checks_only_requested_views() {
    let published = Arc::new(Published::new());
    let cache = WorkspaceCache {
        inner: Arc::new(CacheWorker {
            published: Arc::clone(&published),
            task: tokio::spawn(std::future::pending()),
        }),
    };
    let mut waiting = Box::pin(cache.wait_for(true, false, true));
    tokio::select! {
        biased;
        () = &mut waiting => panic!("required snapshot is still unavailable"),
        () = std::future::ready(()) => {}
    }
    publish(&published, &[Some(Arc::new(tree())), None, None], 0);
    tokio::select! {
        biased;
        () = &mut waiting => panic!("required snapshot is still unavailable"),
        () = std::future::ready(()) => {}
    }
    publish(
        &published,
        &[Some(Arc::new(tree())), None, Some(Arc::new(json!({"result":{"sections":[]}})))],
        0,
    );
    tokio::time::timeout(Duration::from_secs(1), waiting).await.unwrap();
    assert!(cache.tree().is_some());
    assert!(cache.personal().is_none());
    assert!(cache.layout().is_some());
    cache.wait_for(false, false, false).await;
}

#[tokio::test]
async fn shared_invalidation_rejects_in_flight_snapshots_from_prior_generations() {
    let published = Arc::new(Published::new());
    let cache = WorkspaceCache {
        inner: Arc::new(CacheWorker {
            published: Arc::clone(&published),
            task: tokio::spawn(std::future::pending()),
        }),
    };
    let other = cache.clone();
    let initial = [Some(Arc::new(tree())), Some(Arc::new(json!({}))), Some(Arc::new(json!({})))];
    publish(&published, &initial, 0);
    assert!(cache.tree().is_some());
    other.invalidate();
    assert!(cache.tree().is_none());
    assert!(cache.personal().is_none());
    assert!(cache.layout().is_none());
    let mut waiting = Box::pin(cache.wait_for(true, false, false));
    tokio::select! { biased;
        () = &mut waiting => panic!("old published snapshot satisfied readiness"),
        () = std::future::ready(()) => {}
    }
    // This answer was already in flight on the prior subscription.
    publish(&published, &initial, 0);
    assert!(cache.tree().is_none());
    cache.invalidate();
    publish(&published, &initial, 1);
    assert!(other.tree().is_none());
    let mut fresh = tree();
    fresh["data"]["workspace_revision"] = json!(99);
    publish(&published, &[Some(Arc::new(fresh)), None, None], 2);
    tokio::time::timeout(Duration::from_secs(1), waiting).await.unwrap();
    assert_eq!(other.tree().unwrap()["data"]["workspace_revision"], 99);
    assert_eq!(cache.tree().unwrap()["data"]["workspace_revision"], 99);
}

#[tokio::test]
async fn dropping_an_unanswered_mutation_invalidates_other_channels() {
    let published = Arc::new(Published::new());
    let cache = WorkspaceCache {
        inner: Arc::new(CacheWorker {
            published: Arc::clone(&published),
            task: tokio::spawn(std::future::pending()),
        }),
    };
    let other_channel = cache.clone();
    let initial = [Some(Arc::new(tree())), Some(Arc::new(json!({}))), Some(Arc::new(json!({})))];
    publish(&published, &initial, 0);
    let completion = Arc::new(crate::side_completion::SideCompletion::default());
    let scope = completion.scope();
    let task_handle = Arc::clone(&completion);
    let (_, mut waiting) = completion
        .prepare(br#"{"id":"select","cmd":"select-tab","surface":5}"#.to_vec(), Some(cache))
        .unwrap();
    assert!(other_channel.tree().is_some());

    // Model teardown after the daemon applied select-tab but before its
    // reply was read. The other channel keeps the shared cache alive.
    drop(scope);
    assert!(matches!(waiting.try_recv(), Err(tokio::sync::oneshot::error::TryRecvError::Closed)));
    assert!(other_channel.tree().is_none());
    assert!(other_channel.personal().is_none());
    assert!(other_channel.layout().is_none());
    // A snapshot started before teardown cannot republish the old view.
    publish(&published, &initial, 0);
    assert!(other_channel.tree().is_none());
    assert!(task_handle.prepare(br#"{"cmd":"identify"}"#.to_vec(), None).is_none());
}

fn tree() -> Value {
    json!({"ok":true,"data":{"registry_id":"r", "generation":1, "workspace_revision":3,
        "workspaces":[{"id":1,"key":"one","screens":[{"id":2,"panes":[{"id":3,"tabs":[
            {"surface":4,"cwd":"/old"}, {"surface":5,"cwd":"/other"}]}]}]}]}})
}

#[test]
fn deltas_replace_add_move_and_remove_entities() {
    let mut tree = tree();
    apply_delta(
        &mut tree,
        &json!({"event":"tab-changed", "workspace":1,"screen":2,"pane":3,"surface":4,
        "entity":{"surface":4,"cwd":"/new"}}),
    )
    .unwrap();
    assert_eq!(tree["data"]["workspaces"][0]["screens"][0]["panes"][0]["tabs"][0]["cwd"], "/new");
    apply_delta(
        &mut tree,
        &json!({"event":"pane-added", "workspace":1,"screen":2,"pane":6,
        "index":0,"entity":{"id":6,"tabs":[]}}),
    )
    .unwrap();
    assert_eq!(tree["data"]["workspaces"][0]["screens"][0]["panes"][0]["id"], 6);
    apply_delta(
        &mut tree,
        &json!({"event":"workspace-added", "workspace":7,
        "entity":{"id":7,"key":"two","screens":[]}}),
    )
    .unwrap();
    apply_delta(
        &mut tree,
        &json!({"event":"workspace-moved", "workspace":7,"index":0,
        "entity":{"id":7,"key":"two","screens":[]}}),
    )
    .unwrap();
    assert_eq!(tree["data"]["workspaces"][0]["key"], "two");
    apply_delta(&mut tree, &json!({"event":"workspace-closed", "workspace":1})).unwrap();
    assert_eq!(tree["data"]["workspaces"].as_array().unwrap().len(), 1);
}

#[test]
fn structural_tab_deltas_wait_for_authoritative_active_selection() {
    let cases = [
        // Closing a preceding tab shifts the active index from one to zero.
        (json!({"event":"tab-closed","surface":4}), json!([{"surface":5,"cwd":"/other"}]), 0),
        // A new tab may become selected; preserving the old surface is also
        // unsafe, even if its index could be adjusted mechanically.
        (
            json!({"event":"tab-added","surface":6,"index":0,"entity":{"surface":6,"cwd":"/new"}}),
            json!([{"surface":6,"cwd":"/new"},{"surface":4,"cwd":"/old"},{"surface":5,"cwd":"/other"}]),
            0,
        ),
        (
            json!({"event":"tab-changed","surface":5,"index":0,"entity":{"surface":5,"cwd":"/other"}}),
            json!([{"surface":5,"cwd":"/other"},{"surface":4,"cwd":"/old"}]),
            0,
        ),
    ];
    for (mut event, tabs, active) in cases {
        let mut before = tree();
        before["data"]["workspaces"][0]["screens"][0]["panes"][0]["active_tab"] = json!(1);
        let mut state =
            Snapshots { views: [Some(Arc::new(before.clone())), None, None], ..Default::default() };
        event["workspace"] = json!(1);
        event["screen"] = json!(2);
        event["pane"] = json!(3);
        state.event(&event).unwrap();
        assert!(state.views[TREE].is_none(), "selection must be unavailable after {event}");
        assert!(state.dirty[TREE]);
        let pane = &mut before["data"]["workspaces"][0]["screens"][0]["panes"][0];
        pane["tabs"] = tabs.clone();
        pane["active_tab"] = json!(active);
        // The worker clears dirty when it starts the requested snapshot.
        state.dirty[TREE] = false;
        state.answer(TREE, before).unwrap();
        let pane = &state.views[TREE].as_ref().unwrap()["data"]["workspaces"][0]["screens"][0]["panes"][0];
        let selected = pane["active_tab"].as_u64().unwrap() as usize;
        assert_eq!(pane["tabs"][selected]["surface"], tabs[active]["surface"]);
    }
}

#[test]
fn malformed_delta_and_coarse_events_invalidate_snapshots() {
    let mut state = Snapshots {
        views: [Some(Arc::new(tree())), Some(Arc::new(json!({}))), Some(Arc::new(json!({})))],
        ..Default::default()
    };
    state
        .event(&json!({"event":"tab-changed", "workspace":1,"screen":2,"pane":3,"surface":4,
        "entity":{"surface":99}}))
        .unwrap();
    assert!(state.views[TREE].is_none());
    state.event(&json!({"event":"personal-changed"})).unwrap();
    assert!(state.views.iter().all(Option::is_none));
    assert_eq!(state.dirty, [true; 3]);
    state.views[TREE] = Some(Arc::new(tree()));
    state.event(&json!({"event":"tree-changed"})).unwrap();
    assert!(state.views[TREE].is_none());
    assert!(state.event(&json!({"event":"overflow"})).is_err());
}

#[test]
fn tree_changes_invalidate_layout_and_reject_pending_layout_answers() {
    for event in [
        json!({"event":"tree-changed"}),
        json!({"event":"layout-changed"}),
        json!({"event":"empty"}),
        json!({"event":"workspace-closed", "workspace":1, "workspace_revision":4}),
        json!({"event":"tab-changed", "workspace":1,"screen":2,"pane":3,"surface":4,
            "entity":{"surface":99}}),
        json!({"event":"workspace-closed", "workspace":1, "registry_id":"other"}),
    ] {
        let layout = json!({"result":{"sections":[{"workspaces":["one"]}]}});
        let mut state = Snapshots::default();
        state.answer(TREE, tree()).unwrap();
        state.answer(LAYOUT, layout.clone()).unwrap();
        state.pending[LAYOUT] = Some(Instant::now() + QUERY_WAIT);
        state.event(&event).unwrap();
        assert!(state.views[LAYOUT].is_none(), "old layout survived {event}");
        assert!(state.dirty[LAYOUT], "layout must refresh after {event}");
        state.answer(LAYOUT, layout).unwrap();
        assert!(state.views[LAYOUT].is_none(), "pending reply restored old layout after {event}");
        assert!(state.dirty[LAYOUT]);
    }
}

#[test]
fn deltas_already_in_the_snapshot_do_not_invalidate_layout() {
    let mut state = Snapshots::default();
    state.answer(TREE, tree()).unwrap();
    state.answer(LAYOUT, json!({"result":{"sections":[]}})).unwrap();
    state.event(&json!({"event":"workspace-closed", "workspace":1,"workspace_revision":3})).unwrap();
    assert!(state.views[LAYOUT].is_some());
    assert!(!state.dirty[LAYOUT]);
}

#[test]
fn malformed_optional_layout_waits_for_an_event_then_recovers() {
    let mut state = Snapshots::default();
    state.answer(TREE, tree()).unwrap();
    state.answer(PERSONAL, json!({"ok":true,"data":{"groups":[],"workspaces":[]}})).unwrap();
    state.answer(LAYOUT, json!({"result":{"sections":"invalid"}})).unwrap();
    assert!(state.views[TREE].is_some());
    assert!(state.views[PERSONAL].is_some());
    assert!(state.views[LAYOUT].is_none());
    assert!(!state.dirty[LAYOUT], "a failure must not start a tight retry loop");
    state.event(&json!({"event":"sidebar-layout-changed"})).unwrap();
    assert!(state.dirty[LAYOUT]);
    // As in the worker, starting the replacement request clears dirty.
    state.dirty[LAYOUT] = false;
    state.answer(LAYOUT, json!({"result":{"sections":[]}})).unwrap();
    assert!(state.views[LAYOUT].is_some());
}

#[test]
fn in_flight_invalidation_does_not_publish_an_old_answer() {
    let mut state = Snapshots::default();
    state.pending[TREE] = Some(Instant::now() + QUERY_WAIT);
    state.event(&json!({"event":"workspace-closed", "workspace":1})).unwrap();
    state.answer(TREE, tree()).unwrap();
    assert!(state.views[TREE].is_none());
    assert!(state.dirty[TREE]);
    // The worker clears dirty when it issues the replacement snapshot.
    state.dirty[TREE] = false;
    state.answer(TREE, tree()).unwrap();
    assert!(state.views[TREE].is_some());
}

#[test]
fn screen_replacement_keeps_new_children_and_revision_gaps_invalidate() {
    let mut state = Snapshots::default();
    state.views[TREE] = Some(Arc::new(tree()));
    state
        .event(&json!({"event":"screen-changed", "workspace":1,"screen":2,
        "workspace_revision":4,"entity":{"id":2,"panes":[{"id":8,"tabs":[]}]}}))
        .unwrap();
    let snapshot = state.views[TREE].as_ref().unwrap();
    assert_eq!(snapshot["data"]["workspaces"][0]["screens"][0]["panes"][0]["id"], 8);
    state.event(&json!({"event":"workspace-closed", "workspace":1,"workspace_revision":6})).unwrap();
    assert!(state.views[TREE].is_none());
}

#[test]
fn old_delta_cannot_restore_data_from_before_the_snapshot() {
    let mut original = tree();
    original["data"]["workspace_revision"] = json!(10);
    let mut updated = original.clone();
    apply_delta(
        &mut updated,
        &json!({"event":"workspace-changed", "workspace":1,
        "workspace_revision":9,"entity":{"id":1,"key":"old","screens":[]}}),
    )
    .unwrap();
    assert_eq!(updated, original);
}

#[test]
fn snapshot_revision_is_a_floor_but_new_transaction_deltas_all_apply() {
    let mut state = Snapshots::default();
    state.answer(TREE, tree()).unwrap();
    state.event(&json!({"event":"workspace-closed", "workspace":1,"workspace_revision":3})).unwrap();
    assert_eq!(state.views[TREE].as_ref().unwrap()["data"]["workspaces"].as_array().unwrap().len(), 1);
    for surface in [4, 5] {
        state
            .event(&json!({"event":"tab-changed", "workspace":1,"screen":2,"pane":3,"surface":surface,
            "workspace_revision":4,"entity":{"surface":surface,"cwd":"/new"}}))
            .unwrap();
    }
    let tabs =
        &state.views[TREE].as_ref().unwrap()["data"]["workspaces"][0]["screens"][0]["panes"][0]["tabs"];
    assert!(tabs.as_array().unwrap().iter().all(|tab| tab["cwd"] == "/new"));
}

#[test]
fn a_failed_snapshot_never_becomes_an_authorization_view() {
    let mut state = Snapshots::default();
    assert!(state.answer(TREE, json!({"ok":false,"data":{"workspaces":[{"key":"other"}]}})).is_err());
    assert!(state.answer(PERSONAL, json!({"ok":true,"data":{"groups":[]}})).is_err());
    assert!(state.answer(LAYOUT, json!({"type":"error","error":{"code":"unavailable"}})).is_ok());
    assert!(state.views.iter().all(Option::is_none));
}

#[test]
fn optional_layout_errors_preserve_other_snapshots_without_immediate_retry() {
    let mut state = Snapshots::default();
    state.answer(TREE, tree()).unwrap();
    state.answer(PERSONAL, json!({"ok":true,"data":{"groups":[],"workspaces":[]}})).unwrap();
    for error in [
        json!({"code":"operation.unsupported"}),
        json!("unknown variant `sidebar_layout.get`, expected a known operation"),
        json!({"code":"unavailable", "message":"temporarily unavailable"}),
        json!("permission denied"),
    ] {
        state.answer(LAYOUT, json!({"error":error})).unwrap();
        assert!(state.views[TREE].is_some());
        assert!(state.views[PERSONAL].is_some());
        assert!(state.views[LAYOUT].is_none());
        assert!(!state.dirty[LAYOUT]);
    }
}

#[tokio::test]
async fn idle_probes_retry_transient_layout_errors_without_restarting_other_views() {
    for (failure, retry) in [
        (json!({"error":{"code":"unavailable"}}), true),
        (json!({"result":{"sections":"malformed"}}), true),
        (json!({"error":{"code":"operation.unsupported"}}), false),
        (json!({"error":"unknown variant `sidebar_layout.get`, expected a known operation"}), false),
    ] {
        let directory = tempfile::tempdir().unwrap();
        let socket = directory.path().join("daemon.sock");
        let listener = tokio::net::UnixListener::bind(&socket).unwrap();
        let published = Arc::new(Published::new());
        // These sessions model a reader that asked for the tree (see `tree_wanted`).
        published.want_tree();
        let observed = Arc::clone(&published);
        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let (read, mut write) = stream.into_split();
            let mut lines = BufReader::new(read).lines();
            let (mut trees, mut personals, mut layouts, mut probes) = (0, 0, 0, 0);
            while let Some(line) = lines.next_line().await.unwrap() {
                let request: Value = serde_json::from_str(&line).unwrap();
                let mut response = json!({"id":request["id"],"ok":true});
                match request["id"].as_str().unwrap() {
                    "cache-tree" => {
                        trees += 1;
                        assert_eq!(trees, 1, "layout failure must not restart the tree");
                        response["data"] = tree()["data"].clone();
                    }
                    "cache-personal" => {
                        personals += 1;
                        assert_eq!(personals, 1);
                        response["data"] = json!({"groups":[],"workspaces":[]});
                    }
                    "cache-layout" => {
                        layouts += 1;
                        assert!(layouts <= probes + 1, "no layout retry before the idle probe");
                        if layouts < 3 {
                            response = failure.clone();
                            response["id"] = request["id"].clone();
                        } else {
                            response["result"] = json!({"sections":[]});
                        }
                    }
                    "cache-probe" => {
                        probes += 1;
                        let views = observed.views.lock().unwrap();
                        assert!(views[TREE].is_some());
                        assert!(views[PERSONAL].is_some());
                        assert!(views[LAYOUT].is_none());
                    }
                    "cache-hello" | "cache-subscribe" => {}
                    _ => panic!("unexpected request: {request}"),
                }
                write.write_all(format!("{response}\n").as_bytes()).await.unwrap();
                if (retry && layouts == 3) || (!retry && probes == 2) {
                    assert_eq!(layouts, if retry { 3 } else { 1 });
                    return;
                }
            }
            panic!("cache disconnected before optional layout recovery");
        });
        let result = tokio::time::timeout(
            Duration::from_secs(2),
            session_with_probe(&socket, &published, 0, Duration::from_millis(10), QUERY_WAIT),
        )
        .await;
        if result.is_err() {
            server.abort();
        }
        assert!(result.expect("idle layout recovery must be bounded").is_err());
        server.await.unwrap();
        let views = published.views.lock().unwrap();
        assert!(views[TREE].is_some());
        assert!(views[PERSONAL].is_some());
        assert_eq!(views[LAYOUT].is_some(), retry);
    }
}

#[tokio::test]
async fn transient_snapshot_failure_ends_session_and_next_session_recovers() {
    let directory = tempfile::tempdir().unwrap();
    let socket = directory.path().join("daemon.sock");
    let listener = tokio::net::UnixListener::bind(&socket).unwrap();
    let published = Published::new();
    // These sessions model a reader that asked for the tree (see `tree_wanted`).
    published.want_tree();
    let server = tokio::spawn(async move {
        for fail in [true, false] {
            let (stream, _) = listener.accept().await.unwrap();
            let (read, mut write) = stream.into_split();
            let mut lines = BufReader::new(read).lines();
            while let Some(line) = lines.next_line().await.unwrap() {
                let request: Value = serde_json::from_str(&line).unwrap();
                let mut response = json!({"id":request["id"],"ok":true,"data":{}});
                match request["id"].as_str().unwrap() {
                    "cache-tree" if fail => response["ok"] = json!(false),
                    "cache-tree" => {
                        response["data"] = tree()["data"].clone();
                    }
                    "cache-personal" => response["data"] = json!({"groups":[],"workspaces":[]}),
                    "cache-layout" => response["error"] = json!({"code":"operation.unsupported"}),
                    _ => {}
                }
                if write.write_all(format!("{response}\n").as_bytes()).await.is_err() {
                    break;
                }
                if request["id"] == "cache-tree" && fail {
                    // Keep the peer alive: only the cache recognizing this
                    // failure should end the connection, not fake EOF.
                    while lines.next_line().await.unwrap().is_some() {}
                    break;
                }
                if request["id"] == "cache-layout" {
                    return;
                }
            }
        }
    });
    // A failure exits the subscription, so the owner enters its existing
    // reconnect backoff. The next session can publish without any event.
    let failed = tokio::time::timeout(Duration::from_secs(1), session(&socket, &published, 0)).await.unwrap();
    assert!(failed.is_err());
    assert!(published.views.lock().unwrap()[TREE].is_none());
    let recovered = tokio::time::timeout(QUERY_WAIT, session(&socket, &published, 0)).await.unwrap();
    assert!(recovered.is_err()); // fake daemon closes after its last answer
    {
        let views = published.views.lock().unwrap();
        assert!(views[TREE].is_some());
        assert!(views[PERSONAL].is_some());
        assert!(views[LAYOUT].is_none());
    }
    server.await.unwrap();
}

#[tokio::test]
async fn idle_subscription_probe_expires_a_hung_socket() {
    let directory = tempfile::tempdir().unwrap();
    let socket = directory.path().join("daemon.sock");
    let listener = tokio::net::UnixListener::bind(&socket).unwrap();
    let published = Published::new();
    // These sessions model a reader that asked for the tree (see `tree_wanted`).
    published.want_tree();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (read, mut write) = stream.into_split();
        let mut lines = BufReader::new(read).lines();
        while let Some(line) = lines.next_line().await.unwrap() {
            let request: Value = serde_json::from_str(&line).unwrap();
            let response = match request["id"].as_str().unwrap() {
                "cache-hello" | "cache-subscribe" => json!({"id":request["id"],"ok":true}),
                "cache-tree" => json!({"id":"cache-tree","ok":true,"data":tree()["data"]}),
                "cache-personal" => {
                    json!({"id":"cache-personal","ok":true,"data":{"groups":[],"workspaces":[]}})
                }
                "cache-layout" => json!({"id":"cache-layout","error":{"code":"operation.unsupported"}}),
                // A half-open peer accepts the probe but never replies.
                "cache-probe" => continue,
                _ => panic!("unexpected request: {request}"),
            };
            write.write_all(format!("{response}\n").as_bytes()).await.unwrap();
        }
    });

    let result = tokio::time::timeout(
        Duration::from_secs(1),
        session_with_probe(&socket, &published, 0, Duration::from_millis(10), Duration::from_millis(10)),
    )
    .await
    .unwrap();
    assert!(result.is_err(), "a missing probe reply must reconnect");
    server.await.unwrap();
}

#[test]
fn registry_replacement_refuses_old_authority() {
    let mut state = Snapshots {
        views: [Some(Arc::new(tree())), Some(Arc::new(json!({}))), Some(Arc::new(json!({})))],
        ..Default::default()
    };
    state
        .event(&json!({"event":"workspace-closed", "workspace":1,"registry_id":"other", "generation":1}))
        .unwrap();
    assert!(state.views.iter().all(Option::is_none));
}

/// What the lazy-tree fake daemon was asked for, across every connection the cache made.
#[derive(Default)]
struct Asked {
    connections: std::sync::atomic::AtomicUsize,
    trees: std::sync::atomic::AtomicUsize,
    personals: std::sync::atomic::AtomicUsize,
    layouts: std::sync::atomic::AtomicUsize,
}

impl Asked {
    fn get(counter: &std::sync::atomic::AtomicUsize) -> usize {
        counter.load(Ordering::SeqCst)
    }
}

/// A daemon that answers every cache snapshot (the Nth tree carries workspace_revision N*100, after 50 ms so
/// askers pile up) and forwards each pushed event to the connection that is open.
fn lazy_tree_daemon() -> (tempfile::TempDir, PathBuf, Arc<Asked>, tokio::sync::mpsc::UnboundedSender<Value>) {
    let directory = tempfile::tempdir().unwrap();
    let socket = directory.path().join("daemon.sock");
    let listener = tokio::net::UnixListener::bind(&socket).unwrap();
    let asked = Arc::new(Asked::default());
    let counts = Arc::clone(&asked);
    let (events, mut pushed) = tokio::sync::mpsc::unbounded_channel::<Value>();
    tokio::spawn(async move {
        loop {
            let (stream, _) = listener.accept().await.unwrap();
            counts.connections.fetch_add(1, Ordering::SeqCst);
            let (read, mut write) = stream.into_split();
            let mut lines = BufReader::new(read).lines();
            loop {
                let out = tokio::select! {
                    line = lines.next_line() => {
                        let Ok(Some(line)) = line else { break };
                        let request: Value = serde_json::from_str(&line).unwrap();
                        let mut response = json!({"id":request["id"],"ok":true});
                        match request["id"].as_str().unwrap() {
                            "cache-tree" => {
                                let n = counts.trees.fetch_add(1, Ordering::SeqCst) + 1;
                                tokio::time::sleep(Duration::from_millis(50)).await;
                                response["data"] = tree()["data"].clone();
                                response["data"]["workspace_revision"] = json!(n * 100);
                            }
                            "cache-personal" => {
                                counts.personals.fetch_add(1, Ordering::SeqCst);
                                response["data"] = json!({"groups":[],"workspaces":[]});
                            }
                            "cache-layout" => {
                                counts.layouts.fetch_add(1, Ordering::SeqCst);
                                response = json!({"id":"cache-layout","result":{"sections":[]}});
                            }
                            _ => {}
                        }
                        response
                    }
                    Some(event) = pushed.recv() => event,
                };
                if write.write_all(format!("{out}\n").as_bytes()).await.is_err() {
                    break;
                }
            }
        }
    });
    (directory, socket, asked, events)
}

async fn until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while !done() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
}

#[tokio::test]
async fn no_reader_no_tree_fetch_after_start_tree_changed_or_restart() {
    let (_dir, socket, asked, events) = lazy_tree_daemon();
    let cache = WorkspaceCache::start(socket);
    cache.wait_for(false, true, true).await;
    assert!(cache.personal().is_some() && cache.layout().is_some());
    // A tree-changed refreshes layout (it authorizes against the tree) but not the tree nobody asked for.
    events.send(json!({"event":"tree-changed"})).unwrap();
    until("layout refetch after tree-changed", || Asked::get(&asked.layouts) == 2).await;
    // A restart (every mutation's invalidation) reconnects and refetches the small views only.
    cache.invalidate();
    until("restart", || Asked::get(&asked.personals) == 2 && Asked::get(&asked.layouts) == 3).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(Asked::get(&asked.connections), 2);
    assert_eq!(Asked::get(&asked.trees), 0, "the tree was fetched with no reader");
    assert!(cache.tree().is_none());
    // The first reader fetches it.
    cache.wait_for(true, false, false).await;
    assert_eq!(cache.tree().unwrap()["data"]["workspace_revision"], 100);
    assert_eq!(Asked::get(&asked.trees), 1);
}

#[tokio::test]
async fn concurrent_readers_share_one_tree_fetch() {
    let (_dir, socket, asked, _events) = lazy_tree_daemon();
    let cache = WorkspaceCache::start(socket);
    cache.wait_for(false, true, true).await;
    let readers: Vec<_> = (0..16)
        .map(|_| {
            let cache = cache.clone();
            tokio::spawn(async move {
                cache.wait_for(true, false, false).await;
                cache.tree().map(|tree| tree["data"]["workspace_revision"].clone())
            })
        })
        .collect();
    for reader in readers {
        assert_eq!(reader.await.unwrap(), Some(json!(100)));
    }
    assert_eq!(Asked::get(&asked.trees), 1, "16 readers must share one fetch");
}

#[tokio::test]
async fn a_reader_after_tree_changed_gets_the_fresh_tree() {
    let (_dir, socket, asked, events) = lazy_tree_daemon();
    let cache = WorkspaceCache::start(socket);
    cache.wait_for(true, false, false).await;
    assert_eq!(cache.tree().unwrap()["data"]["workspace_revision"], 100);
    events.send(json!({"event":"tree-changed"})).unwrap();
    until("tree marked stale", || cache.tree().is_none()).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(Asked::get(&asked.trees), 1, "a stale tree waits for a reader");
    cache.wait_for(true, false, false).await;
    assert_eq!(cache.tree().unwrap()["data"]["workspace_revision"], 200);
    assert_eq!(Asked::get(&asked.trees), 2);
}
