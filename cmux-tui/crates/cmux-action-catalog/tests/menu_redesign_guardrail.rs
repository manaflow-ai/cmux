//! Bloat guardrail for the cmux-next Menu Redesign:
//! - No `More ▸` dumpster folder on `workspaceRow`, `tab`, `pane`, `cloudMachine`, `agentChat`,
//!   or `sidebarSection`.
//! - Concise top-level row counts across all redesigned context menus.
//! - `customize.open` stays off right-click context menus (reachable in Settings & Command Palette).
//! - Trimmed actions remain in the catalog and reachable via Command Palette / CLI.

use cmux_action_catalog::context_menus::{self, Entry};
use cmux_action_catalog::{Decision, find};

fn menu_entries(context: &str) -> Vec<Entry> {
    context_menus::menus()
        .into_iter()
        .find(|m| m.context == context)
        .unwrap_or_else(|| panic!("missing menu for {context}"))
        .entries
}

/// Top-level rows as the menu shows them: the rows the identity header folds in
/// (`WORKSPACE_IDENTITY_HEADER`) count as the one header row.
fn top_level_row_count(entries: &[Entry]) -> usize {
    let header = |e: &&Entry| match e {
        Entry::Action(id) | Entry::Choices(id) => {
            context_menus::WORKSPACE_IDENTITY_HEADER.contains(id)
        }
        _ => false,
    };
    let rows = entries.iter().filter(|e| !matches!(e, Entry::Separator));
    let folded = rows.clone().filter(header).count();
    rows.count() - folded.saturating_sub(1)
}

fn has_folder(entries: &[Entry], folder: &str) -> bool {
    entries.iter().any(|e| match e {
        Entry::Folder(name, children) => *name == folder || has_folder(children, folder),
        Entry::Submenu(_, children) => has_folder(children, folder),
        _ => false,
    })
}

#[test]
fn redesigned_menus_have_no_more_dumpster_and_stay_concise() {
    let caps: &[(&str, usize)] = &[
        // workspaceRow has 13 rows once Rename, Edit/Clear Description, Color and ResetColor
        // count as the one MenuIdentityHeader they become (15 raw entries before the description
        // rows joined the header, the same 13 shown). Mark Read/Unread are mutually exclusive, and
        // Dismiss Highlight hides when quiet.
        ("workspaceRow", 13),
        // tab has 16 raw entries with Fork Conversation before target filtering hides
        // `tabGroup.removeTab` (when ungrouped) and `terminal.connectedDevices` (when unshared).
        ("tab", 16),
        ("pane", 7),
        ("cloudMachine", 11),
        ("agentChat", 3),
        // sidebarSection: six everyday rows plus Customize Sidebar…, the one row its layout
        // tweaks became (Wave 0, Cut 4).
        ("sidebarSection", 7),
        ("terminalSelection", 8),
        ("workspaceGroup", 11),
        // sidebarBackground: seven rows, + New Workspace Group, classic's New Empty Workspace Group (the empty
        // sidebar's own way to make a group with no workspace in it).
        ("sidebarBackground", 8),
        ("browserPage", 12),
    ];

    for &(context, cap) in caps {
        let entries = menu_entries(context);
        assert!(
            !has_folder(&entries, "more"),
            "{context} still contains a More ▸ dumpster: {entries:?}"
        );
        let count = top_level_row_count(&entries);
        assert!(count <= cap, "{context} has {count} top-level rows (cap {cap}): {entries:?}");
    }

    // Classic's row menu edited a workspace's description; the redesigned one keeps both rows at
    // the top level, in the identity header, not in a folder.
    let workspace = menu_entries("workspaceRow");
    for id in ["editWorkspaceDescription", "palette.clearWorkspaceDescription"] {
        assert!(
            workspace.contains(&Entry::Action(id)),
            "workspaceRow lost top-level {id}: {workspace:?}"
        );
    }
    assert!(
        !has_folder(&workspace, "options"),
        "workspaceRow grew an Options folder: {workspace:?}"
    );

    // Selection menu on workspaceRow also has no More ▸ dumpster.
    let ws_selection = context_menus::menus()
        .into_iter()
        .find(|m| m.context == "workspaceRow")
        .and_then(|m| m.selection)
        .expect("workspaceRow selection menu");
    assert!(
        !has_folder(&ws_selection, "more"),
        "workspaceRow selection menu still contains More ▸: {ws_selection:?}"
    );
}

