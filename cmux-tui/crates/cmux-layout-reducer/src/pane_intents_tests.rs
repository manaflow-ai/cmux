//! The pane intent rules, case by case as the Swift branches read (`PaneController`,
//! `+Intents`, `+Groups`), plus exhaustive walks of the boolean facts against a direct
//! transliteration of the Swift expressions.

use super::*;

fn bools(n: usize) -> impl Iterator<Item = Vec<bool>> {
    (0..1u32 << n).map(move |bits| (0..n).map(|i| bits & (1 << i) != 0).collect())
}

#[test]
fn strip_chrome_matches_the_swift_expressions_for_every_fact() {
    let tabs = [None, Some("a".to_string()), Some("b".to_string())];
    for b in bools(6) {
        for shown in &tabs {
            for record in &tabs {
                let facts = StripChromeFacts {
                    hides_tab_bar: b[0],
                    app_workspace: b[1],
                    pinned_dock: b[2],
                    dock_hides_tab_bar: b[3],
                    docked_workspaces: b[4],
                    window_dock_hides_tab_bar: b[5],
                    first_shown_tab: shown.clone(),
                    first_record_tab: record.clone(),
                };
                // `dock.map { hidesTabBar } ?? false || (tunable && docks.hidesTabBar)`
                let home_chief = (b[2] && b[3]) || (b[4] && b[5]);
                let chrome = strip_chrome(&facts);
                assert_eq!(chrome.home_chief, home_chief);
                assert_eq!(chrome.hides_strip, b[0] || b[1] || home_chief);
                assert_eq!(chrome.vertical_tabs_refused, b[0] || b[1] || home_chief || b[2]);
                assert_eq!(chrome.keeps_first_tab, b[2] && shown == record);
                assert_eq!(chrome.takes_new_tabs, !b[2]);
            }
        }
    }
}

#[test]
fn a_pinned_dock_with_no_tabs_keeps_its_first_tab_as_swift_compares_optionals() {
    let chrome = strip_chrome(&StripChromeFacts { pinned_dock: true, ..Default::default() });
    assert!(chrome.keeps_first_tab);
    assert!(!chrome.takes_new_tabs);
}

#[test]
fn a_hidden_first_tab_frees_the_first_slot() {
    let chrome = strip_chrome(&StripChromeFacts {
        pinned_dock: true,
        first_shown_tab: Some("b".into()),
        first_record_tab: Some("a".into()),
        ..Default::default()
    });
    assert!(!chrome.keeps_first_tab);
}

#[test]
fn after_apply_follows_the_three_branches() {
    let id = |s: &str| Some(s.to_string());
    let new_page = AfterApplyFacts {
        selected_new: true,
        selected: id("t"),
        selected_is_new_tab_page: true,
        ..Default::default()
    };
    assert_eq!(after_apply(&new_page), ShowSelection::Present);
    assert_eq!(
        after_apply(&AfterApplyFacts { selected_content_alive: true, ..new_page.clone() }),
        ShowSelection::ShowNow
    );
    assert_eq!(
        after_apply(&AfterApplyFacts { selected: None, ..new_page.clone() }),
        ShowSelection::ShowNow
    );
    let moved = AfterApplyFacts { selected: id("b"), current: id("a"), ..Default::default() };
    assert_eq!(after_apply(&moved), ShowSelection::Present);
    let same = AfterApplyFacts { selected: id("a"), current: id("a"), ..Default::default() };
    assert_eq!(after_apply(&same), ShowSelection::NextFrame);
    assert_eq!(after_apply(&AfterApplyFacts::default()), ShowSelection::NextFrame);
}

#[test]
fn select_matches_the_swift_expressions_for_every_fact() {
    use SelectSource::*;
    for source in [Mouse, Keyboard, Cli, Palette, Programmatic] {
        for b in bools(4) {
            let facts = SelectFacts {
                source,
                already_selected: b[0],
                has_workspace: b[1],
                view_change_allowed: b[2],
                persons_action: b[3],
            };
            let plan = select(&facts);
            let user = source != Programmatic;
            assert_eq!(plan.times_switch, !b[0] && (b[1] || b[2]));
            assert_eq!(plan.ends_openers, user && !b[0]);
            assert_eq!(plan.person_selects, user && !b[0] && source != Cli && b[3]);
            let route = if b[1] {
                SelectRoute::Focus
            } else if b[2] {
                SelectRoute::Apply
            } else {
                SelectRoute::Drop
            };
            assert_eq!(plan.route, route);
        }
    }
}

