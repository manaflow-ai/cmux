//! Copy Link rows are named for, and copy, the object their menu opened on (Leo, 2026-12-06:
//! "PANE COPY PANE LINK WORKSPACE COPY WORKSPACE LINK THAT KIND OF THING"). `copy_links::COPY_LINKS`
//! is the list; this holds the catalog menus, the action titles, the hand-built menus' strings
//! and the link each row writes against it.

use cmux_action_catalog::context_menus::{self, Entry};
use cmux_action_catalog::copy_links::{self, COPY_LINKS, LinkObject, Source};
use cmux_action_catalog::find;
use serde_json::Value;
use std::path::PathBuf;

// affected-reads: Packages/macOS/CmuxNext/Sources/CmuxNextActions/Localizable.xcstrings webviews/src/agent-session/acpmux/Localizable.xcstrings.d/chatMenu.copyLink.xcstrings webviews/src/agent-session/acpmux/Localizable.xcstrings.d/sessionInfo.changes.copyLink.xcstrings Packages/macOS/CmuxNext/Sources/CmuxNextCloudUI/Resources/CloudTeam.xcstrings Packages/Shared/CmuxMessagesLab/Sources/MessagesLabHome/Resources/CmuxHome.xcstrings
fn repo() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

fn menu_entries(context: &str) -> Vec<Entry> {
    context_menus::menus()
        .into_iter()
        .find(|m| m.context == context)
        .unwrap_or_else(|| panic!("missing menu for {context}"))
        .entries
}

#[test]
fn every_catalog_menu_shows_its_own_copy_link_row_named_for_its_object() {
    for row in COPY_LINKS {
        let Source::Action { menu, action } = row.source else { continue };
        let ids = context_menus::referenced_ids(&menu_entries(menu));
        assert!(ids.contains(&action), "{menu} has no {action} ({}): {ids:?}", row.label());
        let descriptor =
            find(action).unwrap_or_else(|| panic!("{action} missing from the catalog"));
        assert_eq!(descriptor.title.en, row.label(), "{menu}'s copy-link row");
        assert_eq!(copy_links::action_for_menu(menu), Some(action));
    }
}

#[test]
fn the_pane_menu_copies_the_pane_link() {
    // Leo's own example: the pane menu has Copy Pane Link, between Rename Pane and Close Pane.
    let pane = menu_entries("pane");
    let ids = context_menus::referenced_ids(&pane);
    let at =
        |id: &str| ids.iter().position(|i| *i == id).unwrap_or_else(|| panic!("pane has no {id}"));
    assert!(
        at("renamePane") < at("palette.copyPaneLink")
            && at("palette.copyPaneLink") < at("closePane")
    );
    assert_eq!(find("palette.copyPaneLink").unwrap().title.en, "Copy Pane Link");
}

#[test]
fn no_menu_shows_another_objects_copy_link_row() {
    let all: Vec<&str> = copy_links::actions().collect();
    for menu in context_menus::menus() {
        let ids = context_menus::referenced_ids(&menu.entries);
        let own: Vec<&str> = copy_links::rows_for_menu(menu.context)
            .filter_map(|row| match row.source {
                Source::Action { action, .. } => Some(action),
                Source::String { .. } => None,
            })
            .collect();
        for id in &ids {
            if all.contains(id) {
                assert!(
                    own.contains(id),
                    "{} shows {id}, another object's copy-link row",
                    menu.context
                );
            }
        }
        // No row in a catalog menu is a bare "Copy Link" for its own object. A link under the
        // pointer in a page (`browserLink`) keeps the browsers' Copy Link: it copies that link.
        if menu.context == "browserLink" {
            continue;
        }
        for id in ids {
            let title = find(id).map(|a| a.title.en).unwrap_or_default();
            assert_ne!(title, "Copy Link", "{}: {id} is an unnamed Copy Link", menu.context);
        }
    }
}

fn english(file: &str, key: &str) -> String {
    let path = repo().join(file);
    let text = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    let json: Value = serde_json::from_str(&text).unwrap();
    json["strings"][key]["localizations"]["en"]["stringUnit"]["value"]
        .as_str()
        .unwrap_or_else(|| panic!("{file}: no English for {key}"))
        .to_owned()
}

#[test]
fn every_hand_built_menus_copy_link_row_is_named_for_its_object() {
    for row in COPY_LINKS {
        let Source::String { menu, file, key, .. } = row.source else { continue };
        assert_eq!(english(file, key), row.label(), "{menu}'s copy-link row ({key})");
    }
}

#[test]
fn the_labels_are_the_ones_leo_named() {
    let labels: Vec<(&str, String)> = COPY_LINKS.iter().map(|r| (r.menu(), r.label())).collect();
    let expected: Vec<(&str, String)> = [
        ("workspaceRow", "Copy Workspace Link"),
        ("tab", "Copy Tab Link"),
        ("pane", "Copy Pane Link"),
        ("tabStrip", "Copy Pane Link"),
        ("cloudMachine", "Copy Machine Link"),
        ("agentTab", "Copy Chat Link"),
        ("agentChatHeader", "Copy Chat Link"),
        ("sessionInfoPullRequest", "Copy PR Link"),
        ("cloudTeamRow", "Copy Chat Link"),
        ("cloudTeamRow", "Copy Workspace Link"),
        ("homeMessage", "Copy Message Link"),
    ]
    .into_iter()
    .map(|(m, l)| (m, l.to_owned()))
    .collect();
    assert_eq!(labels, expected);
}

#[test]
fn each_row_writes_its_own_objects_link() {
    const WORKSPACE: &str = "ws_44220fb62e6d67c82e50c9faf18eb4c3";
    const PANE: &str = "pane_0123456789abcdef0123456789abcdef";
    const TAB: &str = "tab_0123456789abcdef0123456789abcdef";
    const SESSION: &str = "0f3c2a91-7d4e-4b8a-9c11-2e5f6a7b8c9d";
    const CLOUD: &str = "team_0123456789abcdefghij/vm_8c2f41aa/s1";
    let cases = [
        (LinkObject::Workspace, WORKSPACE, Some(format!("cmux://workspace/{WORKSPACE}"))),
        (LinkObject::Pane, PANE, Some(format!("cmux://pane/{PANE}"))),
        (LinkObject::Tab, TAB, Some(format!("cmux://tab/{TAB}"))),
        (LinkObject::Chat, SESSION, Some(format!("cmux://session/{SESSION}"))),
        (LinkObject::CloudChat, CLOUD, Some(format!("cmux://cloud/session/{CLOUD}"))),
        (LinkObject::CloudWorkspace, CLOUD, Some(format!("cmux://cloud/workspace/{CLOUD}"))),
        (LinkObject::Machine, "vm_8c2f41aa", None),
        (LinkObject::Message, "msg_01", None),
        (LinkObject::PullRequest, "https://github.com/o/r/pull/1", None),
    ];
    for (object, id, url) in &cases {
        assert_eq!(object.deep_link(id).and_then(|l| l.url("cmux")), *url, "{object:?}");
    }
    // A pane's id never makes a tab or workspace link: each row writes only its own object's.
    assert_eq!(LinkObject::Tab.deep_link(PANE).and_then(|l| l.url("cmux")), None);
    assert_eq!(LinkObject::Workspace.deep_link(PANE).and_then(|l| l.url("cmux")), None);
    // Every row in the list has its object's link or names why it has none.
    for row in COPY_LINKS {
        assert!(cases.iter().any(|(o, ..)| *o == row.object), "{:?} has no link case", row.object);
    }
}