#[test]
fn customize_open_is_not_in_any_context_menu() {
    for menu in context_menus::menus() {
        let ids = context_menus::referenced_ids(&menu.entries);
        assert!(!ids.contains(&"customize.open"), "{} still includes customize.open", menu.context);
        if let Some(selection) = &menu.selection {
            let sel_ids = context_menus::referenced_ids(selection);
            assert!(
                !sel_ids.contains(&"customize.open"),
                "{} selection menu still includes customize.open",
                menu.context
            );
        }
    }
    let action = find("customize.open").expect("customize.open");
    assert_eq!(action.surface_plan.palette, Decision::Offered);
    assert_eq!(action.main_menu, Some("app"));
}

#[test]
fn trimmed_bloat_drawers_stay_out_of_context_menus_and_in_catalog() {
    let cloud = context_menus::referenced_ids(&menu_entries("cloudMachine"));
    for gone in [
        "cloudFileRead",
        "cloudFileWrite",
        "cloudFileStat",
        "cloudFirewallCreate",
        "cloudFirewallDelete",
        "cloudTunnelRotateKey",
        "cloudDeliverSecrets",
        "cloudProvisionAPI",
        "cloudCopyMachineID",
        "cloudCopyPort",
        "cloudPortForward",
        "cloudStartSession",
    ] {
        assert!(!cloud.contains(&gone), "cloudMachine still shows {gone}");
        let action = find(gone).unwrap_or_else(|| panic!("{gone} deleted from catalog"));
        assert_eq!(action.surface_plan.palette, Decision::Offered, "{gone} left palette");
        assert_eq!(
            action.surface_plan.context_menu(),
            Some(Decision::Exempt("pointerMenuTrim")),
            "{gone} missing pointerMenuTrim exemption"
        );
    }
    for kept in [
        "cloudNewTerminal",
        "cloudOpenDesktop",
        "palette.cloud.ports",
        "cloudPauseMachine",
        "cloudResumeMachine",
        "cloudResizeMachine",
        "palette.cloud.snapshot",
        "cloudRenameMachine",
        "cloudCopyLink",
        "cloudKillMachine",
    ] {
        assert!(cloud.contains(&kept), "cloudMachine missing {kept}");
    }

    let pane = context_menus::referenced_ids(&menu_entries("pane"));
    for gone in ["new.terminal", "new.terminal.right", "splitLeft", "splitUp", "swapPaneLeft"] {
        assert!(!pane.contains(&gone), "pane still shows {gone}");
        assert!(find(gone).is_some(), "{gone} deleted from catalog");
    }
    for kept in [
        "splitRight",
        "splitDown",
        "toggleSplitZoom",
        "equalizeSplits",
        "renamePane",
        "palette.copyPaneLink",
        "closePane",
    ] {
        assert!(pane.contains(&kept), "pane missing {kept}");
    }

    let tab = context_menus::referenced_ids(&menu_entries("tab"));
    for gone in [
        "palette.copySurfaceID",
        "palette.copyPaneID",
        "palette.copyIdentifiers",
        "moveSurfaceToPaneLeft",
        "moveSurfaceToPaneRight",
        "tab.moveToNewSplit",
        "tab.moveToWorkspace",
    ] {
        assert!(!tab.contains(&gone), "tab still shows {gone}");
        assert!(find(gone).is_some(), "{gone} deleted from catalog");
    }
    for kept in [
        "newTab.toRight",
        "duplicateTab",
        "reloadTab",
        "renameTab",
        "palette.toggleTabPin",
        "toggleTabAudioMute",
        "tabGroup.create",
        "tabGroup.addTab",
        "tabGroup.removeTab",
        "tab.moveToNewWindow",
        "palette.copySurfaceLink",
        "palette.forkAgentConversation",
        "closeTab",
        "closeOtherTabsInPane",
        "closeTabsToRight",
    ] {
        assert!(tab.contains(&kept), "tab missing {kept}");
    }

    let chat = context_menus::referenced_ids(&menu_entries("agentChat"));
    for gone in [
        "home.messageAbout",
        "appearance.changeBackground",
        "workspace.setTheme",
        "appearance.background.followDesktop",
        "cloudMove",
        "agentPaneZoomIn",
        "agentChat.copyIdentifier",
        "agentPane.toggleInspector",
        // The agent pane's native menu has its own Point at Element row; the catalog's made two.
        "agentPane.togglePointerInspector",
    ] {
        assert!(!chat.contains(&gone), "agentChat still shows {gone}");
        assert!(find(gone).is_some(), "{gone} deleted from catalog");
    }
    for kept in ["palette.forkAgentConversation", "find"] {
        assert!(chat.contains(&kept), "agentChat missing {kept}");
    }

    let section = context_menus::referenced_ids(&menu_entries("sidebarSection"));
    for gone in [
        "sidebar.section.add",
        "sidebar.item.add",
        "sidebar.section.useBuiltInLook",
        "sidebar.section.toggleSpaceScope",
        "sidebar.section.setMaxRows",
        "sidebar.section.moveToTop",
    ] {
        assert!(!section.contains(&gone), "sidebarSection still shows {gone}");
        assert!(find(gone).is_some(), "{gone} deleted from catalog");
    }
    for kept in [
        "sidebar.section.newWorkspace",
        "sidebar.section.rename",
        "sidebar.section.toggleCollapsed",
        "sidebar.section.hide",
        "sidebar.section.closeWorkspaces",
        "sidebar.section.remove",
        "sidebar.customize",
    ] {
        assert!(section.contains(&kept), "sidebarSection missing {kept}");
    }

    let browser_entries = menu_entries("browserPage");
    assert!(!has_folder(&browser_entries, "options"), "browserPage still has Options ▸ drawer");
    for top in ["toggleBrowserFocusMode", "toggleBrowserDesignMode"] {
        assert!(
            browser_entries.contains(&Entry::Action(top)),
            "{top} should be a top-level browserPage action: {browser_entries:?}"
        );
    }
    let browser = context_menus::referenced_ids(&browser_entries);
    for gone in [
        "browser.pageInfo",
        "browser.pageInfo.cookies",
        "browser.extensions.menu",
        "browser.extensions.manage",
        "browserTheme",
        // ⇧⌘C and the palette copy the page's address; the not-ready page has its own Open Locally Instead button.
        "browser.copyURL",
        "browser.openLocally",
        // ⌥⌘I and the palette toggle DevTools; Developer Tools ▸ keeps Inspect Element and the console.
        "toggleBrowserDeveloperTools",
    ] {
        assert!(!browser.contains(&gone), "browserPage still shows {gone}");
        assert!(find(gone).is_some(), "{gone} deleted from catalog");
    }

    let group = menu_entries("workspaceGroup");
    assert!(!has_folder(&group, "options"), "workspaceGroup still has Options ▸ drawer");
    let group_ids = context_menus::referenced_ids(&group);
    for gone in
        ["workspaceGroup.addToSection", "workspaceGroup.closeOthers", "workspaceGroup.copyID"]
    {
        assert!(!group_ids.contains(&gone), "workspaceGroup still shows {gone}");
    }
    for kept in [
        "workspaceGroup.newWorkspace",
        "workspaceGroup.rename",
        "toggleFocusedWorkspaceGroupCollapsed",
        "workspaceGroup.togglePin",
        "workspaceGroup.markRead",
        "workspaceGroup.toggleArchive",
        "workspaceGroup.delete",
    ] {
        assert!(group_ids.contains(&kept), "workspaceGroup missing {kept}");
    }

    let bg = menu_entries("sidebarBackground");
    assert!(has_folder(&bg, "sort"), "sidebarBackground should group Sort rows into sort folder");
    let bg_ids = context_menus::referenced_ids(&bg);
    for gone in [
        "sidebar.edit",
        "sidebar.customize",
        "workspace.archiveIdle",
        "sidebar.projects.hide",
        "sidebar.sections.showHidden",
    ] {
        assert!(!bg_ids.contains(&gone), "sidebarBackground still shows {gone}");
    }
}