#[test]
fn new_terminal_flags_match_the_swift_expressions_for_every_fact() {
    for b in bools(9) {
        let facts = NewTerminalFacts {
            typing: b[0],
            typing_ahead: b[1],
            from_selected_tab: b[2],
            daemon_resolves_cwd: b[3],
            placement_owner: b[4],
            has_then: b[5],
            home_placement: b[6],
            has_selected_agent: b[7],
            has_workspace: b[8],
            ..Default::default()
        };
        let plan = new_terminal(&facts);
        let owns = b[4] || (!b[5] && b[6]);
        assert_eq!(plan.owns_placement, owns);
        assert_eq!(plan.select_here, !owns);
        assert_eq!(plan.home_places, !b[5]);
        assert_eq!(plan.asks_agent, b[2] && !b[3] && b[7]);
        assert_eq!(plan.tries_remote, b[2] && !b[0] && !b[1]);
        assert_eq!(plan.holds_window_keys, b[8] && !b[0] && !b[1]);
        assert_eq!(plan.may_be_optimistic, !b[0] && !b[1]);
    }
}

#[test]
fn new_terminal_start_folder_follows_the_swift_chain() {
    let s = |v: &str| Some(v.to_string());
    let options = [None, s("x")];
    for b in bools(3) {
        for cwd in &options {
            for agent in &[None, s("agent")] {
                for inherited in &[None, s("inh")] {
                    for selected in &[None, s("sel")] {
                        let facts = NewTerminalFacts {
                            cwd: cwd.clone(),
                            from_selected_tab: b[0],
                            daemon_resolves_cwd: b[1],
                            daemon_is_local: b[2],
                            agent_terminal_folder: agent.clone(),
                            inherited: inherited.clone(),
                            selected_tab_cwd: selected.clone(),
                            ..Default::default()
                        };
                        // `daemonResolvesCwd ? cwd : cwd ?? (fromSelectedTab ? (isLocal ? nil : folder) ?? inherited : nil) ?? selectedTab?.cwd`
                        let expected = if b[1] {
                            cwd.clone()
                        } else {
                            let beside = if b[0] {
                                (if b[2] { None } else { agent.clone() }).or(inherited.clone())
                            } else {
                                None
                            };
                            cwd.clone().or(beside).or(selected.clone())
                        };
                        assert_eq!(new_terminal(&facts).cwd, expected);
                    }
                }
            }
        }
    }
}

#[test]
fn a_local_daemon_never_takes_the_agent_terminal_folder() {
    let facts = NewTerminalFacts {
        from_selected_tab: true,
        daemon_is_local: true,
        agent_terminal_folder: Some("/remote".into()),
        selected_tab_cwd: Some("/sel".into()),
        ..Default::default()
    };
    assert_eq!(new_terminal(&facts).cwd.as_deref(), Some("/sel"));
}

#[test]
fn close_routes_go_in_the_swift_order() {
    let id = |id: &str| CloseIdFacts { id: id.into(), ..Default::default() };
    assert_eq!(
        close_route(&CloseIdFacts { is_mirror: true, has_tab: true, ..id("local-browser:1") }),
        CloseRoute::Mirror
    );
    assert_eq!(
        close_route(&CloseIdFacts { local_tab_closed: true, ..id("local-browser:1") }),
        CloseRoute::LocalBrowser
    );
    assert_eq!(
        close_route(&CloseIdFacts { local_tab_closed: true, creation_cancelled: true, ..id("t") }),
        CloseRoute::LocalTab
    );
    assert_eq!(
        close_route(&CloseIdFacts { creation_cancelled: true, has_tab: true, ..id("t") }),
        CloseRoute::Creation
    );
    assert_eq!(close_route(&CloseIdFacts { has_tab: true, ..id("t") }), CloseRoute::Daemon);
    assert_eq!(close_route(&id("t")), CloseRoute::Skip);
    // The prefix is the whole `local-browser:` marker.
    assert_eq!(
        close_route(&CloseIdFacts { has_tab: true, ..id("local-browser") }),
        CloseRoute::Daemon
    );
}

