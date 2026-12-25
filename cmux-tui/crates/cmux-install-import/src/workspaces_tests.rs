use serde_json::json;

use super::*;

#[test]
fn reads_workspaces_with_splits_folders_pages_groups_and_counts_chats() {
    let snapshot = json!({
        "personal": {
            "groups": [{"id": "grp_1", "name": "PRs"}],
            "workspaces": [{"workspace_key": "k1", "group": "grp_1"}]
        },
        "tree": {"workspaces": [
            {"kind": "home", "key": "home", "name": "Home", "screens": []},
            {"kind": "normal", "key": "k1", "name": "api", "color": "blue", "pinned": true, "screens": [{
                "name": "main",
                "layout": {"type": "split", "dir": "right", "ratio": 0.3,
                           "a": {"type": "leaf", "pane": 1}, "b": {"type": "leaf", "pane": 2}},
                "panes": [
                    {"id": 1, "tabs": [{"kind": "pty", "cwd": "/src/api"}, {"kind": "conversation"}]},
                    {"id": 2, "tabs": [{"kind": "browser", "url": "https://example.com"}, {"kind": "browser", "url": "about:blank"}]}
                ]
            }]},
            {"kind": "normal", "key": "k2", "name": "chat only", "screens": [{
                "layout": {"type": "leaf", "pane": 3},
                "panes": [{"id": 3, "tabs": [{"kind": "conversation"}]}]
            }]}
        ]}
    });
    let (found, note) = from_snapshot(&snapshot);
    assert_eq!(found.len(), 1);
    let api = &found[0];
    assert_eq!((api.name.as_str(), api.group.as_deref(), api.pinned), ("api", Some("PRs"), true));
    let screen = &api.screens[0];
    assert_eq!(screen.cwd.as_deref(), Some("/src/api"));
    assert_eq!(screen.urls, ["https://example.com"]);
    assert_eq!(
        screen.layout,
        json!({"kind": "split", "dir": "right", "ratio": 0.3, "a": {"kind": "leaf", "cwd": "/src/api"}, "b": {"kind": "leaf"}})
    );
    assert!(note.unwrap().starts_with("2 agent chats stay"));
}

#[test]
fn dock_columns_are_left_out_and_columns_sit_side_by_side() {
    let screen = json!({
        "layout": {"type": "leaf", "pane": 9},
        "columns": [
            {"dock": {"role": "agent_chat"}, "layout": {"type": "leaf", "pane": 9}, "width": 0.2},
            {"layout": {"type": "leaf", "pane": 1}, "width": 1.0},
            {"layout": {"type": "leaf", "pane": 2}, "width": 1.0}
        ],
        "panes": [
            {"id": 1, "tabs": [{"kind": "pty", "cwd": "/a"}]},
            {"id": 2, "tabs": [{"kind": "pty", "cwd": "/b"}]},
            {"id": 9, "tabs": [{"kind": "conversation"}]}
        ]
    });
    let (built, chats) = screen_of(&screen);
    assert_eq!(chats, 1);
    assert_eq!(
        built.unwrap().layout,
        json!({"kind": "split", "dir": "right", "ratio": 0.5, "a": {"kind": "leaf", "cwd": "/a"}, "b": {"kind": "leaf", "cwd": "/b"}})
    );
}