#[test]
fn sidebar_background_keeps_group_and_sort_together_then_chief_then_restore() {
    use Entry::{Action, Folder, Separator};
    let entries = menu_entries("sidebarBackground");
    assert!(
        matches!(
            entries.as_slice(),
            [
                Action("newWorkspaceGroup"),
                Folder("group", _),
                Folder("sort", _),
                Separator,
                Action("sidebar.home.remove"),
                Action("sidebar.home.add"),
                Separator,
                Action("workspace.restoreArchived")
            ]
        ),
        "{entries:?}"
    );
    for (id, label) in [
        ("workspace.restoreArchived", "Restore Archived Workspaces"),
        ("sidebar.home.remove", "Remove Chief from Sidebar"),
        ("sidebar.home.add", "Add Chief to Sidebar"),
    ] {
        let place = find(id)
            .unwrap()
            .surface_plan
            .context_menus
            .iter()
            .find(|row| row.context == "sidebarBackground")
            .unwrap();
        assert_eq!(place.label.unwrap().en, label);
    }
}

#[test]
fn sidebar_background_puts_grouping_and_group_visibility_in_one_submenu() {
    let entries = menu_entries("sidebarBackground");
    assert!(entries.contains(&Entry::Folder(
        "group",
        vec![
            Entry::Action("sidebar.groupBy.none"),
            Entry::Action("sidebar.groupBy.folder"),
            Entry::Separator,
            Entry::Action("workspaceGroup.collapseAll"),
            Entry::Action("workspaceGroup.expandAll"),
        ],
    )));
}

