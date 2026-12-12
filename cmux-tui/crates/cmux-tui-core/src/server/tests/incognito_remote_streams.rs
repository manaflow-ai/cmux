//! A remote device's open `cmux.protocol/2` streams leave incognito workspaces
//! out item by item (`incognito_stream.rs`, #31210): one that turns incognito
//! while the stream is open, one created between its commit and its tree
//! event, a new tab or terminal of one already hidden, and the fail-closed
//! view's recovery.

use super::super::*;
use super::{app, create, drain, nested_in, objects_of, own_session_mux, phone, v2};

/// Finding 1 of the second review of #75512: a stream a phone opened before a
/// workspace turned incognito never carries it. `session.events` and the
/// journal leave its rows out item by item and keep sending the normal
/// workspaces' changes; a rendered sidebar, which cannot leave a row out,
/// ends before its next frame.
#[test]
fn a_remote_devices_open_streams_never_carry_a_workspace_that_turns_incognito() {
    let mux = test_mux();
    mux.configure_sidebar_plugin(Some(SidebarPluginOptions {
        command: vec!["/bin/cat".to_string()],
        cwd: None,
    }));
    let app = app(&mux);
    let normal = create(&mux, &app, "normal-space", false);
    let ensured = v2(&mux, &app, "sidebar_view.ensure", json!({"cols": 20, "rows": 4}), "ensure");
    assert_eq!(ensured["ok"], true, "{ensured}");
    let sidebar = ensured["result"]["value"]["id"].as_str().unwrap().to_string();
    let phone = phone(&mux);
    let open = |operation: &str, stream: &str, extra: Value| {
        let mut params = json!({"machine": "current", "session": "current", "stream_id": stream});
        params.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        let request = resource_request(&format!("open-{operation}"), operation, params, None);
        assert!(handle_connection_message(&mux, phone.0, &request, &phone.1, &phone.3));
    };
    let events = "stream_00000000000000000000000000000071";
    let journal = "stream_00000000000000000000000000000072";
    let rendered = "stream_00000000000000000000000000000073";
    open("session.events", events, json!({}));
    open("session.journal.subscribe", journal, json!({"follow": true}));
    open("sidebar_view.attach", rendered, json!({"sidebar_view": sidebar}));
    let opened = drain(&phone.2, Duration::from_millis(300));
    for operation in ["session.events", "session.journal.subscribe", "sidebar_view.attach"] {
        let reply = opened.iter().find(|line| line["id"] == format!("open-{operation}"));
        assert!(reply.is_some_and(|reply| reply["ok"] == true), "{operation}: {opened:?}");
    }
    // The Mac opens an incognito workspace with a pane, then a normal one.
    let private = create(&mux, &app, "private-space", true);
    let made = v2(&mux, &app, "pane.create", json!({"workspace": private}), "private-pane");
    assert_eq!(made["ok"], true, "{made}");
    let secrets = objects_of(&mux, &app, &private);
    let later = create(&mux, &app, "later-space", false);
    let renamed =
        v2(&mux, &app, "workspace.rename", json!({"workspace": normal, "name": "renamed"}), "rn");
    assert_eq!(renamed["ok"], true, "{renamed}");
    // The sidebar program draws again.
    mux.sidebar_plugin_surface().expect("the sidebar program").write_bytes(b"x\n").unwrap();
    let lines = drain(&phone.2, Duration::from_millis(1500));
    let text = serde_json::to_string(&lines).unwrap();
    for secret in &secrets {
        assert!(!text.contains(secret.as_str()), "a stream named {secret}: {text}");
    }
    assert!(!text.contains("private-space"), "a stream named the incognito workspace: {text}");
    let on = |stream: &'static str| lines.iter().filter(move |line| line["stream_id"] == stream);
    assert!(on(events).any(|line| line.to_string().contains(&later)), "no later change: {text}");
    assert!(on(events).any(|line| line.to_string().contains("renamed")), "no rename: {text}");
    let end = on(rendered).find(|line| line["type"] == "stream_end");
    assert!(end.is_some_and(|end| end["reason"] == "closed"), "the sidebar kept going: {text}");
    mux.shutdown();
}

