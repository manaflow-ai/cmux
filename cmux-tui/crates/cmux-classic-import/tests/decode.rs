//! Reading classic's session: what each panel becomes, the limits a hostile
//! file meets, scrollback from checkpoints after a crash, and which file a
//! run reads.

use std::path::Path;

use cmux_classic_import::decode::{self, Error};
use cmux_classic_import::model::{Agent, Layout, Orientation, Snapshot};
use cmux_classic_import::read;
use cmux_classic_import::source::Finder;
use serde_json::{Value, json};

const PANEL_A: &str = "aaaaaaaa-0000-4000-8000-00000000000a";
const PANEL_B: &str = "bbbbbbbb-0000-4000-8000-00000000000b";

fn session(workspaces: Value) -> Vec<u8> {
    serde_json::to_vec(&json!({"version": 1, "createdAt": 5.5, "windows": [{"tabManager": {"workspaces": workspaces}}]})).unwrap()
}

fn decode_one(workspace: Value) -> Snapshot {
    decode::decode(&session(json!([workspace])), None, "/Users/me").unwrap()
}

fn terminal(id: &str, terminal: Value) -> Value {
    json!({"id": id, "type": "terminal", "terminal": terminal})
}

#[test]
fn a_split_keeps_its_axis_divider_and_selection_and_a_panel_nothing_shows_closes_up() {
    let snapshot = decode_one(json!({
        "stableId": "w", "currentDirectory": "/tmp",
        "panels": [
            terminal(PANEL_A, json!({"workingDirectory": "/a"})),
            terminal(PANEL_B, json!({"workingDirectory": "/b"})),
            {"id": "md", "type": "markdown"},
        ],
        "layout": {"type": "split", "split": {
            "orientation": "vertical", "dividerPosition": 0.99,
            "first": {"type": "pane", "pane": {"panelIds": [PANEL_A, "gone", PANEL_B], "selectedPanelId": PANEL_B}},
            "second": {"type": "pane", "pane": {"panelIds": ["md"]}},
        }},
    }));
    let workspace = &snapshot.windows[0].workspaces[0];
    assert!(workspace.left_out_panels);
    let Layout::Pane(pane) = &workspace.layout else { panic!("{:?}", workspace.layout) };
    assert_eq!(pane.tabs.len(), 2);
    assert_eq!(pane.selected_tab, 1);

    let split = decode_one(json!({
        "stableId": "w", "currentDirectory": "/tmp",
        "panels": [terminal(PANEL_A, json!({})), terminal(PANEL_B, json!({}))],
        "layout": {"type": "split", "split": {
            "orientation": "vertical", "dividerPosition": 0.99,
            "first": {"type": "pane", "pane": {"panelIds": [PANEL_A]}},
            "second": {"type": "pane", "pane": {"panelIds": [PANEL_B]}},
        }},
    }));
    let Layout::Split { orientation, ratio, .. } = &split.windows[0].workspaces[0].layout else {
        panic!()
    };
    assert_eq!((*orientation, *ratio), (Orientation::Vertical, 0.95));
}

#[test]
fn browser_tabs_agents_and_ended_agents_come_over() {
    let snapshot = decode_one(json!({
        "stableId": "w", "currentDirectory": "/proj",
        "panels": [
            {"id": "b", "type": "browser", "title": "Page title", "browser": {"urlString": "https://cmux.com"}},
            {"id": "e", "type": "browser", "browser": {"urlString": ""}},
            terminal("c", json!({"agent": {"kind": "claude", "sessionId": "s-1"}})),
            terminal("x", json!({"resumeBinding": {"source": "agent-hook", "kind": "codex", "checkpointId": "s-2", "cwd": "/x"}})),
            terminal("cli", json!({"resumeBinding": {"source": "cli", "kind": "codex", "checkpointId": "s-3"}})),
            terminal("ssh", json!({"resumeBinding": {"source": "agent-hook", "kind": "codex", "checkpointId": "s-4", "launchFlavor": {"kind": "ssh"}}})),
            terminal("other", json!({"agent": {"kind": "aider", "sessionId": "s-5"}})),
        ],
    }));
    let tabs =
        snapshot.windows[0].workspaces[0].layout.tabs().into_iter().cloned().collect::<Vec<_>>();
    assert_eq!(tabs.len(), 6);
    assert_eq!(tabs[0].url.as_deref(), Some("https://cmux.com"));
    assert_eq!(tabs[0].title, None);
    assert_eq!(
        tabs[1].agent,
        Some(Agent {
            harness: "claude".into(),
            session_id: "s-1".into(),
            working_directory: None,
            auto_resume: true,
            account_directory: None,
        })
    );
    assert_eq!(tabs[2].agent.as_ref().unwrap().working_directory.as_deref(), Some("/x"));
    assert!(!tabs[2].agent.as_ref().unwrap().auto_resume);
    assert!(tabs[3..].iter().all(|tab| tab.agent.is_none()));
}

