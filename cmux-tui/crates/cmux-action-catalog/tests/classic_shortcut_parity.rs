//! Classic cmux's default keys for windows, workspaces, workspace groups, tabs and splits, kept by
//! cmux NEXT. A person moving from classic keeps their hands' habits: julian's 2.0 report ("the
//! reworked workspace navigation is confusing … shortcuts are missing") found Ctrl-Cmd-G no longer
//! made the empty group classic's did, and nothing pinned these keys, so they could drift one by
//! one with no test noticing.
//!
//! The classic table is `ShortcutAction+Defaults.swift` (`builtInDefaultStroke`, classic `main`).
//! Each row is kept as an action's default shortcut or a default binding of that action. A key NEXT
//! moved on purpose is in [`MOVED`] with its reason; a classic key NEXT has no action for yet is in
//! [`NOT_IN_NEXT`]. A new difference fails here and has to join one of those lists.

use cmux_action_catalog::{CMD, CTRL, OPT, SHIFT, Shortcut};

type Stroke = (String, u8);

fn parse(text: &str) -> Stroke {
    let (mods, key) = text.rsplit_once('+').unwrap_or(("", text));
    let mut modifiers = 0;
    for token in mods.split('+').filter(|t| !t.is_empty()) {
        modifiers |= match token {
            "ctrl" => CTRL,
            "opt" => OPT,
            "shift" => SHIFT,
            "cmd" => CMD,
            other => panic!("{text}: unknown modifier {other}"),
        };
    }
    let key = match key {
        "left" => "\u{f702}",
        "right" => "\u{f703}",
        "up" => "\u{f700}",
        "down" => "\u{f701}",
        "enter" => "\r",
        other => other,
    };
    (key.to_string(), modifiers)
}

fn of(shortcut: &Shortcut) -> Stroke {
    (shortcut.key.to_string(), shortcut.modifiers)
}

/// The keys `id` answers to by default: its own default shortcut and every default binding of it.
fn default_keys(id: &str) -> Vec<Stroke> {
    let action = cmux_action_catalog::find(id).unwrap_or_else(|| panic!("{id} is not an action"));
    let mut keys: Vec<Stroke> = action.default_shortcut.iter().map(of).collect();
    // A binding's keys are a sequence; a one-key binding is the key itself.
    keys.extend(
        action.default_aliases().into_iter().filter(|b| b.keys.len() == 1).map(|b| of(&b.keys[0])),
    );
    keys
}

/// Classic action, its classic default, and the NEXT action that keeps it.
const KEPT: &[(&str, &str, &str)] = &[
    ("newWindow", "shift+cmd+n", "newWindow"),
    ("closeWindow", "ctrl+cmd+w", "closeWindow"),
    ("toggleSidebar", "cmd+b", "toggleSidebar"),
    ("toggleRightSidebar", "opt+cmd+b", "window.toggleDockRight"),
    ("commandPalette", "shift+cmd+p", "commandPalette"),
    ("goToWorkspace", "cmd+p", "goToWorkspace"),
    // Workspaces.
    ("newTab (New Workspace)", "cmd+n", "newTab"),
    ("newBrowserWorkspace", "opt+cmd+n", "newBrowserWorkspace"),
    ("openFolder", "cmd+o", "openFolder"),
    ("reopenPreviousSession", "shift+cmd+o", "reopenPreviousSession"),
    ("nextSidebarTab", "ctrl+cmd+]", "nextSidebarTab"),
    ("prevSidebarTab", "ctrl+cmd+[", "prevSidebarTab"),
    ("selectWorkspaceByNumber", "cmd+1", "selectWorkspaceByNumber"),
    ("moveWorkspaceUp", "ctrl+opt+cmd+[", "moveWorkspaceUp"),
    ("moveWorkspaceDown", "ctrl+opt+cmd+]", "moveWorkspaceDown"),
    ("renameWorkspace", "shift+cmd+r", "renameWorkspace"),
    ("editWorkspaceDescription", "opt+cmd+e", "editWorkspaceDescription"),
    ("markWorkspaceDone", "cmd+;", "markWorkspaceDone"),
    ("closeWorkspace", "shift+cmd+w", "closeWorkspace"),
    // Workspace groups.
    ("newWorkspaceGroup", "ctrl+cmd+g", "newWorkspaceGroup"),
    ("groupSelectedWorkspaces", "shift+cmd+g", "groupSelectedWorkspaces"),
    ("toggleFocusedWorkspaceGroupCollapsed", "ctrl+cmd+.", "toggleFocusedWorkspaceGroupCollapsed"),
    // Tabs.
    ("nextSurface", "shift+cmd+]", "nextSurface"),
    ("prevSurface", "shift+cmd+[", "prevSurface"),
    ("selectSurfaceByNumber", "ctrl+1", "selectSurfaceByNumber"),
    ("renameTab", "cmd+r", "renameTab"),
    ("closeTab", "cmd+w", "closeTab"),
    ("closeOtherTabsInPane", "opt+cmd+t", "closeOtherTabsInPane"),
    ("reopenClosedBrowserPanel", "shift+cmd+t", "reopenClosedBrowserPanel"),
    // Splits.
    ("splitRight", "cmd+d", "splitRight"),
    ("splitDown", "shift+cmd+d", "splitDown"),
    ("toggleSplitZoom", "shift+cmd+enter", "toggleSplitZoom"),
    ("newPaneAutoLayout", "ctrl+cmd+n", "newPaneAutoLayout"),
    ("equalizeSplits", "ctrl+shift+cmd+=", "equalizeSplits"),
    ("focusLeft", "opt+cmd+left", "focusLeft"),
    ("focusRight", "opt+cmd+right", "focusRight"),
    ("focusUp", "opt+cmd+up", "focusUp"),
    ("focusDown", "opt+cmd+down", "focusDown"),
];

