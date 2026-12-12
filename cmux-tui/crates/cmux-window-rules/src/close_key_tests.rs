use super::*;

use CloseKey::{Tab, Workspace};
use CloseKeyDecision::{CloseWindow, HideChiefPanel, Run};

/// One row of the close-key table: the case it stands for, the window's facts, the answer.
struct Row {
    case: &'static str,
    facts: CloseKeyFacts,
    expect: CloseKeyDecision,
}

fn facts(key: CloseKey) -> CloseKeyFacts {
    CloseKeyFacts { key, ..CloseKeyFacts::default() }
}

/// A window showing an ordinary workspace with `tabs` closable tabs, `closes` of them focused.
fn workspace(key: CloseKey, tabs: u32, closes: u32) -> CloseKeyFacts {
    CloseKeyFacts { shown_tabs: tabs, tabs_this_key_closes: closes, ..facts(key) }
}

/// A window showing its Home with `tools` closable tabs beside the Chief, `closes` of them focused.
fn home(key: CloseKey, tools: u32, closes: u32) -> CloseKeyFacts {
    CloseKeyFacts {
        shown_is_home: true,
        shown_tabs: tools,
        tabs_this_key_closes: closes,
        ..facts(key)
    }
}

fn rows() -> Vec<Row> {
    vec![
        // 1. A window with only Chief.
        Row { case: "1 only Chief, Cmd-W", facts: home(Tab, 0, 0), expect: CloseWindow },
        Row {
            case: "1 only Chief, Shift-Cmd-W",
            facts: home(Workspace, 0, 0),
            expect: CloseWindow,
        },
        Row {
            case: "1 Chief with another workspace, Cmd-W (H2: nothing)",
            facts: CloseKeyFacts { other_workspaces: 1, ..home(Tab, 0, 0) },
            expect: Run,
        },
        Row {
            case: "1 Chief with another workspace, Shift-Cmd-W (refused: Home stays)",
            facts: CloseKeyFacts { other_workspaces: 1, ..home(Workspace, 0, 0) },
            expect: Run,
        },
        Row {
            case: "1 Chief focused, a tool beside it, Cmd-W",
            facts: home(Tab, 1, 0),
            expect: Run,
        },
        Row { case: "1 the tool beside the Chief, Cmd-W", facts: home(Tab, 1, 1), expect: Run },
        Row {
            case: "1 Chief and a tool, Shift-Cmd-W (refused)",
            facts: home(Workspace, 1, 0),
            expect: Run,
        },
        // 2. Last tab / last workspace.
        Row {
            case: "2 last tab of the last workspace, Cmd-W",
            facts: workspace(Tab, 1, 1),
            expect: CloseWindow,
        },
        Row { case: "2 one of two tabs, Cmd-W", facts: workspace(Tab, 2, 1), expect: Run },
        Row {
            case: "2 both selected tabs, Cmd-W",
            facts: workspace(Tab, 2, 2),
            expect: CloseWindow,
        },
        Row {
            case: "2 last tab, another workspace in the window",
            facts: CloseKeyFacts { other_workspaces: 1, ..workspace(Tab, 1, 1) },
            expect: Run,
        },
        Row {
            case: "2 last tab, a tool open in the window's Home",
            facts: CloseKeyFacts { other_home_tabs: 1, ..workspace(Tab, 1, 1) },
            expect: Run,
        },
        Row {
            case: "2 last workspace, Shift-Cmd-W",
            facts: workspace(Workspace, 3, 1),
            expect: CloseWindow,
        },
        Row {
            case: "2 one of two workspaces, Shift-Cmd-W",
            facts: CloseKeyFacts { other_workspaces: 1, ..workspace(Workspace, 3, 1) },
            expect: Run,
        },
        Row {
            case: "2 an empty workspace alone, Cmd-W",
            facts: workspace(Tab, 0, 0),
            expect: CloseWindow,
        },
        Row {
            case: "2 an empty workspace and another, Cmd-W",
            facts: CloseKeyFacts { other_workspaces: 1, ..workspace(Tab, 0, 0) },
            expect: Run,
        },
        // 3. Only Settings / a browser tab / an agent chat: one tab of any kind is a tab.
        Row {
            case: "3 only a browser tab or a chat, Cmd-W",
            facts: workspace(Tab, 1, 1),
            expect: CloseWindow,
        },
        Row {
            case: "3 a top page over only Chief, Cmd-W",
            facts: CloseKeyFacts { top_page: true, ..home(Tab, 0, 0) },
            expect: CloseWindow,
        },
        Row {
            case: "3 a top page over a workspace with tabs, Cmd-W (refused: no tabs)",
            facts: CloseKeyFacts { top_page: true, ..workspace(Tab, 2, 0) },
            expect: Run,
        },
        // 4. The Chief panel has the keys: it hides, whatever the window holds.
        Row {
            case: "4 Chief panel focused, Cmd-W",
            facts: CloseKeyFacts { chief_panel_has_keys: true, ..workspace(Tab, 1, 1) },
            expect: HideChiefPanel,
        },
        Row {
            case: "4 Chief panel focused, Shift-Cmd-W",
            facts: CloseKeyFacts {
                chief_panel_has_keys: true,
                other_workspaces: 2,
                ..workspace(Workspace, 4, 1)
            },
            expect: HideChiefPanel,
        },
        // 7. A pinned tab closes like any other (cmux-ad i8): its count is a tab's.
        Row {
            case: "7 a lone pinned tab, Cmd-W",
            facts: workspace(Tab, 1, 1),
            expect: CloseWindow,
        },
        // A creation still on its way: the handler cancels it (Cmd-T then Cmd-W).
        Row {
            case: "creation on its way, Cmd-W",
            facts: CloseKeyFacts { settling: true, ..workspace(Tab, 1, 1) },
            expect: Run,
        },
        Row {
            case: "creation on its way over only Chief, Cmd-W",
            facts: CloseKeyFacts { settling: true, ..home(Tab, 0, 0) },
            expect: Run,
        },
    ]
}

#[test]
fn close_key_table() {
    for row in rows() {
        assert_eq!(decide(&row.facts), row.expect, "{}", row.case);
    }
}

#[test]
fn facts_read_from_the_apps_json() {
    let facts: CloseKeyFacts = serde_json::from_value(serde_json::json!({
        "key": "workspace", "shownIsHome": true, "otherWorkspaces": 0
    }))
    .unwrap();
    assert_eq!(facts, home(Workspace, 0, 0));
    assert_eq!(serde_json::to_value(CloseWindow).unwrap(), serde_json::json!("closeWindow"));
}
