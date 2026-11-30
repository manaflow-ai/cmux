//! Mirrors the app's `WorkspaceBlueprint` and `WorkspaceBlueprintBuilder` rules; the JSON vector is
//! `LayoutTemplateTests.blueprint` as Swift's `Codable` writes it.
use super::*;
use serde_json::json;

fn column(root: Node) -> Column {
    Column {
        root,
        ..Default::default()
    }
}

fn screen(columns: Vec<Column>) -> Screen {
    Screen {
        columns,
        ..Default::default()
    }
}

fn blueprint(screens: Vec<Screen>) -> Blueprint {
    Blueprint {
        name: "api".into(),
        screens,
        ..Default::default()
    }
}

fn two_up() -> Blueprint {
    blueprint(vec![screen(vec![column(Node::split(
        Direction::Right,
        0.5,
        Node::pane(vec![Tab::terminal(Some("/tmp"))]),
        Node::pane(vec![Tab::terminal(Some("/var"))]),
    ))])])
}

fn spawn(cwd: &str) -> Spawn {
    Spawn {
        cwd: Some(cwd.into()),
        ..Default::default()
    }
}

#[test]
fn json_is_the_swift_codable_form() {
    let swift = json!({"name": "api", "screens": [{"columns": [{"root": {"split": {
        "direction": "right", "ratio": 0.5,
        "a": {"pane": {"_0": [{"terminal": {"cwd": "/tmp"}}]}},
        "b": {"pane": {"_0": [{"terminal": {"cwd": "/var"}}]}}}}}]}]});
    assert_eq!(serde_json::to_value(two_up()).unwrap(), swift);
    let read: Blueprint = serde_json::from_value(swift).unwrap();
    assert_eq!(read, two_up());
    let page: Tab = serde_json::from_value(json!({"browser": {"url": "https://a", "engine": "cef"}})).unwrap();
    assert_eq!(
        page,
        Tab::Browser {
            url: "https://a".into(),
            engine: Some(Engine::Cef),
            profile: None
        }
    );
}

#[test]
fn first_directory_is_the_first_terminal_with_one() {
    let bp = blueprint(vec![
        screen(vec![column(Node::pane(vec![
            Tab::browser("https://a"),
            Tab::terminal(None),
        ]))]),
        screen(vec![column(Node::split(
            Direction::Down,
            0.5,
            Node::pane(vec![Tab::terminal(Some("/one"))]),
            Node::pane(vec![Tab::terminal(Some("/two"))]),
        ))]),
    ]);
    assert_eq!(bp.first_directory(), Some("/one"));
    assert_eq!(blueprint(vec![]).first_directory(), None);
}

#[test]
fn without_browser_tabs_collapses_empty_panes_columns_and_screens() {
    let mut bp = blueprint(vec![
            Screen {
                name: Some("main".into()),
                columns: vec![
                    column(Node::split(
                        Direction::Right,
                        0.3,
                        Node::pane(vec![Tab::browser("https://a")]),
                        Node::pane(vec![Tab::terminal(Some("/b")), Tab::browser("https://b")]),
                    )),
                    column(Node::pane(vec![Tab::browser("https://c")])),
                ],
                ..Default::default()
            },
            screen(vec![column(Node::pane(vec![Tab::browser("https://d")]))]),
        ]);
    bp.color = Some("red".into());
    let kept = bp.without_browser_tabs(Some("/fallback"));
    assert_eq!(kept.color.as_deref(), Some("red"));
    assert_eq!(
        kept.screens,
        vec![Screen {
            name: Some("main".into()),
            columns: vec![column(Node::pane(vec![Tab::terminal(Some("/b"))]))],
            ..Default::default()
        }]
    );

    let pages = blueprint(vec![screen(vec![column(Node::pane(vec![Tab::browser("https://a")]))])]);
    assert_eq!(
        pages.without_browser_tabs(Some("/fallback")).screens,
        vec![screen(vec![column(Node::pane(vec![Tab::terminal(Some("/fallback"))]))])]
    );
}

#[test]
fn node_tabs_and_pane_count_are_depth_first() {
    let root = two_up().screens[0].columns[0].root.clone();
    assert_eq!(root.pane_count(), 2);
    assert_eq!(
        root.tabs(),
        vec![&Tab::terminal(Some("/tmp")), &Tab::terminal(Some("/var"))]
    );
}

fn tabs_of(entries: &[(&str, Vec<Tab>)]) -> HashMap<String, Vec<Tab>> {
    entries.iter().map(|(pane, tabs)| (pane.to_string(), tabs.clone())).collect()
}

fn leaf(pane: &str) -> Layout {
    Layout::Leaf { pane: pane.into() }
}

