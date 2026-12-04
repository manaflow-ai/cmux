//! Parity with the Swift classic import these rules came from: the cases of ClassicImportTests
//! (split shapes, panels that close up, pages, agents, scrollback, SSH and Cloud VM
//! workspaces), replayed on the layout the daemon sends.

use super::*;
use serde_json::json;

fn terminal(cwd: &str, title: &str) -> Tab {
    Tab { working_directory: Some(cwd.into()), title: Some(title.into()), ..Tab::default() }
}

fn page(url: &str) -> Tab {
    Tab { url: Some(url.into()), title: Some("Docs".into()), ..Tab::default() }
}

fn pane(tabs: Vec<Tab>) -> Layout {
    Layout::Pane(Pane { tabs, selected_tab: 0 })
}

fn split(orientation: Orientation, first: Layout, second: Layout) -> Layout {
    Layout::Split(Split {
        orientation,
        ratio: 0.5,
        first: Box::new(first),
        second: Box::new(second),
    })
}

/// The shape string the Swift tests read: `right(api,logs|down(web|db))`.
fn shape(node: &Node) -> String {
    match node {
        Node::Pane { tabs } => tabs
            .iter()
            .map(|tab| match tab {
                BlueprintTab::Terminal { cwd, .. } => {
                    cwd.as_deref().and_then(|cwd| cwd.rsplit('/').next()).unwrap_or("").to_string()
                }
                BlueprintTab::Browser { url } => format!("browser:{url}"),
            })
            .collect::<Vec<_>>()
            .join(","),
        Node::Split { direction, a, b, .. } => {
            let word = if *direction == Direction::Right { "right" } else { "down" };
            format!("{word}({}|{})", shape(a), shape(b))
        }
    }
}

/// The `splits` fixture: api and logs as tabs of one pane; right: web over db.
fn splits() -> Layout {
    split(
        Orientation::Horizontal,
        pane(vec![terminal("/p/api", "api"), terminal("/p/api/logs", "logs")]),
        split(
            Orientation::Vertical,
            pane(vec![terminal("/p/web", "web")]),
            pane(vec![terminal("/p/db", "db")]),
        ),
    )
}

fn facts(layout: Layout) -> WorkspaceFacts {
    WorkspaceFacts { layout, remote: false, left_out_panels: false, browsers: true }
}

#[test]
fn import_keeps_the_classic_split_workspace() {
    let plan = open_plan(&facts(splits()));
    assert_eq!(plan.node.as_ref().map(shape).as_deref(), Some("right(api,logs|down(web|db))"));
    assert!(!plan.left_tabs && !plan.left_ssh_scrollback);
}

#[test]
fn a_pane_of_panels_that_do_not_come_over_closes_up() {
    // The daemon drops the markdown panel and flags it; a pane left empty closes up.
    let layout = split(
        Orientation::Horizontal,
        pane(vec![terminal("/p/api", "api"), terminal("/p/api/logs", "logs")]),
        split(Orientation::Vertical, pane(vec![terminal("/p/web", "web")]), pane(vec![])),
    );
    let plan = open_plan(&WorkspaceFacts { left_out_panels: true, ..facts(layout) });
    assert_eq!(plan.node.as_ref().map(shape).as_deref(), Some("right(api,logs|web)"));
    assert!(plan.left_tabs);
}

#[test]
fn browser_tabs_come_over_with_their_urls() {
    let layout = split(
        Orientation::Horizontal,
        pane(vec![terminal("/p/app", "app")]),
        pane(vec![page("https://example.com/docs"), page("https://example.org/")]),
    );
    let plan = open_plan(&facts(layout.clone()));
    assert_eq!(
        plan.node.as_ref().map(shape).as_deref(),
        Some("right(app|browser:https://example.com/docs,browser:https://example.org/)")
    );
    // A daemon without browser tabs: the pages' pane closes up.
    let plan = open_plan(&WorkspaceFacts { browsers: false, ..facts(layout) });
    assert_eq!(plan.node.as_ref().map(shape).as_deref(), Some("app"));
}

#[test]
fn a_workspace_with_nothing_that_comes_over_does_not_open() {
    let plan = open_plan(&WorkspaceFacts {
        browsers: false,
        left_out_panels: true,
        ..facts(pane(vec![page("https://a/")]))
    });
    assert_eq!(plan.layout, None);
    assert_eq!(plan.node, None);
    // The panels it left still count.
    assert!(plan.left_tabs);
}

