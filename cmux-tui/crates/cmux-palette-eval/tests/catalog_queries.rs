//! What the catalog's own palette rows rank first for the words people type
//! (`support/catalog.rs`): Screen Sharing for its phrases, and the daily commands for their
//! everyday queries.
//!
//! Cmd-Shift-P "share screen" once listed Share Screen with Chief (since removed) first and Screen
//! Sharing third: the Screen Sharing phrases were keywords only. They are its built-in aliases now, and a row's own
//! alias ranks it like the user's `palette.aliases`.

#[path = "support/catalog.rs"]
mod catalog;

use catalog::{ranked, ranked_rows};

fn top(query: &str, count: usize) -> Vec<String> {
    ranked(query).into_iter().take(count).collect()
}

#[test]
fn screen_sharing_is_first_for_its_phrases() {
    for query in ["share screen", "screen share", "vnc", "remote desktop", "screen sharing"] {
        for with_alias_table in [true, false] {
            let order: Vec<String> = ranked_rows(query, with_alias_table)
                .into_iter()
                .take(5)
                .map(|row| row.id)
                .collect();
            assert_eq!(
                order.first().map(String::as_str),
                Some("action:macScreen.open"),
                "{query:?} (alias table {with_alias_table}): {order:?}"
            );
        }
    }
}

/// Share Screen with Chief is gone (user 2026-11-20): "share screen" finds no Chief row at all.
#[test]
fn share_screen_finds_no_chief_screen_share_row() {
    let order = ranked("share screen");
    assert!(!order.iter().any(|id| id.starts_with("action:chief.screenShare.")), "{order:?}");
}

/// The everyday queries (the daily commands' titles and their short forms) and the row each
/// ranked first before word stems and the rows' own aliases. Each keeps it.
const COMMON: &[(&str, &str)] = &[
    ("new tab", "action:newTab.default"),
    ("split right", "action:splitRight"),
    ("split down", "action:splitDown"),
    ("split", "action:splitRight"),
    ("settings", "action:openSettings"),
    ("close tab", "action:closeTab"),
    ("close pane", "action:closePane"),
    ("close workspace", "action:closeWorkspace"),
    ("new window", "action:newWindow"),
    ("find", "action:find"),
    ("open folder", "action:openFolder"),
    ("rename tab", "action:renameTab"),
    ("rename workspace", "action:renameWorkspace"),
    ("toggle sidebar", "action:toggleSidebar"),
    ("new workspace", "action:newTab"),
    ("reopen closed", "action:reopenClosedWorkspace"),
    ("theme", "action:terminal.setTheme"),
    ("font", "action:terminal.increaseFontSize"),
    ("background", "action:appearance.changeBackground"),
    ("zoom", "action:zoomWindow"),
    ("check for updates", "action:palette.checkForUpdates"),
    ("keybindings", "action:keybindings.open"),
    ("reload configuration", "action:reloadConfiguration"),
    ("go to workspace", "action:goToWorkspace"),
    ("jump to unread", "action:jumpToUnread"),
    ("equalize splits", "action:equalizeSplits"),
    ("new agent chat", "action:palette.newAgentChat"),
    ("global search", "action:globalSearch"),
    ("recently closed", "action:recentlyClosed"),
    ("screen sharing", "action:macScreen.open"),
];

#[test]
fn the_common_queries_keep_their_first_row() {
    assert!(COMMON.len() >= 20);
    let changed: Vec<String> = COMMON
        .iter()
        .filter_map(|(query, want)| {
            let order = top(query, 3);
            (order.first().map(String::as_str) != Some(*want))
                .then(|| format!("{query:?}: want {want}, got {order:?}"))
        })
        .collect();
    assert!(changed.is_empty(), "{changed:#?}");
}

/// Restart cmux UI (Lawrence, 2026-12-03: "add cmd shift p restart cmux UI (which just restarts swift portion, but
/// ensures acpmux and cmux-tui dont die)"): Cmd-Shift-P finds the relaunch that keeps every session first, under its
/// own title, for the words a person types for it. The relaunch itself is proven live (scripts/cmux-next/restart-ui-live.py).
#[test]
fn restart_cmux_ui_is_first_for_its_words() {
    for query in [
        "restart cmux ui",
        "restart ui",
        "restart cmux",
        "restart app",
        "relaunch and keep sessions",
    ] {
        for with_alias_table in [true, false] {
            let order = ranked_rows(query, with_alias_table);
            let first = order.first().map(|row| (row.id.as_str(), row.title.as_str()));
            assert_eq!(
                first,
                Some(("action:relaunchKeepSessions", "Restart cmux UI")),
                "{query:?} (alias table {with_alias_table}): {:?}",
                order.iter().take(5).map(|row| &row.id).collect::<Vec<_>>()
            );
        }
    }
}

/// "top" means Move Workspace to Top (Lawrence 2026-12-03: "my intention is usually always 'move to
/// top'"). Cmd-Shift-P "remove from top" and "top" listed Add Workspace to Top/Remove from Top
/// first, a toggle of the sidebar's top rows that he read as "move to top section". The top rows
/// are dragged into and out of (Leo 2026-11-22), so that toggle is not a palette row; Move
/// Workspace to Top leads every "top" query, over Scroll to Top and the dock's edges.
#[test]
fn top_means_move_workspace_to_top() {
    for query in ["top", "to top", "move to top", "move workspace to top"] {
        let order = top(query, 5);
        assert_eq!(
            order.first().map(String::as_str),
            Some("action:palette.moveWorkspaceToTop"),
            "{query:?}: {order:?}"
        );
    }
    for query in ["top", "add to top", "remove from top"] {
        let order = ranked(query);
        assert!(!order.iter().any(|id| id == "action:workspace.toggleTop"), "{query:?}: {order:?}");
    }
}

/// "pin" is Pin Workspace, the way to keep a workspace at the top of the sidebar, ahead of the
/// tab, group and screen pins; "stick" and "keep" find it too.
#[test]
fn pin_means_pin_workspace() {
    for query in ["pin", "pin workspace", "stick"] {
        let order = top(query, 5);
        assert_eq!(
            order.first().map(String::as_str),
            Some("action:palette.toggleWorkspacePin"),
            "{query:?}: {order:?}"
        );
    }
    // "keep" is a keyword, not a whole-query alias: Pin Workspace is listed, not led.
    let keep = ranked("keep");
    assert!(keep.iter().any(|id| id == "action:palette.toggleWorkspacePin"), "\"keep\": {keep:?}");
}