#[test]
fn close_settle_matches_the_swift_branches_for_every_fact() {
    for b in bools(4) {
        let facts = CloseSettleFacts {
            has_transaction: b[0],
            failed: b[1],
            unknown: b[2],
            has_sequence: b[3],
        };
        let plan = close_settle(&facts);
        let settle = match (b[0], b[1], b[2], b[3]) {
            (false, ..) => SettleStep::None,
            (true, true, ..) => SettleStep::Reject,
            (true, false, true, _) => SettleStep::NextSnapshotAndRefresh,
            (true, false, false, true) => SettleStep::AtSequence,
            (true, false, false, false) => SettleStep::NextSnapshot,
        };
        assert_eq!(plan.settle, settle);
        assert_eq!(plan.resync, b[1] || b[2]);
    }
}

#[test]
fn pin_prefers_state_resources_then_tab_metadata() {
    assert_eq!(pin_route(true, true, false), WriteRoute::State);
    assert_eq!(pin_route(true, false, true), WriteRoute::Raw);
    assert_eq!(pin_route(false, true, true), WriteRoute::Raw);
    assert_eq!(pin_route(true, false, false), WriteRoute::Refuse);
    assert_eq!(pin_route(false, false, false), WriteRoute::Refuse);
}

#[test]
fn a_terminal_menu_drops_the_page_rows_and_its_own_hidden_rows() {
    let menu = tab_menu_removals(&TabMenuFacts {
        restart_hidden: vec!["tab.restart".into()],
        cloud_hidden: vec!["cloudBringBack".into(), "tab.restart".into()],
        ..Default::default()
    });
    let mut expected: Vec<String> = PAGE_ROWS.iter().map(|s| s.to_string()).collect();
    expected.extend(["tab.restart".to_string(), "cloudBringBack".to_string()]);
    expected.sort();
    assert_eq!(menu.removing, expected);
    assert!(!menu.browser_focused);
}

#[test]
fn a_browser_menu_offers_the_other_engine_only() {
    let webkit =
        tab_menu_removals(&TabMenuFacts { kind: TabMenuKind::Browser, ..Default::default() });
    assert!(webkit.removing.contains(&"browser.openInWebKit".to_string()));
    assert!(!webkit.removing.contains(&"browser.openInChromium".to_string()));
    assert!(webkit.browser_focused);
    let cef = tab_menu_removals(&TabMenuFacts {
        kind: TabMenuKind::Browser,
        cef: true,
        ..Default::default()
    });
    assert!(cef.removing.contains(&"browser.openInChromium".to_string()));
    assert!(!cef.removing.contains(&"browser.openInWebKit".to_string()));
    for row in TERMINAL_ROWS {
        assert!(cef.removing.contains(&row.to_string()), "{row}");
    }
    // A page keeps its page rows.
    assert!(!cef.removing.iter().any(|row| PAGE_ROWS.contains(&row.as_str())));
}

#[test]
fn home_drops_its_promote_rows_on_every_kind() {
    for kind in [TabMenuKind::Browser, TabMenuKind::Other] {
        let menu = tab_menu_removals(&TabMenuFacts { kind, keeps_tab: true, ..Default::default() });
        for row in PROMOTE_ROWS {
            assert!(menu.removing.contains(&row.to_string()));
        }
        let free = tab_menu_removals(&TabMenuFacts { kind, ..Default::default() });
        assert!(!free.removing.iter().any(|row| PROMOTE_ROWS.contains(&row.as_str())));
    }
}