#[test]
fn an_agent_session_comes_over_as_its_chat_in_its_folder() {
    let agent = Tab {
        working_directory: Some("/p/proj".into()),
        title: Some("claude".into()),
        agent: Some(Agent {
            harness: "claude".into(),
            session_id: "7f3c".into(),
            working_directory: Some("/p/proj/docs".into()),
        }),
        scrollback: Some("history".into()),
        ..Tab::default()
    };
    let layout =
        split(Orientation::Vertical, pane(vec![terminal("/p/app", "app")]), pane(vec![agent]));
    let plan = open_plan(&facts(layout.clone()));
    let node = plan.node.unwrap_or(Node::Pane { tabs: vec![] });
    assert_eq!(shape(&node), "down(app|docs)");
    // Its terminal replays nothing: the chat has the session's own history.
    let Node::Split { b, .. } = node else { panic!("not a split") };
    assert_eq!(
        *b,
        Node::Pane {
            tabs: vec![BlueprintTab::Terminal { cwd: Some("/p/proj/docs".into()), replay: false }]
        }
    );
    assert_eq!(
        chats(&layout, 2, true),
        vec![Chat {
            index: 1,
            harness: "claude".into(),
            session_id: "7f3c".into(),
            cwd: Some("/p/proj/docs".into())
        }]
    );
    // An SSH workspace's agent stays a terminal; a tab never placed gets no chat.
    assert!(chats(&layout, 2, false).is_empty());
    assert!(chats(&layout, 1, true).is_empty());
}

#[test]
fn a_chat_without_the_agents_folder_opens_in_the_tabs() {
    let tab = Tab {
        working_directory: Some("/p/tab".into()),
        agent: Some(Agent {
            harness: "codex".into(),
            session_id: "s".into(),
            working_directory: None,
        }),
        ..Tab::default()
    };
    let layout = pane(vec![tab]);
    assert_eq!(
        chats(&layout, 1, true).first().and_then(|chat| chat.cwd.clone()).as_deref(),
        Some("/p/tab")
    );
    assert_eq!(
        blueprint_node(&layout, true),
        Node::Pane {
            tabs: vec![BlueprintTab::Terminal { cwd: Some("/p/tab".into()), replay: false }]
        }
    );
}

#[test]
fn each_split_terminal_gets_its_own_scrollback() {
    let with = |cwd: &str, title: &str| Tab {
        scrollback: Some(format!("saved in {title}\n")),
        ..terminal(cwd, title)
    };
    let layout = split(
        Orientation::Horizontal,
        pane(vec![terminal("/p/api", "api"), with("/p/api/logs", "logs")]),
        split(
            Orientation::Vertical,
            pane(vec![with("/p/web", "web")]),
            pane(vec![with("/p/db", "db")]),
        ),
    );
    let Some(node) = open_plan(&facts(layout)).node else { panic!("no node") };
    let replays: Vec<bool> = terminals(&node).into_iter().map(|(_, replay)| replay).collect();
    assert_eq!(replays, vec![false, true, true, true]);
}

fn terminals(node: &Node) -> Vec<(Option<String>, bool)> {
    match node {
        Node::Pane { tabs } => tabs
            .iter()
            .filter_map(|tab| match tab {
                BlueprintTab::Terminal { cwd, replay } => Some((cwd.clone(), *replay)),
                BlueprintTab::Browser { .. } => None,
            })
            .collect(),
        Node::Split { a, b, .. } => terminals(a).into_iter().chain(terminals(b)).collect(),
    }
}

#[test]
fn empty_scrollback_replays_nothing() {
    let tab = Tab { scrollback: Some(String::new()), ..terminal("/p/a", "a") };
    assert_eq!(
        terminals(&blueprint_node(&pane(vec![tab]), true)),
        vec![(Some("/p/a".into()), false)]
    );
}

#[test]
fn an_ssh_terminals_scrollback_stays_behind_and_the_workspace_still_opens() {
    let tab =
        Tab { scrollback: Some("remote build log\n".into()), ..terminal("/home/cmux", "box") };
    let plan = open_plan(&WorkspaceFacts { remote: true, ..facts(pane(vec![tab.clone()])) });
    assert!(plan.left_ssh_scrollback);
    assert_eq!(plan.node.as_ref().map(terminals), Some(vec![(Some("/home/cmux".into()), false)]));
    // A local workspace replays it and leaves nothing.
    let plan = open_plan(&facts(pane(vec![tab])));
    assert!(!plan.left_ssh_scrollback);
    assert_eq!(plan.node.as_ref().map(terminals), Some(vec![(Some("/home/cmux".into()), true)]));
    // An SSH workspace without scrollback leaves none behind.
    let plan =
        open_plan(&WorkspaceFacts { remote: true, ..facts(pane(vec![terminal("/h", "h")])) });
    assert!(!plan.left_ssh_scrollback);
}