#[test]
fn capture_folds_a_stack_into_equal_down_splits_and_drops_empty_panes() {
    let tabs = tabs_of(&[
        ("p1", vec![Tab::terminal(Some("/1"))]),
        ("p2", vec![Tab::terminal(Some("/2"))]),
        ("p3", vec![Tab::terminal(Some("/3"))]),
        ("empty", vec![]),
    ]);
    let stack = Layout::Stack {
        panes: vec!["p1".into(), "empty".into(), "p2".into(), "p3".into()],
    };
    let one = |cwd: &str| Node::pane(vec![Tab::terminal(Some(cwd))]);
    assert_eq!(
        capture(&stack, &tabs),
        Some(Node::split(
            Direction::Down,
            1.0 / 3.0,
            one("/1"),
            Node::split(Direction::Down, 0.5, one("/2"), one("/3"))
        ))
    );
    let split = Layout::Split {
        id: Some("s".into()),
        direction: Direction::Right,
        ratio: 0.4,
        a: Box::new(leaf("empty")),
        b: Box::new(leaf("p2")),
    };
    assert_eq!(capture(&split, &tabs), Some(one("/2")));
    assert_eq!(capture(&Layout::Unknown, &tabs), None);
    assert_eq!(capture(&Layout::Stack { panes: vec![] }, &tabs), None);
}

#[test]
fn capture_screen_keeps_terminals_and_pages_but_not_remote_or_chat_tabs() {
    let source = SourceScreen {
        name: Some("s".into()),
        layout: leaf("p"),
        panes: [(
            "p".to_string(),
            vec![
                SourceTab {
                    cwd: Some("/w".into()),
                    ..Default::default()
                },
                SourceTab {
                    kind: SourceKind::Browser,
                    url: Some("https://a".into()),
                    browser_engine: Some("cef".into()),
                    browser_profile_id: Some("work".into()),
                    ..Default::default()
                },
                SourceTab {
                    kind: SourceKind::Browser,
                    browser_engine: Some("bogus".into()),
                    ..Default::default()
                },
                SourceTab {
                    kind: SourceKind::Conversation,
                    ..Default::default()
                },
                SourceTab {
                    kind: SourceKind::RemoteTerminal,
                    ..Default::default()
                },
            ],
        )]
        .into(),
        ..Default::default()
    };
    let got = capture_screen(&source).unwrap();
    assert_eq!(got.name.as_deref(), Some("s"));
    assert_eq!(
        got.columns,
        vec![column(Node::pane(vec![
            Tab::terminal(Some("/w")),
            Tab::Browser {
                url: "https://a".into(),
                engine: Some(Engine::Cef),
                profile: Some("work".into())
            },
        ]))]
    );

    // Scrolling columns win over the screen's layout and keep their widths.
    let scrolling = SourceScreen {
        columns: vec![
            SourceColumn {
                width: Some(0.5),
                layout: leaf("p"),
                ..Default::default()
            },
            SourceColumn {
                width: Some(0.5),
                layout: Layout::Unknown,
                ..Default::default()
            },
        ],
        ..Default::default()
    };
    let mut scrolling = SourceScreen {
        panes: source.panes.clone(),
        ..scrolling
    };
    scrolling.name = source.name.clone();
    let got = capture_screen(&scrolling).unwrap();
    assert_eq!(got.columns.len(), 1);
    assert_eq!(got.columns[0].width, Some(0.5));

    let chat_only = SourceScreen {
        panes: [(
            "p".to_string(),
            vec![SourceTab {
                kind: SourceKind::Conversation,
                ..Default::default()
            }],
        )]
        .into(),
        layout: leaf("p"),
        ..Default::default()
    };
    assert_eq!(capture_screen(&chat_only), None);
}

#[test]
fn plan_splits_keep_the_original_pane_as_a_and_start_b_in_its_first_terminal() {
    assert_eq!(
        plan(&two_up(), &BuildFacts::default()),
        vec![Step::Split {
            pane: 0,
            direction: Direction::Right,
            options: spawn("/var"),
            new_pane: 1
        }]
    );
}

#[test]
fn plan_columns_screens_and_tabs_in_daemon_order() {
    let bp = blueprint(vec![
        screen(vec![
            column(Node::pane(vec![
                Tab::terminal(Some("/a")),
                Tab::terminal(Some("/a2")),
                Tab::browser("https://x"),
            ])),
            Column {
                width: Some(0.6),
                root: Node::split(
                    Direction::Down,
                    0.5,
                    Node::pane(vec![Tab::terminal(Some("/b"))]),
                    Node::pane(vec![Tab::terminal(Some("/c"))]),
                ),
                ..Default::default()
            },
        ]),
        screen(vec![column(Node::pane(vec![Tab::terminal(Some("/d"))]))]),
    ]);
    let facts = BuildFacts {
        browsers: true,
        default_engine: Engine::Cef,
        ..Default::default()
    };
    assert_eq!(
        plan(&bp, &facts),
        vec![
            Step::NewTab {
                pane: 0,
                options: spawn("/a2")
            },
            Step::BrowserTab {
                pane: 0,
                url: "https://x".into(),
                engine: Engine::Cef,
                profile: None
            },
            Step::NewColumn {
                pane: 0,
                width: Some(0.6),
                options: spawn("/b"),
                new_pane: 1
            },
            Step::Split {
                pane: 1,
                direction: Direction::Down,
                options: spawn("/c"),
                new_pane: 2
            },
            Step::NewScreen { new_pane: 3 },
        ]
    );
    assert!(plan(&blueprint(vec![]), &facts).is_empty());
}