#[test]
fn group_commands_carry_the_swift_labels_and_paths() {
    use GroupCommand::*;
    for state in [false, true] {
        let v2 = if state { WriteRoute::State } else { WriteRoute::Raw };
        let cases = [
            (Collapse, Some("update-tab-group"), Some(v2)),
            (Rename, Some("update-tab-group"), Some(v2)),
            (SetColor, Some("update-tab-group"), Some(v2)),
            (Move, Some("move-tab-group"), Some(v2)),
            (Ungroup, Some("ungroup-tab-group"), Some(v2)),
            (Close, Some("close-tab-group"), Some(v2)),
            (Add, Some("add-tabs-to-group"), None),
            (Remove, Some("remove-tabs-from-group"), None),
            (Create, Some("create-tab-group"), None),
            // Saved groups have no v2 operation.
            (Save, Some("save-tab-group"), Some(WriteRoute::Raw)),
            (Unsave, Some("unsave-tab-group"), Some(WriteRoute::Raw)),
            (NewTab, None, None),
            (MoveToNewWindow, None, None),
        ];
        for (command, label, route) in cases {
            let plan = group_command(command, state);
            assert_eq!((plan.label, plan.route), (label, route), "{command:?}");
            assert_eq!(plan.new_tab_in_group, command == NewTab);
            assert_eq!(
                plan.action,
                (command == MoveToNewWindow).then_some("tabGroup.moveToNewWindow")
            );
        }
    }
}

#[test]
fn membership_writes_only_a_change_on_a_tab_groups_daemon() {
    assert_eq!(group_membership(Some("g"), Some("g"), true), Membership::Keep);
    assert_eq!(group_membership(None, None, true), Membership::Keep);
    assert_eq!(group_membership(None, Some("g"), false), Membership::Keep);
    assert_eq!(group_membership(None, Some("g"), true), Membership::Join);
    assert_eq!(group_membership(Some("h"), Some("g"), true), Membership::Join);
    assert_eq!(group_membership(Some("g"), None, true), Membership::Leave);
}

#[test]
fn respond_answers_every_op_it_handles_and_refuses_the_rest() {
    let cases: [(&str, &str, serde_json::Value); 10] = [
        (
            "pane_intents_strip_chrome",
            r#"{"pinnedDock":true,"firstShownTab":"a","firstRecordTab":"a"}"#,
            json!({"homeChief":false,"hidesStrip":false,"verticalTabsRefused":true,"keepsFirstTab":true,"takesNewTabs":false}),
        ),
        (
            "pane_intents_after_apply",
            r#"{"selected":"b","current":"a"}"#,
            json!({"show":"present"}),
        ),
        (
            "pane_intents_select",
            r#"{"source":"cli","hasWorkspace":true}"#,
            json!({"timesSwitch":true,"endsOpeners":true,"personSelects":false,"route":"focus"}),
        ),
        (
            "pane_intents_new_terminal",
            r#"{"cwd":"/a","hasThen":true}"#,
            json!({"ownsPlacement":false,"selectHere":true,"homePlaces":false,"asksAgent":false,"cwd":"/a","triesRemote":false,"holdsWindowKeys":false,"mayBeOptimistic":true}),
        ),
        (
            "pane_intents_close",
            r#"{"ids":[{"id":"local-browser:x"},{"id":"t","hasTab":true}]}"#,
            json!({"routes":["localBrowser","daemon"]}),
        ),
        (
            "pane_intents_close_settle",
            r#"{"hasTransaction":true,"unknown":true}"#,
            json!({"settle":"nextSnapshotAndRefresh","resync":true}),
        ),
        ("pane_intents_pin", r#"{"tabMetadata":true}"#, json!({"route":"raw"})),
        (
            "pane_intents_tab_menu",
            r#"{"kind":"browser","cef":true}"#,
            json!({"removing":["browser.openInChromium","cloudBringBack","cloudMove","tab.restart","terminal.clearTheme","terminal.keep","terminal.setTheme"],"browserFocused":true}),
        ),
        (
            "pane_intents_group_command",
            r#"{"command":"rename","stateGroups":true}"#,
            json!({"label":"update-tab-group","route":"state","action":null,"newTabInGroup":false}),
        ),
        ("pane_intents_group_membership", r#"{"current":"g"}"#, json!({"membership":"keep"})),
    ];
    for (op, request, answer) in cases {
        assert!(handles(op));
        assert_eq!(respond(op, request.as_bytes()), Some(answer), "{op}");
    }
    assert!(!handles("pane_intents_nope"));
    assert_eq!(respond("pane_intents_nope", b"{}"), None);
    assert_eq!(respond("pane_intents_close", b"{"), None);
}