/// A stream reads its pages on its own reader, without the registry lock, so it can read a
/// new incognito workspace's rows after the create committed and before the workspace reached
/// the tree (its tree revision has not moved yet). The create noted the workspace first, so
/// the stream's filter reads its hidden set again, and that read waits for the creator.
#[test]
fn a_stream_that_reads_a_new_incognito_workspace_before_its_tree_event_leaves_it_out() {
    let root = std::env::temp_dir()
        .join(format!("cmux-incognito-race-{}", crate::workspace_registry::new_uuid_v4()));
    let registry =
        crate::workspace_registry::WorkspaceRegistry::open(&root, "incognito-race").unwrap();
    let mux = Mux::from_workspace_registry(
        "incognito-race".to_owned(),
        SurfaceOptions::default(),
        registry,
        crate::mux::ProviderWorkspaceState::default(),
        true,
    )
    .unwrap();
    let app = app(&mux);
    create(&mux, &app, "normal-space", false);
    let phone = phone(&mux);
    let mut filter = crate::server::incognito_remote::StreamFilter::start(&mux, phone.0);
    assert!(filter.remote());
    // The filter read its view while no workspace was incognito.
    filter.prune(&mux, &mut json!({}));
    let (reader, generation) = mux.resource_event_reader().unwrap().expect("an on-disk reader");
    let (read_tx, read_rx) = std::sync::mpsc::channel::<bool>();
    let (item_tx, item_rx) = std::sync::mpsc::channel::<Value>();
    let item_rx = Arc::new(Mutex::new(item_rx));
    // What the hook saw: the page carried the new workspace, and an item that came before the
    // tree event.
    let seen = Arc::new(Mutex::new(None::<(bool, Option<Value>)>));
    let worker_mux = mux.clone();
    let (hook_rx, hook_seen) = (item_rx.clone(), seen.clone());
    mux.set_workspace_committed_hook_for_test(move || {
        std::thread::spawn(move || {
            let page = reader.resource_events_after(&generation, 0).unwrap();
            let changes = page.batches.iter().flat_map(|batch| {
                batch.changes.as_array().cloned().unwrap_or_default().into_iter()
            });
            let mut item = json!({"kind": "delta", "changes": changes.collect::<Vec<_>>()});
            let _ = read_tx.send(item.to_string().contains("private-space"));
            filter.prune(&worker_mux, &mut item);
            let _ = item_tx.send(item);
        });
        // The rows were read while this creator holds the registry lock. The filter waits for
        // it, so no item comes before the tree event.
        let carried = read_rx.recv().unwrap_or(false);
        let early = hook_rx.lock().unwrap().recv_timeout(Duration::from_millis(300)).ok();
        *hook_seen.lock().unwrap() = Some((carried, early));
    });
    let private = create(&mux, &app, "private-space", true);
    let (carried, early) = seen.lock().unwrap().take().expect("the hook did not run");
    assert!(carried, "the page read before the tree event did not carry the new workspace");
    assert!(early.is_none(), "the filter answered before the create's tree event: {early:?}");
    let item = item_rx.lock().unwrap().recv_timeout(Duration::from_secs(10)).expect("the item");
    let text = item.to_string();
    assert!(!text.contains(&private), "the item named the incognito workspace: {text}");
    assert!(!text.contains("private-space"), "the item named the incognito workspace: {text}");
    assert!(text.contains("normal-space"), "the item lost the normal workspace: {text}");
    mux.shutdown();
    let _ = std::fs::remove_dir_all(&root);
}

