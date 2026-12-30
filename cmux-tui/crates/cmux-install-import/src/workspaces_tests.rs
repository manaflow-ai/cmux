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

#[test]
fn streaming_from_slice_matches_from_snapshot_including_malformed_and_unsorted_panes() {
    let snapshot = json!({
        "unknown_huge_blob": {"nested": [1, 2, 3, {"a": "b"}]},
        "personal": {
            "groups": [
                {"id": "g1", "name": "Core"},
                {"id": 123, "name": "Ignored"},
                {"id": "g2", "name": ""}
            ],
            "workspaces": [
                {"workspace_key": "ws-1", "group": "g1"},
                {"workspace_key": "ws-2", "group": "missing"}
            ]
        },
        "tree": {
            "workspaces": [
                {"kind": "ephemeral", "key": "eph", "name": "Temp", "screens": [
                    {"panes": [{"id": 1, "tabs": [{"kind": "pty", "cwd": "/tmp"}]}]}
                ]},
                {
                    "kind": "normal",
                    "key": "ws-1",
                    "title": "FallbackTitle",
                    "icon": "terminal",
                    "pinned": "not-a-bool",
                    "screens": [{
                        "name": "one",
                        "columns": [
                            {"dock": {"side": "left"}, "layout": {"type": "leaf", "pane": 99}, "width": 0.2},
                            {"dock": null, "layout": {"type": "split", "dir": "vertical", "ratio": 0.4,
                                "a": {"type": "leaf", "pane": 5}, "b": {"type": "leaf", "pane": 2}}, "width": 2.0},
                            {"layout": {"type": "leaf", "pane": 1}, "width": 1.0}
                        ],
                        "panes": [
                            {"id": 5, "tabs": [{"kind": "browser", "url": "https://b.example"}, {"kind": "pty", "cwd": "/five"}]},
                            {"id": 2, "tabs": [{"kind": "browser", "url": "https://a.example"}, {"kind": "browser", "url": "https://a.example"}]},
                            {"id": 2, "tabs": [{"kind": "browser", "url": "https://a-new.example"}, {"kind": "terminal", "cwd": "/two"}]},
                            {"id": 1, "tabs": [{"kind": "conversation"}, {"kind": "browser", "url": "http://one.example"}]}
                        ]
                    }]
                }
            ]
        }
    });
    let bytes = serde_json::to_vec(&snapshot).unwrap();
    let via_dom = from_snapshot(&snapshot);
    let via_stream = from_slice(&bytes).expect("valid json");
    assert_eq!(via_stream, via_dom);
    assert_eq!(via_stream.0.len(), 1);
    assert_eq!(via_stream.0[0].group.as_deref(), Some("Core"));
    // Unsorted + duplicate pane IDs normalized in ascending id order with last-wins for id=2:
    assert_eq!(
        via_stream.0[0].screens[0].urls,
        vec!["http://one.example", "https://a-new.example", "https://b.example"]
    );
    // Invalid JSON returns None
    assert!(from_slice(b"{not-json").is_none());
    // Valid non-object JSON returns empty without error
    assert_eq!(from_slice(b"null"), Some((Vec::new(), None)));
}
