//! `workspace-label-v1`: the name a workspace's sidebar row shows, as its
//! frontend publishes it, reaches the tree and its deltas (mux/workspace_label.rs).

use super::*;
use crate::tree_wire::tree_json::{RowShape, workspaces_json};

/// The connection of the Mac publishing labels, and of a second Mac.
const MAC: u64 = 7;
const OTHER_MAC: u64 = 8;

/// The workspaces of the `workspace-presentation-changed` events sent since the last call,
/// and whether any tree delta (an ordered registry revision) went with them.
fn presentation_changed(events: &MuxEventReceiver) -> (Vec<WorkspaceId>, bool) {
    let mut changed = Vec::new();
    let mut delta = false;
    for event in std::iter::from_fn(|| events.try_recv().ok()) {
        match event {
            MuxEvent::WorkspacePresentationChanged(workspace) => changed.push(workspace),
            MuxEvent::TreeDelta(_) => delta = true,
            _ => {}
        }
    }
    (changed, delta)
}

fn listed_label(mux: &Mux, key: &str, shape: RowShape) -> Option<String> {
    let decorations = mux.tree_decorations();
    let state = mux.state.lock().unwrap();
    let mut tree = workspaces_json(&state, &decorations);
    let row = tree["workspaces"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|row| row["key"] == key)
        .expect("workspace listed");
    shape.apply(row);
    row.get("label").and_then(Value::as_str).map(str::to_owned)
}

#[test]
fn cmux_next_workspace_label_reaches_the_tree_and_sends_its_entity() {
    let mux = unique_test_mux("workspace-label");
    let created = mux.create_empty_workspace(None, None, None).unwrap();
    let key = created.key.clone();
    assert_eq!(listed_label(&mux, &key, RowShape::Full), None);
    let events = mux.subscribe();
    let before = mux.tree_revision();

    // A terminal-named workspace: the row shows the terminal's folder, not `workspace-N`.
    let (labeled, changed) =
        mux.set_workspace_label(MAC, None, Some(&key), Some("  cmux\nignored")).unwrap();
    assert_eq!(labeled, key);
    assert!(changed);
    assert_eq!(mux.workspace_label(&key).as_deref(), Some("cmux"));
    // In memory only: no registry revision, no ordered tree delta; the entity event alone.
    assert_eq!(presentation_changed(&events), (vec![created.workspace], false));
    assert_ne!(mux.tree_revision(), before, "list-workspaces-known must see the change");
    // The phone's slim rows keep it.
    for shape in [RowShape::Full, RowShape::OmitEmpty, RowShape::Slim, RowShape::Slim2] {
        assert_eq!(listed_label(&mux, &key, shape).as_deref(), Some("cmux"), "{shape:?}");
    }

    // The same label again sends nothing.
    assert!(!mux.set_workspace_label(MAC, None, Some(&key), Some("cmux")).unwrap().1);
    assert_eq!(presentation_changed(&events), (vec![], false));

    // The front tab changes: the label follows.
    assert!(mux.set_workspace_label(MAC, None, Some(&key), Some("Fix the login bug")).unwrap().1);
    assert_eq!(presentation_changed(&events).0, vec![created.workspace]);
    assert_eq!(listed_label(&mux, &key, RowShape::Slim).as_deref(), Some("Fix the login bug"));

    // A blank label clears it; slim rows then leave the field out.
    assert!(mux.set_workspace_label(MAC, None, Some(&key), Some(" \n ")).unwrap().1);
    assert_eq!(presentation_changed(&events).0, vec![created.workspace]);
    assert_eq!(listed_label(&mux, &key, RowShape::Slim), None);
    assert!(!mux.set_workspace_label(MAC, None, Some(&key), None).unwrap().1);
    assert_eq!(presentation_changed(&events), (vec![], false));
}

#[test]
fn cmux_next_workspace_label_refuses_unknown_workspaces_and_drops_closed_ones() {
    let mux = unique_test_mux("workspace-label-closed");
    assert!(mux.set_workspace_label(MAC, None, Some("no-such-key"), Some("x")).is_err());
    assert!(mux.set_workspace_label(MAC, None, None, Some("x")).is_err());
    let first = mux.create_empty_workspace(None, None, None).unwrap();
    let second = mux.create_empty_workspace(None, None, None).unwrap().key;
    mux.set_workspace_label(MAC, None, Some(&first.key), Some("one")).unwrap();
    assert!(mux.close_workspace_as(&Actor::Daemon, first.workspace));
    mux.set_workspace_label(MAC, None, Some(&second), Some("two")).unwrap();
    let labels = mux.workspace_labels_snapshot();
    assert_eq!(labels.get(&second).map(|held| held.label.as_str()), Some("two"));
    assert!(!labels.contains_key(&first.key), "a closed workspace's label is dropped");
}