/// A new tab, or a new pane, in an incognito workspace already hidden notes no new incognito
/// id, and a live stream reads the committed rows on its own reader while its view can still be
/// the one it read before they existed, its tree revision not moved yet (`settle_for_test`
/// holds the view there). The tab row names its hidden pane (a new pane row its hidden screen),
/// so the filter learns the new object from the item, and the terminal row, which names only
/// the new tab (with the terminal's title and folder), is left out too.
#[test]
fn a_new_tab_in_a_hidden_workspace_read_with_the_view_from_before_it_is_left_out() {
    let mux = test_mux();
    let app = app(&mux);
    let normal = create(&mux, &app, "normal-space", false);
    let made = v2(&mux, &app, "pane.create", json!({"workspace": normal}), "normal-pane");
    assert_eq!(made["ok"], true, "{made}");
    let normal_pane = nested_in(&mux, &app, &normal)["pane"].clone();
    let private = create(&mux, &app, "private-space", true);
    let made = v2(&mux, &app, "pane.create", json!({"workspace": private}), "private-pane");
    assert_eq!(made["ok"], true, "{made}");
    let pane = nested_in(&mux, &app, &private)["pane"].clone();
    let phone = phone(&mux);
    // Other tests note workspaces in this process too, which makes the filter read its view
    // again: a round counts only when nothing was noted meanwhile.
    for (operation, params) in [
        ("tab.create_terminal", json!({"pane": pane})),
        ("pane.create", json!({"workspace": private})),
    ] {
        let judged = (0..20).any(|round| {
            let mut filter = crate::server::incognito_remote::StreamFilter::start(&mux, phone.0);
            // The stream's view, read before the new objects existed.
            assert!(filter.hides_a_workspace(&mux), "the incognito workspace is not hidden");
            let before = objects_of(&mux, &app, &private);
            let normal_before = objects_of(&mux, &app, &normal);
            let head = mux.resource_events_after(0).unwrap().head_revision;
            let key = format!("{operation}-{round}");
            let made = v2(&mux, &app, operation, params.clone(), &key);
            assert_eq!(made["ok"], true, "{operation}: {made}");
            // In the same page, a tab of the normal workspace: it stays.
            let params = json!({"pane": normal_pane});
            let made = v2(&mux, &app, "tab.create_terminal", params, &format!("normal-{key}"));
            assert_eq!(made["ok"], true, "{operation}: {made}");
            let normal_new: Vec<String> = objects_of(&mux, &app, &normal)
                .into_iter()
                .filter(|id| !normal_before.contains(id))
                .collect();
            assert!(normal_new.len() >= 2, "{operation}: no normal tab: {normal_new:?}");
            // As between the commit and the tree event: the view's revision is the tree's.
            filter.settle_for_test(&mux);
            let page = mux.resource_events_after(head).unwrap();
            let changes = page.batches.iter().flat_map(|batch| {
                batch.changes.as_array().cloned().unwrap_or_default().into_iter()
            });
            let mut item = json!({"kind": "delta", "changes": changes.collect::<Vec<_>>()});
            let raw = item.to_string();
            let new: Vec<String> = objects_of(&mux, &app, &private)
                .into_iter()
                .filter(|id| !before.contains(id))
                .collect();
            assert!(new.iter().any(|id| id.starts_with("term_")), "{operation}: no new terminal");
            for id in &new {
                assert!(raw.contains(id.as_str()), "{operation}: the page lacks {id}: {raw}");
            }
            let reads = filter.reads_for_test();
            filter.prune(&mux, &mut item);
            if filter.reads_for_test() != reads {
                return false;
            }
            let text = item.to_string();
            for id in &new {
                assert!(!text.contains(id.as_str()), "{operation}: the item named {id}: {text}");
            }
            for id in &normal_new {
                assert!(raw.contains(id.as_str()), "{operation}: the page lacks {id}: {raw}");
                assert!(text.contains(id.as_str()), "{operation}: the item lost {id}: {text}");
            }
            // The terminal's own live record names only its tab, as `session.events` sends it.
            let terminal = new.iter().find(|id| id.starts_with("term_")).unwrap();
            let tab = new.iter().find(|id| id.starts_with("tab_")).unwrap();
            let mut live = json!({"kind": "delta", "changes": [{
                "kind": "upsert", "sequence": 0, "resource": "terminal", "id": terminal,
                "value": {"tab_id": tab, "title": "private title"},
            }]});
            filter.prune(&mux, &mut live);
            assert_eq!(live["changes"], json!([]), "{operation}: the live record went out: {live}");
            filter.reads_for_test() == reads
        });
        assert!(judged, "{operation}: other tests kept noting workspaces");
    }
    mux.shutdown();
}