/// Classic keys NEXT gives another action on purpose: classic action, its key, and why.
const MOVED: &[(&str, &str, &str)] = &[
    (
        "newSurface",
        "cmd+t",
        "Cmd-T opens the New Tab page (newTab.default); New Terminal Tab is Ctrl-`",
    ),
    (
        "newCloudWorkspace",
        "cmd+y",
        "Cmd-Y is the browser's History; New Cloud Workspace is Shift-Cmd-Y",
    ),
    (
        "newCloudMachine",
        "shift+cmd+y",
        "Shift-Cmd-Y went to New Cloud Workspace, the one people make",
    ),
    (
        "newLocalWorkspace",
        "ctrl+opt+cmd+n",
        "Ctrl-Opt-Cmd-N makes a space (space.new); Cmd-N is the local workspace",
    ),
    (
        "focusHistoryBack",
        "cmd+[",
        "Cmd-[ and Cmd-] are Back/Forward and tab cycling; history is Opt-Cmd-, and Opt-Cmd-.",
    ),
    (
        "focusHistoryForward",
        "cmd+]",
        "Cmd-[ and Cmd-] are Back/Forward and tab cycling; history is Opt-Cmd-, and Opt-Cmd-.",
    ),
    (
        "splitBrowserRight",
        "opt+cmd+d",
        "macOS takes Opt-Cmd-D (show or hide the Dock); NEXT uses Opt-Cmd-X",
    ),
    ("splitBrowserDown", "shift+opt+cmd+d", "next to Opt-Cmd-D's move; NEXT uses Shift-Opt-Cmd-X"),
    ("showWindowHints", "cmd+j", "Cmd-J leads NEXT's two-key chords"),
    ("switchRightSidebarToFiles", "ctrl+1", "Ctrl-1 to Ctrl-9 select a tab by number in NEXT"),
];

/// Classic keys whose action NEXT does not have yet (the right sidebar's own focus key).
const NOT_IN_NEXT: &[(&str, &str)] = &[("focusRightSidebar", "shift+cmd+e")];

#[test]
fn classic_default_keys_for_windows_workspaces_groups_tabs_and_splits_are_kept() {
    let mut drifted = Vec::new();
    for &(classic, key, id) in KEPT {
        if !default_keys(id).contains(&parse(key)) {
            drifted.push(format!(
                "{classic} ({key}) is not a default key of {id}: {:?}",
                default_keys(id)
            ));
        }
    }
    assert!(
        drifted.is_empty(),
        "classic cmux keys NEXT dropped; restore each, or move it to MOVED with why:\n{}",
        drifted.join("\n")
    );
}

#[test]
fn every_moved_or_missing_classic_key_is_listed_once_with_a_reason() {
    let mut seen = std::collections::HashSet::new();
    for &(classic, key, why) in MOVED {
        assert!(!why.trim().is_empty(), "{classic}: say why {key} moved");
        assert!(seen.insert(classic), "{classic} is listed twice");
        parse(key);
    }
    for &(classic, key) in NOT_IN_NEXT {
        assert!(seen.insert(classic), "{classic} is listed twice");
        parse(key);
    }
    for &(classic, _, _) in KEPT {
        assert!(!seen.contains(classic), "{classic} is both kept and moved");
    }
}