#[test]
fn plan_a_page_first_pane_closes_its_placeholder_unless_browsers_are_off() {
    let bp = blueprint(vec![screen(vec![column(Node::pane(vec![
        Tab::Browser {
            url: "https://a".into(),
            engine: Some(Engine::Webkit),
            profile: Some("work".into()),
        },
        Tab::terminal(Some("/t")),
    ]))])]);
    let on = BuildFacts {
        browsers: true,
        default_engine: Engine::Cef,
        ..Default::default()
    };
    assert_eq!(
        plan(&bp, &on),
        vec![
            Step::BrowserTab {
                pane: 0,
                url: "https://a".into(),
                engine: Engine::Webkit,
                profile: Some("work".into())
            },
            Step::NewTab {
                pane: 0,
                options: spawn("/t")
            },
            Step::CloseInitial { pane: 0 },
        ]
    );
    assert_eq!(
        plan(&bp, &BuildFacts::default()),
        vec![Step::NewTab {
            pane: 0,
            options: spawn("/t")
        }]
    );
}

#[test]
fn plan_a_replay_terminal_gets_the_replay_environment_plus_its_file() {
    let replay = |cwd: &str, file: &str| Tab::Terminal {
        cwd: Some(cwd.into()),
        replay: Some(file.into()),
    };
    let bp = blueprint(vec![screen(vec![column(Node::split(
        Direction::Right,
        0.5,
        Node::pane(vec![Tab::terminal(Some("/a")), replay("/a", "/r1")]),
        Node::pane(vec![replay("/b", "/r2")]),
    ))])]);
    let facts = BuildFacts {
        replay_environment: [
            ("PATH".to_string(), "/bin".to_string()),
            (REPLAY_KEY.to_string(), "/old".to_string()),
        ]
        .into(),
        ..Default::default()
    };
    let env = |file: &str| {
        Some(BTreeMap::from([
            ("PATH".to_string(), "/bin".to_string()),
            (REPLAY_KEY.to_string(), file.to_string()),
        ]))
    };
    assert_eq!(
        plan(&bp, &facts),
        vec![
            Step::Split {
                pane: 0,
                direction: Direction::Right,
                options: Spawn {
                    env: env("/r2"),
                    ..spawn("/b")
                },
                new_pane: 1
            },
            Step::NewTab {
                pane: 0,
                options: Spawn {
                    env: env("/r1"),
                    ..spawn("/a")
                }
            },
        ]
    );
}

#[test]
fn plan_a_split_whose_b_starts_with_a_page_spawns_a_bare_terminal() {
    let bp = blueprint(vec![screen(vec![column(Node::split(
        Direction::Down,
        0.5,
        Node::pane(vec![Tab::terminal(Some("/a"))]),
        Node::pane(vec![Tab::browser("https://b")]),
    ))])]);
    let steps = plan(&bp, &BuildFacts::default());
    assert_eq!(
        steps,
        vec![Step::Split {
            pane: 0,
            direction: Direction::Down,
            options: Spawn::default(),
            new_pane: 1
        }]
    );
}

fn built_split(id: Option<&str>, ratio: f64, a: Layout, b: Layout) -> Layout {
    Layout::Split {
        id: id.map(String::from),
        direction: Direction::Right,
        ratio,
        a: Box::new(a),
        b: Box::new(b),
    }
}

fn update(split: &str, ratio: f64) -> RatioUpdate {
    RatioUpdate {
        split: split.into(),
        ratio,
        ..Default::default()
    }
}

#[test]
fn ratio_updates_walk_both_trees_and_skip_close_or_unnamed_splits() {
    let one = || Node::pane(vec![Tab::terminal(None)]);
    let bp = blueprint(vec![screen(vec![column(Node::split(
        Direction::Right,
        0.3,
        Node::split(Direction::Down, 0.7, one(), one()),
        Node::split(Direction::Down, 0.5, one(), one()),
    ))])]);
    let built = vec![vec![built_split(
        Some("root"),
        0.5,
        built_split(Some("left"), 0.5, leaf("a"), leaf("b")),
        built_split(None, 0.2, leaf("c"), leaf("d")),
    )]];
    assert_eq!(
        ratio_updates(&bp, &built),
        vec![
            update("root", 0.3),
            update("left", 0.7),
        ]
    );
    let within = vec![vec![built_split(
        Some("root"),
        0.3005,
        leaf("a"),
        leaf("b"),
    )]];
    assert!(ratio_updates(&bp, &within).is_empty());
    assert!(ratio_updates(&bp, &[]).is_empty());
}