#[test]
fn cmux_next_workspace_label_is_one_line_and_bounded() {
    use crate::mux::workspace_label::{MAX_WORKSPACE_LABEL_CHARS, clean_workspace_label};
    assert_eq!(clean_workspace_label(None), None);
    assert_eq!(clean_workspace_label(Some("   ")), None);
    assert_eq!(clean_workspace_label(Some("\n  vim foo.rs \nx")).as_deref(), Some("vim foo.rs"));
    let long = "é".repeat(MAX_WORKSPACE_LABEL_CHARS + 10);
    assert_eq!(
        clean_workspace_label(Some(&long)).unwrap().chars().count(),
        MAX_WORKSPACE_LABEL_CHARS
    );
}

/// A rename or a title change made elsewhere (the phone, the CLI) while the frontend that drew the row is
/// closed never leaves the old label showing: the tree leaves a stale label out until one is published again.
#[test]
fn cmux_next_workspace_label_goes_stale_on_a_rename_or_a_title() {
    let mux = unique_test_mux("workspace-label-stale");
    let key = mux.create_empty_workspace(None, None, None).unwrap().key;
    mux.set_workspace_label(MAC, None, Some(&key), Some("npm test")).unwrap();
    assert_eq!(listed_label(&mux, &key, RowShape::Slim).as_deref(), Some("npm test"));

    mux.rename_workspace_with_mutation(
        None,
        Some(&key),
        "Billing".into(),
        None,
        None,
        &WorkspaceMutation::daemon_local("workspace-label-test"),
    )
    .unwrap();
    assert_eq!(listed_label(&mux, &key, RowShape::Full), None);
    assert_eq!(mux.workspace_label(&key), None);
    // The frontend publishes the row's new name: shown again.
    assert!(mux.set_workspace_label(MAC, None, Some(&key), Some("Billing")).unwrap().1);
    assert_eq!(listed_label(&mux, &key, RowShape::Slim).as_deref(), Some("Billing"));

    mux.set_workspace_metadata(
        None,
        Some(&key),
        crate::workspace_registry::WorkspacePresentationUpdate {
            title: Some(Some("Release train".into())),
            ..Default::default()
        },
        None,
        None,
        &WorkspaceMutation::daemon_local("workspace-label-test"),
    )
    .unwrap();
    assert_eq!(listed_label(&mux, &key, RowShape::Full), None);
    // The same text published against the new title is a change.
    assert!(mux.set_workspace_label(MAC, None, Some(&key), Some("Billing")).unwrap().1);
    assert_eq!(listed_label(&mux, &key, RowShape::Full).as_deref(), Some("Billing"));
}

#[test]
fn cmux_next_workspace_label_has_one_publisher_and_leaves_with_it() {
    let mux = unique_test_mux("workspace-label-publisher");
    let created = mux.create_empty_workspace(None, None, None).unwrap();
    let key = created.key;
    let events = mux.subscribe();
    assert!(mux.set_workspace_label(MAC, None, Some(&key), Some("vim")).unwrap().1);
    let _ = presentation_changed(&events);

    // A second Mac that resolves the row differently is refused and sends
    // nothing, so the two never replace each other's label in a loop.
    assert!(!mux.set_workspace_label(OTHER_MAC, None, Some(&key), Some("zsh")).unwrap().1);
    assert!(!mux.set_workspace_label(OTHER_MAC, None, Some(&key), None).unwrap().1);
    assert_eq!(presentation_changed(&events), (Vec::new(), false));
    assert_eq!(listed_label(&mux, &key, RowShape::Slim).as_deref(), Some("vim"));

    // Another connection leaving takes nothing with it.
    mux.release_workspace_labels(OTHER_MAC);
    assert_eq!(presentation_changed(&events), (Vec::new(), false));

    // The publisher leaving drops its label (no name frozen on the phone),
    // tells the clients, and the Mac still attached may publish.
    mux.release_workspace_labels(MAC);
    assert_eq!(presentation_changed(&events), (vec![created.workspace], false));
    assert_eq!(listed_label(&mux, &key, RowShape::Slim), None);
    assert!(mux.set_workspace_label(OTHER_MAC, None, Some(&key), Some("zsh")).unwrap().1);
    assert_eq!(listed_label(&mux, &key, RowShape::Full).as_deref(), Some("zsh"));
}