/// The names shown in Classic's sidebar are part of the import contract:
/// preserve a user workspace title and the title of the group it belongs to.
#[test]
fn classic_workspace_and_group_titles_are_preserved_together() {
    // Groups live beside workspaces in Classic's tab manager, rather than in
    // each workspace object. Decode the complete save shape to exercise that
    // boundary too.
    let snapshot = decode::decode(
        &serde_json::to_vec(&json!({
            "version": 1,
            "windows": [{"tabManager": {
                "workspaces": [{
                    "stableId": "titled-workspace",
                    "customTitle": "Release checklist",
                    "currentDirectory": "/proj",
                    "groupId": "group-release",
                    "panels": [terminal(PANEL_A, json!({"workingDirectory": "/proj"}))],
                }],
                "workspaceGroups": [{
                    "id": "group-release",
                    "name": "Release work",
                    "isCollapsed": true,
                    "isPinned": true,
                }],
            }}]
        }))
        .unwrap(),
        None,
        "/Users/me",
    )
    .unwrap();

    let window = &snapshot.windows[0];
    assert_eq!(window.workspaces[0].name, "Release checklist");
    assert_eq!(window.workspaces[0].group_id.as_deref(), Some("group-release"));
    assert_eq!(window.groups[0].name, "Release work");
    assert!(window.groups[0].collapsed);
    assert!(window.groups[0].pinned);
}

#[test]
fn ssh_and_cloud_vm_workspaces_say_where_they_ran() {
    let snapshot = decode::decode(
        &session(json!([
            {"stableId": "ssh", "remote": {"destination": " me@host ", "port": 2222}},
            {"stableId": "flag", "remote": {"destination": "-oProxyCommand=x"}},
            {"stableId": "vm", "cloudVM": {"vmID": "vm-1"}},
            {"stableId": "old-vm", "remote": {"transport": "websocket", "destination": "x"}},
            {"stableId": "old-vm-id", "remote": {"managedCloudVMID": " vm-2 ", "destination": "x"}},
        ])),
        None,
        "/h",
    )
    .unwrap();
    let workspaces = &snapshot.windows[0].workspaces;
    assert_eq!(workspaces[0].remote.as_ref().unwrap().ssh_destination(), "me@host:2222");
    assert!(workspaces[1].remote.is_none());
    assert_eq!(workspaces[2].cloud_vm.as_deref(), Some("vm-1"));
    assert_eq!((workspaces[3].cloud_vm.as_deref(), &workspaces[3].remote), (Some(""), &None));
    assert_eq!(workspaces[4].cloud_vm.as_deref(), Some("vm-2"));
}

#[test]
fn too_many_workspaces_or_a_deep_layout_are_refused() {
    let many: Vec<Value> =
        (0..1_001).map(|_| json!({"currentDirectory": "/tmp", "panels": []})).collect();
    assert_eq!(decode::decode(&session(Value::Array(many)), None, "/h"), Err(Error::TooComplex));

    let pane = json!({"type": "pane", "pane": {"panelIds": []}});
    let mut layout = pane.clone();
    for _ in 0..65 {
        layout = json!({"type": "split", "split": {"first": layout, "second": pane}});
    }
    let deep = session(json!([{"currentDirectory": "/tmp", "panels": [], "layout": layout}]));
    assert_eq!(decode::decode(&deep, None, "/h"), Err(Error::TooComplex));
}

/// One value too big to bring costs that value; every workspace beside it
/// still comes over. Each of these used to refuse the whole session.
#[test]
fn an_oversized_value_is_left_out_and_the_session_still_decodes() {
    let page =
        |url: String| json!({"id": PANEL_B, "type": "browser", "browser": {"urlString": url}});
    let snapshot = decode::decode(
        &session(json!([
            {"stableId": "big", "currentDirectory": "/tmp", ("k".repeat(64 * 1024 + 1)): true, "panels": [
                terminal(PANEL_A, json!({"workingDirectory": "/a", "scrollback": "x".repeat(4 * 1024 * 1024 + 1)})),
                page(format!("data:text/html,{}", "x".repeat(64 * 1024))),
            ]},
            {"stableId": "beside", "currentDirectory": "/tmp", "panels": [
                terminal(PANEL_A, json!({"scrollback": "kept"})), page("https://cmux.com/".into()),
            ]},
        ])),
        None,
        "/h",
    )
    .unwrap();
    let workspaces = &snapshot.windows[0].workspaces;
    let big = workspaces[0].layout.tabs();
    assert_eq!(big.len(), 1);
    assert_eq!((big[0].working_directory.as_deref(), &big[0].scrollback), (Some("/a"), &None));
    let beside = workspaces[1].layout.tabs();
    assert_eq!(beside[0].scrollback.as_deref(), Some("kept"));
    assert_eq!(beside[1].url.as_deref(), Some("https://cmux.com/"));
}

/// Past the total, further terminals come over without scrollback.
#[test]
fn scrollback_past_the_total_is_left_out() {
    let text = "x".repeat(4 * 1024 * 1024);
    let workspaces: Vec<Value> = (0..34)
        .map(|index| json!({"stableId": format!("w-{index}"), "currentDirectory": "/tmp", "panels": [terminal(PANEL_A, json!({"scrollback": text}))]}))
        .collect();
    let snapshot = decode::decode(&session(Value::Array(workspaces)), None, "/h").unwrap();
    let kept = snapshot
        .workspaces()
        .filter(|workspace| workspace.layout.tabs()[0].scrollback.is_some())
        .count();
    assert_eq!((snapshot.workspaces().count(), kept), (34, 32));
}