#[test]
fn browser_page_places_focus_and_design_mode_at_top_level_without_options_folder() {
    let entries = menu_entries("browserPage");
    assert!(!has_folder(&entries, "options"), "browserPage should not have an Options ▸ submenu");
    assert!(entries.contains(&Entry::Action("toggleBrowserFocusMode")));
    assert!(entries.contains(&Entry::Action("toggleBrowserDesignMode")));
    assert_ne!(entries.first(), Some(&Entry::Separator));
    assert_ne!(entries.last(), Some(&Entry::Separator));
    for pair in entries.windows(2) {
        assert!(
            !(pair[0] == Entry::Separator && pair[1] == Entry::Separator),
            "browserPage has consecutive separators: {entries:?}"
        );
    }
}

/// The page menu's cmux rows in two groups (after Chromium's own rows, which list Back, Forward and
/// Reload): the page tools with Developer Tools ▸, then the page's own rows, which Share… (App side)
/// joins. Chromium's Print row leaves the tab's page menu, so Print… shows once.
#[test]
fn browser_page_menu_is_page_tools_then_the_pages_own_rows() {
    let entries = menu_entries("browserPage");
    let top: Vec<String> = entries
        .iter()
        .map(|entry| match entry {
            Entry::Action(id) | Entry::Choices(id) => (*id).to_string(),
            Entry::Separator => "-".to_string(),
            Entry::Folder(folder, _) => format!("{folder}>"),
            Entry::Submenu(id, _) => format!("{id}>"),
        })
        .collect();
    assert_eq!(
        top,
        [
            "browserBack",
            "browserForward",
            "browserReload",
            "-",
            "browserHardReload",
            "toggleBrowserFocusMode",
            "toggleBrowserDesignMode",
            "tools>",
            "-",
            "bookmark.addPage",
            "browserPrint",
        ],
        "browserPage top level: {entries:?}"
    );
}