#[test]
fn keeping_follows_the_selected_tab_and_falls_back_to_the_first() {
    let tabs = vec![page("https://a/"), terminal("/p/a", "a"), terminal("/p/b", "b")];
    let selected = |n: i64| Layout::Pane(Pane { tabs: tabs.clone(), selected_tab: n });
    let only_terminals = |tab: &Tab| tab.url.is_none();
    let kept = |n: i64| match selected(n).keeping(&only_terminals) {
        Some(Layout::Pane(pane)) => pane.selected_tab,
        _ => -1,
    };
    assert_eq!(kept(2), 1);
    // The selected page left: the first kept tab.
    assert_eq!(kept(0), 0);
    // Out of range either way: the first.
    assert_eq!(kept(9), 0);
    assert_eq!(kept(-1), 0);
}

#[test]
fn renames_name_each_placed_tab_with_a_title() {
    let untitled = Tab { title: Some(String::new()), ..terminal("/p/x", "") };
    let layout = split(
        Orientation::Horizontal,
        pane(vec![terminal("/p/api", "api"), untitled]),
        pane(vec![page("https://a/"), terminal("/p/c", "c")]),
    );
    assert_eq!(
        renames(&layout, 3),
        vec![
            Rename { index: 0, title: "api".into(), page: false },
            Rename { index: 2, title: "Docs".into(), page: true },
        ]
    );
    assert!(renames(&layout, 0).is_empty());
}

#[test]
fn summary_merge_adds_counts_and_ors_what_stayed() {
    let mut run = Summary { opened: 2, settings_only: true, already_here: 1, ..Summary::default() };
    run.merge(&Summary {
        opened: 1,
        left_ssh: true,
        left_tabs: true,
        already_here: 2,
        ..Summary::default()
    });
    run.merge(&Summary {
        left_cloud_vms: true,
        left_ssh_scrollback: true,
        settings_only: false,
        ..Summary::default()
    });
    assert_eq!(
        run,
        Summary {
            opened: 3,
            settings_only: true,
            left_cloud_vms: true,
            left_ssh: true,
            left_ssh_scrollback: true,
            left_tabs: true,
            already_here: 3,
        }
    );
    // settings_only is the run's own: a workspace's never sets it.
    let mut run = Summary::default();
    run.merge(&Summary { settings_only: true, ..Summary::default() });
    assert!(!run.settings_only);
}

#[test]
fn an_ssh_workspace_opens_on_its_destination() {
    assert_eq!(ssh_destination("cmux@127.0.0.1", Some(2222)), "cmux@127.0.0.1:2222");
    assert_eq!(ssh_destination("cmux@box", Some(22)), "cmux@box");
    assert_eq!(ssh_destination("box", None), "box");
    assert_eq!(ssh_destination("me@::1", Some(2200)), "me@[::1]:2200");
    assert_eq!(ssh_destination("[::1]", None), "[::1]");
    assert_eq!(ssh_destination("a@b@host", None), "a@b@host");
}

#[test]
fn progress_is_the_share_handled() {
    assert!((progress(1, 4) - 0.25).abs() < f64::EPSILON);
    assert!((progress(0, 0) - 0.0).abs() < f64::EPSILON);
    assert!((progress(3, 3) - 1.0).abs() < f64::EPSILON);
}

#[test]
fn the_daemons_layout_json_decodes() {
    let layout: Layout = serde_json::from_value(json!({
        "split": {
            "orientation": "vertical",
            "ratio": 0.4,
            "first": {"pane": {"tabs": [{"working_directory": "/p/a", "title": "a"}], "selected_tab": 0}},
            "second": {"pane": {"tabs": [{"url": "https://x/", "agent": null}]}}
        }
    }))
    .unwrap_or(pane(vec![]));
    assert_eq!(shape(&blueprint_node(&layout, true)), "down(a|browser:https://x/)");
    let Layout::Split(split) = layout else { panic!("not a split") };
    assert!((split.ratio - 0.4).abs() < f64::EPSILON);
}