/// A thousand workspaces with a few tabs each is more JSON than the old node
/// ceiling (100,000) took, so the heaviest users brought nothing.
#[test]
fn a_thousand_workspaces_with_real_panels_decode() {
    let workspaces: Vec<Value> = (0..1_000)
        .map(|index| {
            let panels: Vec<Value> = (0..4)
                .map(|panel| {
                    json!({"id": format!("p-{index}-{panel}"), "type": "terminal", "title": "zsh", "isPinned": false,
                        "gitBranch": {"branch": "main", "isDirty": false}, "listeningPorts": [3000, 8080],
                        "ttyName": "ttys001", "directory": "/tmp", "isManuallyUnread": false,
                        "terminal": {"workingDirectory": "/tmp", "wasAgentRunning": false,
                            "agent": {"kind": "claude", "sessionId": "s", "launchCommand": {
                                "launcher": "claude", "arguments": ["claude", "--model", "x", "--resume", "s"],
                                "environment": {"A": "1", "B": "2", "C": "3"}}}}})
                })
                .collect();
            json!({"stableId": format!("w-{index}"), "currentDirectory": "/tmp", "panels": panels})
        })
        .collect();
    let snapshot = decode::decode(&session(Value::Array(workspaces)), None, "/h").unwrap();
    assert_eq!(snapshot.workspaces().map(|w| w.layout.tabs().len()).sum::<usize>(), 4_000);
}