/// A failed read of the incognito workspaces hides every object (fail closed). What the
/// stream sees meanwhile is not learned as hidden: once the registry answers again, a normal
/// workspace's tab and terminal show again.
#[test]
fn a_remote_devices_stream_shows_a_normal_workspace_again_after_a_failed_read() {
    let mux = own_session_mux("incognito-failed-read-stream");
    let app = app(&mux);
    let normal = create(&mux, &app, "normal-space", false);
    let made = v2(&mux, &app, "pane.create", json!({"workspace": normal}), "normal-pane");
    assert_eq!(made["ok"], true, "{made}");
    create(&mux, &app, "private-space", true);
    let objects = nested_in(&mux, &app, &normal);
    let (pane, tab, terminal) = (&objects["pane"], &objects["tab"], &objects["terminal"]);
    let rows = json!({"kind": "delta", "changes": [
        {"kind": "upsert", "sequence": 0, "resource": "tab", "id": tab,
         "value": {"pane_id": pane, "title": "normal tab"}},
        {"kind": "upsert", "sequence": 1, "resource": "terminal", "id": terminal,
         "value": {"tab_id": tab, "tab_ids": [tab], "title": "normal title"}},
    ]});
    let phone = phone(&mux);
    let mut filter = crate::server::incognito_remote::StreamFilter::start(&mux, phone.0);
    crate::server::incognito_remote::fail_ephemeral_reads_for_test(&mux, true);
    assert!(filter.hides_a_workspace(&mux), "a failed read hides every workspace");
    let mut during = rows.clone();
    filter.prune(&mux, &mut during);
    crate::server::incognito_remote::fail_ephemeral_reads_for_test(&mux, false);
    assert_eq!(during["changes"], json!([]), "a failed read showed a row: {during}");
    // The registry answers again; the tree moves, so the stream reads its view again.
    let renamed =
        v2(&mux, &app, "workspace.rename", json!({"workspace": normal, "name": "back"}), "rn");
    assert_eq!(renamed["ok"], true, "{renamed}");
    let mut after = rows.clone();
    filter.prune(&mux, &mut after);
    assert_eq!(after["changes"], rows["changes"], "the normal workspace stayed hidden: {after}");
    mux.shutdown();
}

/// With no live workspace hidden, a moved tree (a rename, a title, a new tab) costs a remote
/// device's stream no read of the hidden set, even once a saved group was noted incognito
/// (kept for the life of the process): only a new note can hide something more.
#[test]
fn a_remote_devices_stream_reads_nothing_when_the_tree_moves_and_no_workspace_is_hidden() {
    let mux = test_mux();
    let app = app(&mux);
    let normal = create(&mux, &app, "normal-space", false);
    crate::state::store::note_incognito_saved(&format!(
        "saved-{}",
        crate::workspace_registry::new_uuid_v4()
    ));
    let phone = phone(&mux);
    let mut filter = crate::server::incognito_remote::StreamFilter::start(&mux, phone.0);
    // Other tests note workspaces in this process too: a round counts only when nothing was
    // noted meanwhile.
    for round in 0..20 {
        filter.prune(&mux, &mut json!({}));
        assert!(!filter.hides_a_workspace(&mux));
        let (generation, reads) =
            (crate::state::store::incognito_generation(), filter.reads_for_test());
        let renamed = v2(
            &mux,
            &app,
            "workspace.rename",
            json!({"workspace": normal, "name": format!("renamed-{round}")}),
            &format!("rename-{round}"),
        );
        assert_eq!(renamed["ok"], true, "{renamed}");
        filter.prune(&mux, &mut json!({}));
        if crate::state::store::incognito_generation() == generation {
            assert_eq!(filter.reads_for_test(), reads, "a moved tree read the hidden set");
            mux.shutdown();
            return;
        }
    }
    panic!("other tests kept noting workspaces");
}
