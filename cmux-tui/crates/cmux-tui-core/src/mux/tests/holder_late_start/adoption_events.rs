//! What a terminal that re-attaches after a start tells the daemon's clients.
//!
//! A start re-attaches each terminal the last daemon left, one after another, after it
//! answers its clients. A terminal that re-attaches goes from `adopting` to `running` in
//! the `terminal_state` of each tab that shows it. That is a change of those tabs: each
//! sends its `tab-changed`, and none sends `tree-changed`, which makes a delta client (the
//! Mac app) read the whole tree again. With `tree-changed` a session of 1,488 workspaces
//! was read whole 1 to 7 more times after each update, 6.9 MB each time.
//!
//! The tests count the events the mux sends, for a session of 1 terminal and of 4. They
//! use the stand-in holder of the parent module, which answers when the test says so, so
//! each terminal re-attaches while a subscriber listens.

use super::*;

/// The id and the incarnation of each terminal of a session with `count` terminals. The
/// first two are `TERMINAL` and `SECOND_TERMINAL`.
fn terminal_ids(count: usize) -> Vec<(String, String)> {
    (0x02b..)
        .take(count)
        .map(|last: u32| {
            (
                format!("00000000000040008000000000000{last:03x}"),
                format!("10000000000040008000000000000{last:03x}"),
            )
        })
        .collect()
}

/// The tree events the mux sent since the last read.
#[derive(Default)]
struct TreeEvents {
    /// How many `tree-changed`.
    tree_changed: usize,
    /// For each `tab-changed`, its tab and the `terminal_state` it carries.
    tabs: Vec<(String, String)>,
    /// The workspace of each `workspace-presentation-changed`.
    workspaces: Vec<WorkspaceId>,
}

fn tree_events(events: &MuxEventReceiver) -> TreeEvents {
    let mut sent = TreeEvents::default();
    for event in events.try_iter() {
        match event {
            MuxEvent::TreeChanged => sent.tree_changed += 1,
            MuxEvent::WorkspacePresentationChanged(workspace) => sent.workspaces.push(workspace),
            MuxEvent::TreeDelta(delta) if delta.kind == TreeDeltaKind::TabChanged => {
                let text = |key: &str| {
                    delta.entity.get(key).and_then(Value::as_str).unwrap_or_default().to_string()
                };
                sent.tabs.push((text("tab_resource_id"), text("terminal_state")));
            }
            _ => {}
        }
    }
    sent
}

/// A session of `count` terminals, each launched as `launch_spec`, whose holder answers
/// after the start: what the re-attach sent, after the checks every re-attach must pass (no
/// `tree-changed`, and one `tab-changed` for each tab, saying its terminal runs), and whether
/// the tree then says the workspace is a recovery workspace.
fn reattach(name: &'static str, count: usize, launch_spec: &Value) -> (TreeEvents, bool) {
    let ids = terminal_ids(count);
    let named: Vec<(&str, &str)> = ids
        .iter()
        .map(|(terminal, incarnation)| (terminal.as_str(), incarnation.as_str()))
        .collect();
    let session = Session::with_terminals_launched_as(name, &named, launch_spec);
    let holder = session.holder();
    let clock = StepClock::new(STEP, AT_START);
    let mux = session.start(&clock).unwrap();
    clock.run(LATE_STEP, FAR);
    wait_until("the late thread waits for the holder", || clock.stands_in_a_wait());
    for (terminal, _) in &named {
        assert!(
            mux.terminal_is_pending(terminal),
            "terminal {terminal} of {count} must be adopting before the holder answers"
        );
    }

    // Subscribed after the start: what is read is what the re-attach sends.
    let events = mux.subscribe();
    let shells: Vec<KeptShell> = named.iter().map(|_| KeptShell::new()).collect();
    holder.order(Order::AnswerEach(
        shells.iter().zip(&named).map(|(shell, (terminal, _))| shell.listed_as(terminal)).collect(),
    ));
    wait_until("the late thread re-attaches the terminals", || session.late_work_done(&mux));
    for (terminal, _) in &named {
        assert!(
            !mux.terminal_is_pending(terminal),
            "terminal {terminal} of {count} must be re-attached"
        );
    }

    let sent = tree_events(&events);
    assert_eq!(
        sent.tree_changed, 0,
        "the re-attach of {count} terminals sent tree-changed, so a delta client reads the \
         whole tree again; its tab-changed events were {:?}",
        sent.tabs
    );
    for tab in (42u128..).take(count).map(restore_tab_id) {
        let states: Vec<&str> = sent
            .tabs
            .iter()
            .filter(|(id, _)| id == tab.as_str())
            .map(|(_, state)| state.as_str())
            .collect();
        assert_eq!(
            states,
            ["running"],
            "the tab-changed events of tab {tab} (of {count}): one, and it says the terminal runs"
        );
    }
    assert_eq!(
        sent.tabs.len(),
        count,
        "a tab-changed for a tab of no re-attached terminal: {:?}",
        sent.tabs
    );
    let recovered = mux.with_state(|state| {
        let workspace = state.workspaces.first().map(|workspace| workspace.id).unwrap();
        crate::tree_wire::workspace_presentation_changed_json(
            state,
            &mux.tree_decorations_in_state(state),
            workspace,
        )
        .and_then(|event| event.pointer("/entity/recovered").and_then(Value::as_bool))
        .unwrap()
    });
    session.end(mux, holder);
    (sent, recovered)
}

/// Each terminal that re-attaches sends one `tab-changed` for its tab, saying it runs, and
/// no `tree-changed`: 1 event for 1 terminal, 4 for 4. Nothing else about the tree changed,
/// so no workspace sends its entity.
#[test]
fn a_terminal_that_reattaches_sends_its_tab_and_no_tree_change() {
    let shell = serde_json::json!({"command":["/bin/sh"]});
    let (one, _) = reattach("holder-late-events-one", 1, &shell);
    let (four, recovered) = reattach("holder-late-events-four", 4, &shell);
    assert_eq!(
        (one.tabs.len(), four.tabs.len()),
        (1, 4),
        "tab-changed events for 1 terminal and for 4"
    );
    assert_eq!(
        (one.workspaces.len(), four.workspaces.len(), recovered),
        (0, 0, false),
        "(workspace entities sent for 1 terminal, for 4, the tree's `recovered`): these are \
         not recovered terminals"
    );
}

/// A workspace is a recovery workspace (`Workspace.recovered`) while every tab of it shows
/// a running recovered terminal. After a start it is not one until its last terminal
/// re-attaches: that re-attach changes the workspace's own entity, which no tab delta
/// carries, so the workspace sends it. Still no `tree-changed`.
#[test]
fn a_recovered_terminal_that_reattaches_also_sends_its_workspace() {
    let recovered_spec = serde_json::json!({"recovered_terminal": true});
    let (sent, recovered) = reattach("holder-late-events-recovered", 2, &recovered_spec);
    assert!(recovered, "after both recovered terminals re-attached the tree says `recovered`");
    assert_eq!(
        sent.workspaces.len(),
        2,
        "one workspace entity for each recovered terminal that re-attached: {:?}",
        sent.workspaces
    );
    assert!(
        sent.workspaces.windows(2).all(|pair| pair.first() == pair.last()),
        "each entity is of the one workspace that shows the terminals: {:?}",
        sent.workspaces
    );
}