/// Classic quit with no window left saves a session with nothing in it, and
/// its own restore then reads the `-previous` copy. The import does too.
#[test]
fn an_empty_save_does_not_hide_the_copy_beside_it() {
    let root = tempfile::tempdir().unwrap();
    let primary = root.path().join("cmux/session-com.cmuxterm.app.json");
    let previous = root.path().join("cmux/session-com.cmuxterm.app-previous.json");
    let finder = Finder::new(root.path(), Some("com.cmuxterm.app"));
    for empty in
        ["{}", r#"{"windows": []}"#, r#"{"windows": [{"tabManager": {"workspaces": []}}]}"#]
    {
        write(&primary, empty);
        let _ = std::fs::remove_file(&previous);
        // Nothing else saved: the empty session is the save, with nothing to bring.
        let only = read::read(&finder, None, root.path()).unwrap().unwrap();
        assert!(only.snapshot.is_empty());
        assert_eq!(only.source.path, primary.to_string_lossy());

        write(
            &previous,
            std::str::from_utf8(&session(json!([{"stableId": "w", "panels": []}]))).unwrap(),
        );
        let save = read::read(&finder, None, root.path()).unwrap().unwrap();
        assert_eq!(save.source.path, previous.to_string_lossy());
        assert_eq!(save.snapshot.workspaces().count(), 1);
    }
}

#[test]
fn browser_interaction_state_past_metadata_limit_still_decodes() {
    let interaction_state = "A".repeat(128 * 1024);
    let snapshot = decode_one(json!({
        "stableId": "w-browser",
        "currentDirectory": "/proj",
        "panels": [
            {
                "id": "b1",
                "type": "browser",
                "browser": {
                    "urlString": "https://cmux.com/",
                    "interactionState": interaction_state,
                },
            },
        ],
    }));
    let tabs = snapshot.windows[0].workspaces[0].layout.tabs();
    assert_eq!(tabs.len(), 1);
    assert_eq!(tabs[0].url.as_deref(), Some("https://cmux.com/"));

    let huge = decode::decode(
        &session(json!([{
            "stableId": "w-huge",
            "panels": [{
                "id": "b2",
                "type": "browser",
                "browser": {
                    "urlString": "https://cmux.com/",
                    "interactionState": "A".repeat(16 * 1024 * 1024 + 1),
                },
            }],
        }])),
        None,
        "/h",
    )
    .unwrap();
    assert_eq!(
        huge.windows[0].workspaces[0].layout.tabs()[0].url.as_deref(),
        Some("https://cmux.com/")
    );
}

#[test]
fn a_thousand_workspaces_still_decode() {
    let workspaces: Vec<Value> =
        (0..1_000).map(|index| json!({"stableId": format!("w-{index}"), "currentDirectory": format!("/tmp/{index}"), "panels": []})).collect();
    let snapshot = decode::decode(&session(Value::Array(workspaces)), None, "/h").unwrap();
    assert_eq!(snapshot.workspaces().count(), 1_000);
}

fn write(path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}

/// After a crash the last save is an autosave with no scrollback: each
/// terminal's comes from its checkpoint. A quit save's own scrollback wins.
#[test]
fn a_crashed_classics_scrollback_comes_from_its_checkpoints_and_a_quit_saves_own_wins() {
    let root = tempfile::tempdir().unwrap();
    let file = root.path().join("cmux/session-com.cmuxterm.app.json");
    let checkpoints = root.path().join("cmux/session-com.cmuxterm.app-scrollback");
    let upper = PANEL_A.to_uppercase();
    write(
        &checkpoints.join(format!("{upper}.json")),
        &json!({"panelId": PANEL_A, "scrollback": "from checkpoint"}).to_string(),
    );
    write(
        &checkpoints.join(format!("{}.json", PANEL_B.to_uppercase())),
        &json!({"panelId": PANEL_A, "scrollback": "wrong panel"}).to_string(),
    );
    let autosave = session(
        json!([{"stableId": "w", "panels": [terminal(PANEL_A, json!({})), terminal(PANEL_B, json!({}))]}]),
    );
    std::fs::write(&file, &autosave).unwrap();
    assert_eq!(decode::checkpoint_folder(&file).as_deref(), Some(checkpoints.as_path()));
    let snapshot = decode::read_file(&file, "/h").unwrap().unwrap();
    let tabs =
        snapshot.windows[0].workspaces[0].layout.tabs().into_iter().cloned().collect::<Vec<_>>();
    assert_eq!(tabs[0].scrollback.as_deref(), Some("from checkpoint"));
    assert_eq!(tabs[1].scrollback, None);

    let quit = session(
        json!([{"stableId": "w", "panels": [terminal(PANEL_A, json!({})), terminal(PANEL_B, json!({"scrollback": "own"}))]}]),
    );
    std::fs::write(&file, &quit).unwrap();
    let snapshot = decode::read_file(&file, "/h").unwrap().unwrap();
    let tabs =
        snapshot.windows[0].workspaces[0].layout.tabs().into_iter().cloned().collect::<Vec<_>>();
    assert_eq!((tabs[0].scrollback.as_deref(), tabs[1].scrollback.as_deref()), (None, Some("own")));

    // A quit save whose only scrollback is too big to bring is still a quit save: no older text returns.
    let quit = session(json!([{"stableId": "w", "panels": [
        terminal(PANEL_A, json!({})),
        terminal(PANEL_B, json!({"scrollback": "x".repeat(4 * 1024 * 1024 + 1)})),
    ]}]));
    std::fs::write(&file, &quit).unwrap();
    let snapshot = decode::read_file(&file, "/h").unwrap().unwrap();
    assert!(snapshot.windows[0].workspaces[0].layout.tabs().iter().all(|t| t.scrollback.is_none()));
    assert_eq!(
        decode::checkpoint_folder(
            &root.path().join("cmux/session-history/session-com.cmuxterm.app-1-w1.json")
        ),
        None
    );
}

/// A damaged session file is skipped for its `-previous` copy; a folder
/// that is gone opens the home folder.
#[test]
fn a_damaged_session_falls_back_to_its_copy_and_a_missing_folder_opens_home() {
    let root = tempfile::tempdir().unwrap();
    let support = root.path().join("support");
    let home = root.path().join("home");
    std::fs::create_dir_all(&home).unwrap();
    write(&support.join("cmux/session-com.cmuxterm.app.json"), "{damaged");
    let previous = support.join("cmux/session-com.cmuxterm.app-previous.json");
    std::fs::write(
        &previous,
        session(json!([{"stableId": "w", "currentDirectory": "/no/such/folder", "panels": []}])),
    )
    .unwrap();
    let finder = Finder::new(&support, Some("com.cmuxterm.app"));
    let save = read::read(&finder, None, &home).unwrap().unwrap();
    assert_eq!(save.source.path, previous.to_string_lossy());
    assert_eq!(save.source.created_at, Some(5.5));
    assert_eq!(save.snapshot.windows[0].workspaces[0].working_directory, home.to_string_lossy());
    assert_eq!(save.backups.len(), 2);
    assert_eq!(save.skipped.len(), 1);

    // One file only, damaged: that is the error.
    let only = support.join("cmux/session-com.cmuxterm.app.json");
    assert!(matches!(read::read(&finder, Some(&only), &home), Err(Error::Json(_))));
    // Nothing saved: no save, no error.
    let empty = Finder::new(&root.path().join("none"), None);
    assert_eq!(read::read(&empty, None, &home), Ok(None));
}

#[test]
fn the_newest_snapshot_is_any_classic_channels_never_another_apps() {
    let root = tempfile::tempdir().unwrap();
    let folder = root.path().join("cmux");
    write(&folder.join("session-com.cmuxterm.app.nightly.json"), "{}");
    write(&folder.join("session-com.other.app.json"), "{}");
    assert_eq!(
        decode::newest_snapshot(root.path()),
        folder.join("session-com.cmuxterm.app.nightly.json")
    );
    let empty = tempfile::tempdir().unwrap();
    assert_eq!(
        decode::newest_snapshot(empty.path()),
        empty.path().join("cmux/session-com.cmuxterm.app.json")
    );
}

/// A panel the layout names again (256 times in each of 16 panes) is placed
/// once, where it is first named: its scrollback is copied once, not once
/// per reference past every input budget.
#[test]
fn a_panel_named_again_in_the_layout_is_placed_once() {
    let scrollback = "x".repeat(2 * 1024 * 1024);
    let pane = json!({"type": "pane", "pane": {"panelIds": vec![PANEL_A; 256]}});
    let mut layout = pane.clone();
    for _ in 0..15 {
        layout = json!({"type": "split", "split": {"first": layout, "second": pane}});
    }
    let snapshot = decode_one(json!({
        "stableId": "w", "currentDirectory": "/tmp",
        "panels": [terminal(PANEL_A, json!({"scrollback": scrollback})), terminal(PANEL_B, json!({}))],
        "layout": {"type": "split", "split": {"first": layout,
            "second": {"type": "pane", "pane": {"panelIds": [PANEL_A, PANEL_B], "selectedPanelId": PANEL_B}}}},
    }));
    let tabs = snapshot.windows[0].workspaces[0].layout.tabs();
    assert_eq!(tabs.len(), 2);
    assert_eq!(tabs[0].scrollback.as_deref().map(str::len), Some(2 * 1024 * 1024));
    assert_eq!(tabs[1].scrollback, None);
    let Layout::Split { second, .. } = &snapshot.windows[0].workspaces[0].layout else { panic!() };
    let Layout::Pane(last) = second.as_ref() else { panic!("{second:?}") };
    assert_eq!(last.tabs.len(), 1);
    assert_eq!(last.selected_tab, 0);
}

/// Ids longer than a ledger step takes (256 bytes) never name a workspace or
/// a group: the workspace takes its derived key and comes over ungrouped.
#[test]
fn ids_too_long_for_the_ledger_are_not_keys() {
    let long = "k".repeat(257);
    let session = serde_json::to_vec(&json!({"version": 1, "windows": [{"tabManager": {
        "workspaces": [
            {"stableId": long, "workspaceId": "short", "currentDirectory": "/tmp", "panels": []},
            {"stableId": long, "currentDirectory": "/tmp", "groupId": long, "panels": []},
            {"stableId": "k".repeat(256), "currentDirectory": "/tmp", "panels": []},
        ],
        "workspaceGroups": [{"id": long, "name": "g"}, {"id": "g", "name": "g"}],
    }}]}))
    .unwrap();
    let snapshot = decode::decode(&session, None, "/h").unwrap();
    let window = &snapshot.windows[0];
    let keys: Vec<&str> =
        window.workspaces.iter().map(|workspace| workspace.key.as_str()).collect();
    assert_eq!(keys[0], "short");
    assert!(keys[1].starts_with("derived:"), "{}", keys[1]);
    assert_eq!(keys[2].len(), 256);
    assert_eq!(window.workspaces[1].group_id, None);
    let groups: Vec<&str> = window.groups.iter().map(|group| group.id.as_str()).collect();
    assert_eq!(groups, ["g"]);
}

/// A read save's scrollback is already the read-only text the new shell
/// prints: a saved title or clipboard write never comes back, and a
/// terminal with nothing printable has none.
#[test]
fn a_read_saves_scrollback_is_its_replay_text() {
    let root = tempfile::tempdir().unwrap();
    let support = root.path().join("support");
    let panels = json!([
        terminal(
            PANEL_A,
            json!({"scrollback": "\u{1b}]0;title\u{07}$ ls\r\n\u{1b}[32mok\u{1b}[0m\r\n"})
        ),
        terminal(PANEL_B, json!({"scrollback": "\u{1b}]52;c;eA==\u{07}\r\n"})),
    ]);
    write(
        &support.join("cmux/session-com.cmuxterm.app.json"),
        &String::from_utf8(session(
            json!([{"stableId": "w", "currentDirectory": "/tmp", "panels": panels}]),
        ))
        .unwrap(),
    );
    let finder = Finder::new(&support, Some("com.cmuxterm.app"));
    let save = read::read(&finder, None, root.path()).unwrap().unwrap();
    let tabs = save.snapshot.windows[0].workspaces[0].layout.tabs();
    assert_eq!(
        tabs[0].scrollback.as_deref(),
        Some("\u{1b}[0m$ ls\n\u{1b}[32mok\u{1b}[0m\u{1b}[0m\n")
    );
    assert_eq!(tabs[1].scrollback, None);
}

/// Classic's per-window Dock (`window.dock`, a `SessionSplitContainerSnapshot`) decodes with its
/// splits, terminal directories, scrollback and browser tabs; an empty dock is skipped (cmux#74660).
#[test]
fn classic_window_dock_decodes_splits_tabs_and_skips_empty_docks() {
    let bytes = serde_json::to_vec(&json!({
        "version": 1,
        "windows": [
            {
                "windowId": "win-1",
                "tabManager": {
                    "selectedWorkspaceIndex": 0,
                    "workspaces": [{"stableId": "ws-1", "currentDirectory": "/tmp", "panels": [terminal(PANEL_A, json!({}))]}]
                },
                "dock": {
                    "focusedPanelId": PANEL_A,
                    "layout": {
                        "type": "split",
                        "split": {
                            "orientation": "vertical",
                            "dividerPosition": 0.4,
                            "first": {"type": "pane", "pane": {"panelIds": [PANEL_A]}},
                            "second": {"type": "pane", "pane": {"panelIds": [PANEL_B]}}
                        }
                    },
                    "panels": [
                        terminal(PANEL_A, json!({"workingDirectory": "/work/app", "scrollback": "$ lazygit\r\n"})),
                        {
                            "id": PANEL_B,
                            "type": "browser",
                            "customTitle": "Docs",
                            "browser": {"urlString": "https://cmux.com/docs"}
                        }
                    ]
                }
            },
            {
                "windowId": "win-empty-dock",
                "tabManager": {"workspaces": []},
                "dock": {"layout": {"type": "pane", "pane": {"panelIds": []}}, "panels": []}
            }
        ]
    }))
    .unwrap();
    let snapshot = decode::decode(&bytes, None, "/home/me").unwrap();
    let dock = snapshot.windows[0].dock.as_ref().expect("window 0 dock decoded");
    assert_eq!(dock.key, "dock:win-1");
    assert_eq!(dock.name, "Dock");
    assert_eq!(dock.working_directory, "/work/app");
    let Layout::Split { orientation, ratio, .. } = &dock.layout else {
        panic!("expected vertical split in dock, got {:?}", dock.layout);
    };
    assert_eq!(*orientation, Orientation::Vertical);
    assert!((*ratio - 0.4).abs() < 1e-6);
    let tabs = dock.layout.tabs();
    assert_eq!(tabs.len(), 2);
    assert_eq!(tabs[0].working_directory.as_deref(), Some("/work/app"));
    assert_eq!(tabs[0].scrollback.as_deref(), Some("$ lazygit\r\n"));
    assert_eq!(tabs[1].url.as_deref(), Some("https://cmux.com/docs"));
    assert_eq!(tabs[1].title.as_deref(), Some("Docs"));
    assert_eq!(snapshot.windows[1].dock, None);

    // Missing local folders in the dock fall back to home, and scrollback replays cleanly.
    let repaired = snapshot.opening_missing_folders("/home/me", &|_| false).replaying_scrollback();
    let repaired_dock = repaired.windows[0].dock.as_ref().unwrap();
    assert_eq!(repaired_dock.working_directory, "/home/me");
    assert_eq!(repaired_dock.layout.tabs()[0].working_directory.as_deref(), Some("/home/me"));
}

#[test]
fn classic_terminal_resume_preserves_only_matching_accounts_and_local_liveness() {
    let agent = json!({"kind":"codex", "sessionId":"test", "launchCommand":{
        "environment":{"CODEX_HOME":"/account one", "OTHER":"ignored"}, "arguments":["ignored"]
    }});
    let snapshot = decode_one(json!({"panels":[
        terminal("a", json!({"agent":agent,"wasAgentRunning":true})),
        terminal("b", json!({"agent":agent,"wasAgentRunning":false})),
        terminal("c", json!({"agent":agent,"isRemoteTerminal":true})),
        terminal("d", json!({"agent":agent,"resumeBinding":{"source":"cli"}})),
    ]}));
    let tabs = snapshot.windows[0].workspaces[0].layout.tabs();
    let first = tabs[0].agent.as_ref().unwrap();
    assert!(first.auto_resume);
    assert_eq!(first.account_directory.as_deref(), Some("/account one"));
    assert!(!serde_json::to_string(first).unwrap().contains("ignored"));
    assert!(tabs[1..].iter().all(|tab| !tab.agent.as_ref().unwrap().auto_resume));
}

#[test]
fn classic_agy_keeps_the_exact_conversation_and_only_resumes_a_running_local_terminal() {
    let binding = json!({
        "source": "agent-hook", "kind": "antigravity", "checkpointId": "saved-id",
        "launchFlavor": {"kind": "local"}, "environment": {"CLAUDE_CONFIG_DIR": "/ignored"}
    });
    let agent = json!({"kind": "antigravity", "sessionId": "saved-id"});
    let snapshot = decode_one(json!({"panels": [
        terminal("live", json!({"agent": agent, "resumeBinding": binding, "wasAgentRunning": true})),
        terminal("ended", json!({"resumeBinding": binding})),
        terminal("remote", json!({"agent": agent, "isRemoteTerminal": true})),
    ]}));
    let tabs = snapshot.windows[0].workspaces[0].layout.tabs();
    assert_eq!(tabs.len(), 3);
    for (index, tab) in tabs.iter().enumerate() {
        let saved = tab.agent.as_ref().unwrap();
        assert_eq!(saved.harness, "antigravity");
        assert_eq!(saved.session_id, "saved-id");
        assert_eq!(saved.auto_resume, index == 0);
        assert_eq!(saved.account_directory, None);
    }
}

#[test]
fn classic_terminal_providers_keep_live_and_ended_ids_but_never_replay_launchers() {
    for kind in [
        "claude",
        "codex",
        "muse",
        "antigravity",
        "grok",
        "pi",
        "omp",
        "campfire",
        "amp",
        "cursor",
        "gemini",
        "kiro",
        "opencode",
        "rovodev",
        "hermes-agent",
        "copilot",
        "codebuddy",
        "factory",
        "qoder",
        "kimi",
        "ollama",
        "custom",
    ] {
        let binding = json!({"source": "agent-hook", "kind": kind, "checkpointId": "saved-id"});
        let agent = json!({"kind": kind, "sessionId": "saved-id",
            "launchCommand": {"executablePath": "/ignored", "arguments": ["--ignored"]}});
        let snapshot = decode_one(json!({"panels": [
            terminal("live", json!({"agent": agent, "resumeBinding": binding,
                "wasAgentRunning": true, "scrollback": "previous output"})),
            terminal("ended", json!({"resumeBinding": binding})),
        ]}));
        let tabs = snapshot.windows[0].workspaces[0].layout.tabs();
        assert_eq!(tabs.len(), 2);
        assert_eq!(tabs[0].scrollback.as_deref(), Some("previous output"));
        assert!(!serde_json::to_string(&snapshot).unwrap().contains("ignored"));
        for (index, tab) in tabs.iter().enumerate() {
            if matches!(kind, "ollama" | "custom") {
                assert!(tab.agent.is_none());
                continue;
            }
            let saved = tab.agent.as_ref().unwrap();
            assert_eq!(saved.harness, kind);
            assert_eq!(saved.session_id, "saved-id");
            assert_eq!(saved.auto_resume, index == 0);
        }
    }
}

#[test]
fn classic_hook_only_resume_requires_a_live_local_terminal_and_explicit_opt_in() {
    let hook = json!({"source": "agent-hook", "kind": "pi", "checkpointId": "saved-id",
        "cwd": "/project", "autoResume": true, "launchFlavor": {"kind": "local"}});
    let live = json!({"resumeBinding": hook, "wasAgentRunning": true});
    let mut panels = vec![terminal("live", live.clone())];
    for (index, (path, value)) in [
        ("/wasAgentRunning", json!(false)),
        ("/wasAgentRunning", Value::Null),
        ("/resumeBinding/autoResume", json!(false)),
        ("/resumeBinding/autoResume", Value::Null),
    ]
    .into_iter()
    .enumerate()
    {
        let mut stopped = live.clone();
        *stopped.pointer_mut(path).unwrap() = value;
        panels.push(terminal(&format!("stopped-{index}"), stopped));
    }
    let mut remote = live.clone();
    remote["isRemoteTerminal"] = json!(true);
    panels.push(terminal("remote", remote));
    let mut conflict = live;
    conflict["agent"] = json!({"kind": "custom", "sessionId": "other-id"});
    panels.push(terminal("conflict", conflict));
    let snapshot = decode_one(json!({"panels": panels}));
    let tabs = snapshot.windows[0].workspaces[0].layout.tabs();
    assert_eq!(tabs.len(), 7);
    for (index, tab) in tabs.iter().enumerate() {
        let agent = tab.agent.as_ref().unwrap();
        assert_eq!(agent.session_id, "saved-id");
        assert_eq!(agent.working_directory.as_deref(), Some("/project"));
        assert_eq!(agent.auto_resume, index == 0);
    }
}

/// Classic 0.65 resumes a Claude that sat at its prompt at quit even when it
/// saved the terminal as `wasAgentRunning: false` (`NormallyEndedClaudeResumePolicy`:
/// no active prompt turn, an agent-hook binding for the same session with
/// auto-resume on). The import used to leave every such Claude typed and
/// waiting, so a Classic -> 2.0 update in place broke the Claude tabs that a
/// Classic relaunch would have brought back.
#[test]
fn classic_claude_idle_at_its_prompt_resumes_like_classic_even_saved_as_not_running() {
    let binding = json!({"source": "agent-hook", "kind": "claude", "checkpointId": "saved-id",
        "cwd": "/repo", "autoResume": true, "launchFlavor": {"kind": "local"}});
    let agent = json!({"kind": "claude", "sessionId": "saved-id", "hadActivePromptTurn": false,
        "workingDirectory": "/repo"});
    let idle = json!({"agent": agent, "resumeBinding": binding, "wasAgentRunning": false});
    let mut panels = vec![terminal("idle", idle.clone())];
    // No turn marker: only a saved stop proves the turn had ended, as in classic.
    let mut unmarked = idle.clone();
    unmarked["agent"].as_object_mut().unwrap().remove("hadActivePromptTurn");
    panels.push(terminal("unmarked", unmarked));
    // Each of these waits for Return, as classic does.
    let mut waiting = Vec::new();
    for (path, value) in [
        ("/agent/hadActivePromptTurn", json!(true)),
        ("/resumeBinding/autoResume", json!(false)),
        ("/resumeBinding/autoResume", Value::Null),
        ("/resumeBinding/source", json!("cli")),
        ("/resumeBinding/checkpointId", json!("other-id")),
        ("/resumeBinding/launchFlavor", json!({"kind": "ssh"})),
        ("/isRemoteTerminal", json!(true)),
    ] {
        let mut held = idle.clone();
        match held.pointer_mut(path) {
            Some(slot) => *slot = value,
            None => held[path.trim_start_matches('/')] = value,
        }
        waiting.push(held);
    }
    // Another harness keeps the process-liveness rule.
    let mut codex = idle;
    codex["agent"]["kind"] = json!("codex");
    codex["resumeBinding"]["kind"] = json!("codex");
    waiting.push(codex);
    for (index, held) in waiting.into_iter().enumerate() {
        panels.push(terminal(&format!("waits-{index}"), held));
    }
    let snapshot = decode_one(json!({"panels": panels}));
    let tabs = snapshot.windows[0].workspaces[0].layout.tabs();
    assert_eq!(tabs.len(), 10);
    for (index, tab) in tabs.iter().enumerate() {
        let agent = tab.agent.as_ref().unwrap();
        assert_eq!(agent.session_id, "saved-id", "tab {index}");
        assert_eq!(agent.auto_resume, index < 2, "tab {index}");
    }
}

/// Claude files a conversation under the folder it started in; `claude
/// --resume <id>` from any other folder finds nothing. Classic's hook binding
/// keeps that folder (`AgentResumeWorkingDirectory` pins it from the
/// transcript), while the agent's own folder follows Claude's later `cd`s.
#[test]
fn classic_claude_resumes_in_the_folder_its_conversation_is_filed_under() {
    let binding = json!({"source": "agent-hook", "kind": "claude", "checkpointId": "saved-id",
        "cwd": "/repo", "autoResume": true, "launchFlavor": {"kind": "local"}});
    let drifted = json!({"kind": "claude", "sessionId": "saved-id", "hadActivePromptTurn": false,
        "workingDirectory": "/repo/worktrees/feature", "launchCommand": {"workingDirectory": "/repo"}});
    let mut other = binding.clone();
    other["checkpointId"] = json!("other-id");
    let codex = json!({"kind": "codex", "sessionId": "saved-id", "workingDirectory": "/repo/sub"});
    let mut codex_binding = binding.clone();
    codex_binding["kind"] = json!("codex");
    let snapshot = decode_one(json!({"panels": [
        terminal("claude", json!({"workingDirectory": "/repo/worktrees/feature",
            "agent": drifted, "resumeBinding": binding, "wasAgentRunning": true})),
        terminal("unbound", json!({"agent": {"kind": "claude", "sessionId": "saved-id",
            "workingDirectory": "/repo/worktrees/feature"}, "resumeBinding": other})),
        terminal("codex", json!({"agent": codex, "resumeBinding": codex_binding,
            "wasAgentRunning": true})),
        terminal("launched", json!({"agent": {"kind": "claude", "sessionId": "saved-id",
            "workingDirectory": "/repo/worktrees/feature",
            "launchCommand": {"workingDirectory": "/repo"}}})),
    ]}));
    let tabs = snapshot.windows[0].workspaces[0].layout.tabs();
    let folders: Vec<_> =
        tabs.iter().map(|tab| tab.agent.as_ref().unwrap().working_directory.as_deref()).collect();
    // A binding for another conversation says nothing about this one's folder;
    // Codex records its folder in the session and reopens where it worked;
    // with no binding, Claude's launch folder beats where it moved to.
    assert_eq!(
        folders,
        [Some("/repo"), Some("/repo/worktrees/feature"), Some("/repo/sub"), Some("/repo")]
    );
}

#[test]
fn classic_missing_agent_directory_uses_launch_folder_before_the_shell_folder() {
    let snapshot = decode_one(json!({"panels": [terminal("a", json!({
        "workingDirectory": "/shell",
        "agent": {"kind": "claude", "sessionId": "saved-id",
            "launchCommand": {"workingDirectory": "/project"}}
    }))]}));
    let tab = snapshot.windows[0].workspaces[0].layout.tabs()[0];
    assert_eq!(tab.agent.as_ref().unwrap().working_directory.as_deref(), Some("/project"));
}

/// Classic's `NormallyEndedClaudeResumePolicy`: a Claude conversation that ended normally resumes on its own after
/// an update when its local hook binding names it with automatic resume on, as classic restored it.
#[test]
fn a_normally_ended_claude_session_resumes_on_its_own_as_in_classic() {
    let binding = |auto: bool, flavor: &str| json!({"source": "agent-hook", "kind": "claude", "checkpointId": "c-1", "autoResume": auto, "launchFlavor": {"kind": flavor}});
    let ended = json!({"kind": "claude", "sessionId": "c-1", "hadActivePromptTurn": false});
    let unmarked = json!({"kind": "claude", "sessionId": "c-1"});
    let mid_turn = json!({"kind": "claude", "sessionId": "c-1", "hadActivePromptTurn": true});
    let codex = json!({"kind": "codex", "sessionId": "c-1", "hadActivePromptTurn": false});
    let codex_binding =
        json!({"source": "agent-hook", "kind": "codex", "checkpointId": "c-1", "autoResume": true});
    let snapshot = decode_one(json!({"panels": [
        terminal("ended", json!({"agent": ended, "resumeBinding": binding(true, "local"), "wasAgentRunning": false})),
        terminal("unmarked", json!({"agent": unmarked, "resumeBinding": binding(true, "local"), "wasAgentRunning": false})),
        terminal("no-consent", json!({"agent": ended, "resumeBinding": binding(false, "local"), "wasAgentRunning": false})),
        terminal("ssh", json!({"agent": ended, "resumeBinding": binding(true, "ssh"), "wasAgentRunning": false})),
        terminal("mid-turn", json!({"agent": mid_turn, "resumeBinding": binding(true, "local"), "wasAgentRunning": false})),
        terminal("remote", json!({"agent": ended, "resumeBinding": binding(true, "local"), "wasAgentRunning": false, "isRemoteTerminal": true})),
        terminal("codex", json!({"agent": codex, "resumeBinding": codex_binding, "wasAgentRunning": false})),
    ]}));
    let resumes: Vec<bool> = snapshot.windows[0].workspaces[0]
        .layout
        .tabs()
        .iter()
        .map(|tab| tab.agent.as_ref().unwrap().auto_resume)
        .collect();
    assert_eq!(resumes, [true, true, false, false, false, false, false]);
}

/// Only a name the person typed is theirs; one classic chose keeps following
/// the workspace's tabs.
#[test]
fn a_typed_workspace_name_is_told_from_one_classic_chose() {
    let named = |extra: serde_json::Value| {
        let mut value = json!({
            "stableId": "w", "currentDirectory": "/tmp",
            "panels": [terminal(PANEL_A, json!({}))],
            "layout": {"type": "pane", "pane": {"panelIds": [PANEL_A]}},
        });
        value.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        decode_one(value).windows[0].workspaces[0].named
    };
    assert!(named(json!({"customTitle": "Backend", "customTitleSource": "user"})));
    assert!(named(json!({"customTitle": "Backend"})), "saves from before the mark");
    assert!(!named(json!({"customTitle": "Backend", "customTitleSource": "auto"})));
    assert!(!named(json!({"processTitle": "vim"})));
}
