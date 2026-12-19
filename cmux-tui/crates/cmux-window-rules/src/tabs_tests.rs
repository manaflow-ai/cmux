use super::panes::{
    self, AutoFacts, Direction, SplitDo, SplitFacts, SplitFolders, StripFacts, StripVisibility,
    TabBarFacts, TabBarRefusal, ToolSplit,
};
use super::*;

fn facts() -> NewTabFacts {
    NewTabFacts { can_host_agent: true, ..NewTabFacts::default() }
}

#[test]
fn the_selected_tab_names_the_kind() {
    assert_eq!(same_kind(&facts()), NewTabKind::Terminal);
    let browser =
        NewTabFacts { selected_kind: SelectedKind::Browser, engine: Some("cef".into()), ..facts() };
    assert_eq!(same_kind(&browser), NewTabKind::Browser { engine: Some("cef".into()) });
    assert_eq!(
        same_kind(&NewTabFacts { local_browser: true, ..facts() }),
        NewTabKind::Browser { engine: None }
    );
    assert_eq!(same_kind(&NewTabFacts { agent: true, ..browser }), NewTabKind::Agent);
    assert_eq!(
        same_kind(&NewTabFacts { agent: true, new_tab_page: true, ..facts() }),
        NewTabKind::Page
    );
}

#[test]
fn a_persons_cmd_t_opens_the_page_where_agent_tabs_live() {
    let user = NewTabFacts { user: true, follows_setting: true, ..facts() };
    assert_eq!(new_tab_kind(&user), NewTabKind::Page);
    assert_eq!(
        new_tab_kind(&NewTabFacts { can_host_agent: false, ..user.clone() }),
        NewTabKind::Terminal
    );
    // New <Kind> Tab follows the selected tab, not the setting.
    assert_eq!(new_tab_kind(&NewTabFacts { follows_setting: false, ..user }), NewTabKind::Terminal);
    let agent = NewTabFacts { agent: true, can_host_agent: false, ..facts() };
    assert_eq!(new_tab_kind(&agent), NewTabKind::Terminal);
}

#[test]
fn a_terminal_first_persons_cmd_t_opens_a_terminal() {
    let user = NewTabFacts { user: true, follows_setting: true, terminal_first: true, ..facts() };
    assert_eq!(new_tab_kind(&user), NewTabKind::Terminal);
    // Even on a chat or a browser: Cmd-T is the person's terminal key.
    assert_eq!(new_tab_kind(&NewTabFacts { agent: true, ..user.clone() }), NewTabKind::Terminal);
    let browser = NewTabFacts { selected_kind: SelectedKind::Browser, ..user };
    assert_eq!(new_tab_kind(&browser), NewTabKind::Terminal);
    // New <Kind> Tab and scripts still follow the selected tab.
    assert_eq!(
        new_tab_kind(&NewTabFacts { follows_setting: false, ..browser }),
        NewTabKind::Browser { engine: None }
    );
}

fn resolved(url: &str) -> Resolution {
    Resolution { url: url.into(), ..Resolution::default() }
}

#[test]
fn no_url_opens_the_default_page_on_the_asked_engine() {
    let plan =
        browser_open(&BrowserOpenFacts { engine: Some("webkit".into()), ..Default::default() });
    assert_eq!(plan, BrowserOpen::Open { url: None, engine: Some("webkit".into()) });
}

#[test]
fn a_chromium_page_opens_in_chromium_unless_cmux_shows_it() {
    let chromium_page = BrowserOpenFacts {
        has_text: true,
        chromium_internal: true,
        chromium: Some(Resolution {
            route: Some(PageRoute::Chromium),
            ..resolved("chrome://extensions/")
        }),
        ..Default::default()
    };
    assert_eq!(
        browser_open(&chromium_page),
        BrowserOpen::Open { url: Some("chrome://extensions/".into()), engine: Some("cef".into()) }
    );
    let history = BrowserOpenFacts {
        has_text: true,
        chromium_internal: true,
        cmux_owned: true,
        webkit: Some(Resolution {
            route: Some(PageRoute::CmuxPage),
            page: Some("cmux://history".into()),
            ..resolved("chrome://history/")
        }),
        ..Default::default()
    };
    assert_eq!(
        browser_open(&history),
        BrowserOpen::Open { url: Some("cmux://history".into()), engine: None }
    );
    let settings = BrowserOpenFacts {
        has_text: true,
        webkit: Some(Resolution {
            route: Some(PageRoute::BrowserSettings),
            ..resolved("chrome://settings/")
        }),
        ..Default::default()
    };
    assert_eq!(browser_open(&settings), BrowserOpen::BrowserSettings);
    let passwords = BrowserOpenFacts {
        has_text: true,
        webkit: Some(Resolution {
            route: Some(PageRoute::PasswordsPage),
            ..resolved("chrome://password-manager/")
        }),
        ..Default::default()
    };
    assert_eq!(browser_open(&passwords), BrowserOpen::PasswordsPage);
}

#[test]
fn text_that_is_no_url_or_an_agents_chromium_page_is_refused() {
    let words = BrowserOpenFacts { has_text: true, ..Default::default() };
    assert_eq!(browser_open(&words), BrowserOpen::Refuse { reason: BrowserRefusal::InvalidUrl });
    let agent = BrowserOpenFacts {
        has_text: true,
        engine: Some("cef".into()),
        agent: true,
        chromium: Some(Resolution { agent_refuses: true, ..resolved("chrome://settings/") }),
        ..Default::default()
    };
    assert_eq!(
        browser_open(&agent),
        BrowserOpen::Refuse { reason: BrowserRefusal::AgentChromiumPage }
    );
    // An explicit WebKit request reads the WebKit resolution, never Chromium's.
    let webkit =
        BrowserOpenFacts { engine: Some("webkit".into()), chromium: Some(resolved("x")), ..words };
    assert_eq!(browser_open(&webkit), BrowserOpen::Refuse { reason: BrowserRefusal::InvalidUrl });
}

#[test]
fn an_agents_tab_in_the_persons_pane_opens_behind() {
    let here = BrowserPlacementFacts { scripted: true, focused_here: true, ..Default::default() };
    assert_eq!(browser_placement(here), BrowserPlacement { background: true, agent_driven: true });
    let allowed = BrowserPlacementFacts { allows_view_change: true, ..here };
    assert!(!browser_placement(allowed).background);
    let beside = BrowserPlacementFacts {
        beside_caller: true,
        new_column_beside: true,
        ..Default::default()
    };
    assert_eq!(
        browser_placement(beside),
        BrowserPlacement { background: true, agent_driven: false }
    );
}

#[test]
fn reopen_on_the_other_engine() {
    let tab = ReopenFacts { is_browser: true, target: "cef".into(), ..Default::default() };
    assert_eq!(reopen(&tab), Reopen::Reopen);
    assert_eq!(reopen(&ReopenFacts { current: Some("cef".into()), ..tab.clone() }), Reopen::Same);
    assert_eq!(
        reopen(&ReopenFacts { chromium_unavailable: true, ..tab.clone() }),
        Reopen::Refuse(ReopenRefusal::ChromiumUnavailable)
    );
    assert_eq!(
        reopen(&ReopenFacts { is_browser: false, ..tab.clone() }),
        Reopen::Refuse(ReopenRefusal::NotABrowserTab)
    );
    let back =
        ReopenFacts { current: Some("cef".into()), target: "webkit".into(), proxied: true, ..tab };
    assert_eq!(reopen(&back), Reopen::Refuse(ReopenRefusal::ProxiedTabStaysInChromium));
    // An unknown engine tag is WebKit.
    assert_eq!(
        reopen(&ReopenFacts {
            current: Some("x".into()),
            target: "webkit".into(),
            proxied: false,
            ..back
        }),
        Reopen::Same
    );
}

#[test]
fn terminal_chat_routes_by_session_and_harness() {
    assert_eq!(
        terminal_chat(Some("Claude-Code"), Some(" s-1 ")),
        TerminalChat::Adopt { harness: "claude".into(), session: "s-1".into() }
    );
    assert_eq!(
        terminal_chat(Some("codex"), Some("abc")),
        TerminalChat::Adopt { harness: "codex".into(), session: "abc".into() }
    );
    assert_eq!(terminal_chat(Some("claude"), None), TerminalChat::NoSession);
    assert_eq!(terminal_chat(Some("claude"), Some("  ")), TerminalChat::NoSession);
    // A process marker (an agent found by its screen, before any hook) is no session.
    assert_eq!(terminal_chat(Some("claude"), Some("pid:4242")), TerminalChat::NoSession);
    assert_eq!(terminal_chat(Some("agy"), Some("terminal:term_1")), TerminalChat::NoSession);
    assert_eq!(terminal_chat(Some("opencode"), Some("pid:4242")), TerminalChat::UnsupportedHarness);
    assert_eq!(terminal_chat(Some("opencode"), Some("x")), TerminalChat::UnsupportedHarness);
    assert_eq!(terminal_chat(None, Some("x")), TerminalChat::UnsupportedHarness);
    assert_eq!(harness(Some("claude_code")), Some("claude"));
}

#[test]
fn toggle_swaps_a_session_between_its_terminal_and_its_chat() {
    // The Mac that runs the hand-off: it ends a terminal's agent and starts a terminal.
    let facts = |terminal, chat, agent: Option<&str>, session: Option<&str>| ToggleFacts {
        terminal,
        chat,
        agent: agent.map(str::to_owned),
        session: session.map(str::to_owned),
        hands_over: true,
        ..Default::default()
    };
    assert_eq!(
        terminal_chat_toggle(&facts(true, false, Some("claude-code"), Some(" s-1 "))),
        TerminalChatToggle::ToChat {
            harness: "claude".into(),
            session: "s-1".into(),
            takes_over: false,
            cuts_turn: false,
        }
    );
    assert_eq!(
        terminal_chat_toggle(&facts(false, true, Some("codex"), Some("abc"))),
        TerminalChatToggle::ResumeInTerminal {
            harness: "codex".into(),
            session: "abc".into(),
            stops_work: false,
        }
    );
    // A terminal agent that has reported no session yet (found by its screen: `pid:<n>`) has
    // no chat to switch to, so no switch is offered and no agent is ended for it.
    for agent in ["claude", "agy"] {
        let route = terminal_chat_toggle(&facts(true, false, Some(agent), Some("pid:4242")));
        assert_eq!(route, TerminalChatToggle::NoSession);
        assert!(!route.shows_toggle());
    }
    // Antigravity switches both ways too. Its chat cannot follow a terminal, so from the
    // terminal the chat takes the conversation over; by any name its terminal reports.
    for agent in ["antigravity", "agy", "Antigravity"] {
        assert_eq!(
            terminal_chat_toggle(&facts(true, false, Some(agent), Some("conv-1"))),
            TerminalChatToggle::ToChat {
                harness: "antigravity".into(),
                session: "conv-1".into(),
                takes_over: true,
                cuts_turn: false,
            }
        );
    }
    // Taking over while the terminal's agent runs a turn cuts that turn: the route says so, and
    // the app asks first. A terminal the chat follows cuts nothing, busy or not.
    let working =
        |agent: &str| ToggleFacts { busy: true, ..facts(true, false, Some(agent), Some("s")) };
    assert_eq!(
        terminal_chat_toggle(&working("antigravity")),
        TerminalChatToggle::ToChat {
            harness: "antigravity".into(),
            session: "s".into(),
            takes_over: true,
            cuts_turn: true,
        }
    );
    assert_eq!(
        terminal_chat_toggle(&working("claude")),
        TerminalChatToggle::ToChat {
            harness: "claude".into(),
            session: "s".into(),
            takes_over: false,
            cuts_turn: false,
        }
    );
    // One tab: the terminal a hand-off opened in its chat's place gives that place back. A chat
    // that follows the terminal (Claude Code, Codex) then takes the conversation over too, but
    // only from an idle agent and never with a question: a turn it can follow is not cut off,
    // and the chat follows it beside the terminal. A terminal the person opened stays a pair.
    for agent in ["claude", "codex"] {
        let own = ToggleFacts { own_terminal: true, ..facts(true, false, Some(agent), Some("s")) };
        assert_eq!(
            terminal_chat_toggle(&own),
            TerminalChatToggle::ToChat {
                harness: agent.into(),
                session: "s".into(),
                takes_over: true,
                cuts_turn: false,
            }
        );
        let follows = TerminalChatToggle::ToChat {
            harness: agent.into(),
            session: "s".into(),
            takes_over: false,
            cuts_turn: false,
        };
        assert_eq!(terminal_chat_toggle(&ToggleFacts { busy: true, ..own.clone() }), follows);
        assert_eq!(
            terminal_chat_toggle(&ToggleFacts { hands_over: false, ..own.clone() }),
            follows
        );
        assert_eq!(terminal_chat_toggle(&facts(true, false, Some(agent), Some("s"))), follows);
        // Its own chat asks for the conversation (Take Over there, a reply): it takes over, a
        // terminal the person opened too, and asks first when that cuts a turn. Never where
        // this device cannot end the terminal's agent.
        for own_terminal in [true, false] {
            let asks = ToggleFacts {
                asks_back: true,
                own_terminal,
                ..facts(true, false, Some(agent), Some("s"))
            };
            let takes = |cuts_turn| TerminalChatToggle::ToChat {
                harness: agent.into(),
                session: "s".into(),
                takes_over: true,
                cuts_turn,
            };
            assert_eq!(terminal_chat_toggle(&asks), takes(false));
            assert_eq!(
                terminal_chat_toggle(&ToggleFacts { busy: true, ..asks.clone() }),
                takes(true)
            );
            assert_eq!(
                terminal_chat_toggle(&ToggleFacts { hands_over: false, ..asks.clone() }),
                follows
            );
        }
    }
    // A hand-off's terminal changes nothing for a chat that cannot follow it: it takes over,
    // and asks first when that cuts a turn.
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts { own_terminal: true, ..working("antigravity") }),
        terminal_chat_toggle(&working("antigravity"))
    );
    // A device that cannot end the terminal's agent has no chat of a session only one process
    // runs, and shows no switch on that terminal; a terminal its chat follows still switches.
    let cannot_end = |agent: &str| ToggleFacts {
        hands_over: false,
        ..facts(true, false, Some(agent), Some("s"))
    };
    assert_eq!(
        terminal_chat_toggle(&cannot_end("antigravity")),
        TerminalChatToggle::UnsupportedHarness
    );
    assert!(!terminal_chat_toggle(&cannot_end("antigravity")).shows_toggle());
    assert!(terminal_chat_toggle(&cannot_end("codex")).shows_toggle());
    assert_eq!(
        terminal_chat_toggle(&facts(false, true, Some("antigravity"), Some("conv-1"))),
        TerminalChatToggle::ResumeInTerminal {
            harness: "antigravity".into(),
            session: "conv-1".into(),
            stops_work: false,
        }
    );
    assert!(follows_terminal("claude") && follows_terminal("codex"));
    assert!(!follows_terminal("antigravity"));
    assert_eq!(
        terminal_chat_toggle(&facts(true, false, Some("claude"), None)),
        TerminalChatToggle::NoSession
    );
    assert_eq!(
        terminal_chat_toggle(&facts(true, false, Some("opencode"), Some("x"))),
        TerminalChatToggle::UnsupportedHarness
    );
    // A chat started in cmux resumes no outside session: it has no terminal to show.
    assert_eq!(
        terminal_chat_toggle(&facts(false, true, None, None)),
        TerminalChatToggle::NoSession
    );
    assert_eq!(
        terminal_chat_toggle(&facts(false, true, Some("opencode"), Some("x"))),
        TerminalChatToggle::NoSession
    );
    assert_eq!(
        terminal_chat_toggle(&facts(false, false, Some("claude"), Some("s"))),
        TerminalChatToggle::NotAgentTab
    );
}

// Leo, 2026-11-17: "why is this even a behaviour that happens / just... stop showijg the toggle
// on gui." A chat no terminal runs, on a device that cannot start one, is only a chat: the
// route refuses it (no toggle), never a face that answers "No terminal runs this chat".
#[test]
fn a_chat_no_terminal_runs_where_none_can_start_offers_no_toggle() {
    let chat = ToggleFacts {
        chat: true,
        agent: Some("codex".into()),
        session: Some("s".into()),
        cannot_start_terminal: true,
        ..Default::default()
    };
    assert_eq!(terminal_chat_toggle(&chat), TerminalChatToggle::NoTerminal);
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts { busy: true, ..chat.clone() }),
        TerminalChatToggle::NoTerminal
    );
    // A terminal that runs the session still shows: the toggle stays where it works.
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts { running: true, ..chat.clone() }),
        TerminalChatToggle::ToTerminal { harness: "codex".into(), session: "s".into() }
    );
    // A terminal reads none of it: its chat face is the toggle that works.
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts { terminal: true, chat: false, ..chat }),
        TerminalChatToggle::ToChat {
            harness: "codex".into(),
            session: "s".into(),
            takes_over: false,
            cuts_turn: false,
        }
    );
}

// The edges of the hand-off's facts: the session ids a terminal may name, a held chat of a harness
// that follows its terminal, the order of a held chat and an open hand-off, a device that runs
// the hand-off but cannot start a terminal, and an Antigravity chat that asks back.
#[test]
fn the_hand_offs_facts_at_their_edges() {
    let terminal = |session: &str| terminal_chat(Some("claude"), Some(session));
    assert!(matches!(terminal(&"a".repeat(128)), TerminalChat::Adopt { .. }));
    assert!(matches!(terminal("conv_1-a"), TerminalChat::Adopt { .. }));
    assert_eq!(terminal(&"a".repeat(129)), TerminalChat::NoSession);
    assert_eq!(terminal("conv.1"), TerminalChat::NoSession);
    assert_eq!(terminal("convé"), TerminalChat::NoSession);
    let chat = |agent: &str| ToggleFacts {
        chat: true,
        agent: Some(agent.into()),
        session: Some("s".into()),
        hands_over: true,
        now: 100.0,
        ..Default::default()
    };
    // A held chat whose terminal is in no tab starts no second resume, whatever its harness.
    for agent in ["claude", "antigravity"] {
        assert_eq!(
            terminal_chat_toggle(&ToggleFacts { held: true, ..chat(agent) }),
            TerminalChatToggle::NoTerminal
        );
    }
    // A hand-off still open wins over the held mark: its terminal shows.
    let open = HandOff { deadline: 160.0, tab: Some("t-2".into()) };
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts {
            held: true,
            hand_off: Some(open),
            hand_off_open: true,
            ..chat("antigravity")
        }),
        TerminalChatToggle::HandingOff { tab: Some("t-2".into()) }
    );
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts { cannot_start_terminal: true, ..chat("antigravity") }),
        TerminalChatToggle::NoTerminal
    );
    // An Antigravity terminal's chat always takes the conversation over: asking back changes
    // nothing there.
    let agy = ToggleFacts {
        terminal: true,
        agent: Some("agy".into()),
        session: Some("s".into()),
        hands_over: true,
        ..Default::default()
    };
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts { asks_back: true, ..agy.clone() }),
        terminal_chat_toggle(&agy)
    );
}

// An app built before the hand-off sends none of its facts and reads none of its fields: it gets
// the answers it always had, on the wire too. Antigravity switches nowhere there, a terminal's
// chat only watches it, and a chat resumes in a terminal as before.
#[test]
fn an_app_without_the_hand_off_gets_the_answers_it_had() {
    let old = |terminal: bool, agent: &str| ToggleFacts {
        terminal,
        chat: !terminal,
        agent: Some(agent.into()),
        session: Some("s".into()),
        ..Default::default()
    };
    assert_eq!(terminal_chat_toggle(&old(true, "agy")), TerminalChatToggle::UnsupportedHarness);
    assert_eq!(terminal_chat_toggle(&old(false, "antigravity")), TerminalChatToggle::NoTerminal);
    for agent in ["claude", "codex"] {
        let busy = ToggleFacts { busy: true, ..old(true, agent) };
        for facts in [old(true, agent), busy] {
            assert_eq!(
                serde_json::to_value(terminal_chat_toggle(&facts)).ok(),
                Some(serde_json::json!({"route": "toChat", "harness": agent, "session": "s"}))
            );
        }
        assert_eq!(
            serde_json::to_value(terminal_chat_toggle(&old(false, agent))).ok(),
            Some(
                serde_json::json!({"route": "resumeInTerminal", "harness": agent, "session": "s"})
            )
        );
    }
}

#[test]
fn toggle_from_a_chat_shows_its_terminal_or_hands_the_session_to_a_new_one() {
    let chat = ToggleFacts {
        chat: true,
        agent: Some("claude".into()),
        session: Some("s".into()),
        now: 100.0,
        ..Default::default()
    };
    let resume = TerminalChatToggle::ResumeInTerminal {
        harness: "claude".into(),
        session: "s".into(),
        stops_work: false,
    };
    assert_eq!(terminal_chat_toggle(&chat), resume);
    // Work the chat's agent runs in the background ends with it: the route says so, and the app
    // asks before it hands the conversation over.
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts { background_work: true, ..chat.clone() }),
        TerminalChatToggle::ResumeInTerminal {
            harness: "claude".into(),
            session: "s".into(),
            stops_work: true,
        }
    );
    let stopping = HandOff { deadline: 160.0, tab: None };
    let handed = HandOff { deadline: 160.0, tab: Some("t-2".into()) };
    // A live terminal reporting the session wins, over a hand-off and a running turn alike.
    let running =
        ToggleFacts { running: true, busy: true, hand_off: Some(handed.clone()), ..chat.clone() };
    assert_eq!(
        terminal_chat_toggle(&running),
        TerminalChatToggle::ToTerminal { harness: "claude".into(), session: "s".into() }
    );
    // Only one process runs an Antigravity conversation. While its chat is held, the terminal
    // that reports it runs it and shows. A chat that runs the conversation itself has no
    // terminal to show, whatever one still reports (an agent that ended with its app, a tab
    // restored at its shell): the switch hands it to a new terminal.
    let agy = ToggleFacts {
        agent: Some("antigravity".into()),
        running: true,
        hands_over: true,
        ..chat.clone()
    };
    // A held chat whose terminal is in no tab here starts no second resume: the terminal's
    // agent still runs the conversation, and acpmux would refuse the release.
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts { held: true, running: false, ..agy.clone() }),
        TerminalChatToggle::NoTerminal
    );
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts { held: true, ..agy.clone() }),
        TerminalChatToggle::ToTerminal { harness: "antigravity".into(), session: "s".into() }
    );
    assert_eq!(
        terminal_chat_toggle(&agy),
        TerminalChatToggle::ResumeInTerminal {
            harness: "antigravity".into(),
            session: "s".into(),
            stops_work: false,
        }
    );
    // A second Toggle during the hand-off resumes nothing: it shows the new terminal, if any.
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts { hand_off: Some(stopping.clone()), ..chat.clone() }),
        TerminalChatToggle::HandingOff { tab: None }
    );
    let open = ToggleFacts { hand_off: Some(handed), hand_off_open: true, ..chat.clone() };
    assert_eq!(
        terminal_chat_toggle(&open),
        TerminalChatToggle::HandingOff { tab: Some("t-2".into()) }
    );
    // It ends when its terminal closed; before the terminal exists, at its deadline.
    assert_eq!(terminal_chat_toggle(&ToggleFacts { hand_off_open: false, ..open.clone() }), resume);
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts { hand_off: Some(stopping), now: 161.0, ..chat.clone() }),
        resume
    );
    // A terminal that waits for a long turn outlasts the deadline: a second Toggle shows it
    // and never opens a second terminal on the session.
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts { now: 600.0, busy: true, ..open }),
        TerminalChatToggle::HandingOff { tab: Some("t-2".into()) }
    );
    // A chat mid-turn resumes in a terminal at once: the terminal waits for the turn
    // (acpmux `release_to_watch`), so it is never cut off and the toggle never refuses.
    assert_eq!(terminal_chat_toggle(&ToggleFacts { busy: true, ..chat.clone() }), resume);
    let waiting = ToggleFacts { busy: true, now: 1.0e9, ..chat.clone() };
    assert_eq!(terminal_chat_toggle(&waiting), resume);
    // A terminal's toggle reads none of the chat's facts.
    assert_eq!(
        terminal_chat_toggle(&ToggleFacts { terminal: true, chat: false, busy: true, ..chat }),
        TerminalChatToggle::ToChat {
            harness: "claude".into(),
            session: "s".into(),
            takes_over: false,
            cuts_turn: false,
        }
    );
}

#[test]
fn duplicate_leaves_page_tabs_alone() {
    let page = DuplicateFacts { local_page: true, ..Default::default() };
    assert_eq!(duplicate(&[page]), None);
    assert_eq!(duplicate(&[]), None);
    let browser_page = DuplicateFacts { browser: true, page: true, ..Default::default() };
    assert!(!is_page_tab(browser_page));
    let tabs = [
        browser_page,
        DuplicateFacts { local_browser: true, ..Default::default() },
        DuplicateFacts { agent: true, ..Default::default() },
        page,
        DuplicateFacts::default(),
    ];
    assert_eq!(
        duplicate(&tabs),
        Some(vec![
            Duplicate::Browser,
            Duplicate::LocalBrowser,
            Duplicate::Agent,
            Duplicate::Skip,
            Duplicate::Terminal
        ])
    );
}

#[test]
fn numbers_pick_tabs_and_panes() {
    assert_eq!(tab_by_number(1, 3), Some(0));
    assert_eq!(tab_by_number(5, 3), Some(2));
    assert_eq!(tab_by_number(9, 12), Some(11));
    assert_eq!(tab_by_number(0, 3), Some(0));
    assert_eq!(tab_by_number(1, 0), None);
    assert_eq!(pane_by_number(2, 3), Some(1));
    assert_eq!(pane_by_number(4, 3), None);
    assert_eq!(pane_by_number(0, 3), None);
    assert_eq!(pane_by_number(9, 3), Some(2));
    assert_eq!(pane_by_number(9, 0), None);
}

#[test]
fn move_to_split_reads_its_direction_and_the_chat_dock() {
    let right = MoveToSplitFacts::default();
    assert_eq!(move_to_split(&right), MoveToSplit::Split { edge: Edge::Right });
    let up = MoveToSplitFacts { direction: Some("up".into()), ..Default::default() };
    assert_eq!(move_to_split(&up), MoveToSplit::Split { edge: Edge::Top });
    let chat = MoveToSplitFacts {
        tabs_in_pane: 2,
        chat_dock: true,
        chat: true,
        dock_column: true,
        ..Default::default()
    };
    assert_eq!(move_to_split(&chat), MoveToSplit::ColumnAfterDock);
    // The dock refuses every other split: a lone docked chat, another edge, a tab not a chat.
    let lone = MoveToSplitFacts { tabs_in_pane: 1, ..chat.clone() };
    assert_eq!(move_to_split(&lone), MoveToSplit::Refuse);
    let left = MoveToSplitFacts { direction: Some("left".into()), ..chat };
    assert_eq!(move_to_split(&left), MoveToSplit::Refuse);
    let page = MoveToSplitFacts { chat: false, ..chat.clone() };
    assert_eq!(move_to_split(&page), MoveToSplit::Refuse);
    let group = MoveToSplitFacts { group: true, ..chat };
    assert_eq!(move_to_split(&group), MoveToSplit::Refuse);
}

#[test]
fn collapse_restart_icons_and_ids() {
    assert_eq!(group_collapse(None, false), Some(true));
    assert_eq!(group_collapse(Some(true), true), None);
    assert_eq!(group_collapse(Some(false), true), Some(false));
    assert_eq!(restart_refusal(RestartFacts { pty: true, dead: true, failed: false }), None);
    assert_eq!(restart_refusal(RestartFacts { pty: true, dead: false, failed: true }), None);
    assert_eq!(
        restart_refusal(RestartFacts { pty: true, ..Default::default() }),
        Some(RestartRefusal::TabNotDead)
    );
    assert_eq!(
        restart_refusal(RestartFacts { dead: true, ..Default::default() }),
        Some(RestartRefusal::NotATerminal)
    );
    assert_eq!(icon_undo(true, None, Some("star")), Some(IconUndo::Set));
    assert_eq!(icon_undo(true, Some("star"), None), Some(IconUndo::Remove));
    assert_eq!(icon_undo(true, Some("star"), Some("star")), None);
    assert_eq!(icon_undo(false, None, Some("star")), None);
    assert_eq!(
        workspace_id_text(&["ws_1".into(), "ws_2".into()], true),
        "workspace_ref=workspace:ws_1\nworkspace_id=ws_1\n\nworkspace_ref=workspace:ws_2\nworkspace_id=ws_2"
    );
    assert_eq!(workspace_id_text(&["ws_1".into()], false), "workspace_id=ws_1");
    assert_eq!(
        identifiers_text(Some("ws_1"), "p", "t"),
        "workspace_id=ws_1\npane_id=p\nsurface_id=t"
    );
    assert_eq!(identifiers_text(None, "p", "t"), "pane_id=p\nsurface_id=t");
}

#[test]
fn a_split_takes_the_explicit_then_home_then_the_split_tabs_folder() {
    let folders = SplitFolders {
        uninherited: None,
        inherited: Some("/work".into()),
        selected: Some("/sel".into()),
        first: Some("/first".into()),
        explicit: None,
    };
    let plan = panes::split(&SplitFacts {
        direction: Some(Direction::Left),
        folders: folders.clone(),
        ..Default::default()
    });
    assert_eq!(plan.action, SplitDo::Split);
    assert_eq!(plan.edge, Edge::Left);
    assert!(plan.horizontal);
    assert_eq!(plan.daemon_direction, Direction::Right);
    assert_eq!(plan.swap_towards, Some(Direction::Right));
    assert_eq!(plan.split_action, "splitLeft");
    assert_eq!(plan.cwd.as_deref(), Some("/work"));
    let home = SplitFolders { uninherited: Some("/home".into()), ..folders.clone() };
    let plan = panes::split(&SplitFacts {
        direction: Some(Direction::Down),
        folders: home,
        ..Default::default()
    });
    assert_eq!(
        (plan.cwd.as_deref(), plan.swap_towards, plan.horizontal),
        (Some("/home"), None, false)
    );
    let none = SplitFolders { inherited: None, ..folders };
    let plan =
        panes::split(&SplitFacts { folders: none, tool: ToolSplit::Tab, ..Default::default() });
    assert_eq!(
        (plan.action, plan.cwd.as_deref(), plan.tab_cwd),
        (SplitDo::StripTerminal, Some("/sel"), None)
    );
}

#[test]
fn a_persons_split_of_a_page_opens_the_new_tab_page() {
    let page = SplitFacts { page: true, shown: true, ..Default::default() };
    assert_eq!(panes::split(&page).action, SplitDo::PageSplit);
    assert_eq!(panes::split(&SplitFacts { shown: false, ..page.clone() }).action, SplitDo::Split);
    assert_eq!(
        panes::split(&SplitFacts { tool: ToolSplit::Tab, ..page.clone() }).action,
        SplitDo::StripPage
    );
    let dock = panes::split(&SplitFacts {
        tool: ToolSplit::BesideDock,
        direction: Some(Direction::Up),
        ..page.clone()
    });
    assert_eq!((dock.action, dock.edge), (SplitDo::DockPage, Edge::Right));
    assert_eq!(
        panes::split(&SplitFacts { tool: ToolSplit::BesideDock, ..Default::default() }).action,
        SplitDo::DockColumn
    );
    assert_eq!(
        panes::split(&SplitFacts { tool: ToolSplit::Refused, ..page }).action,
        SplitDo::Refuse
    );
}

#[test]
fn auto_layout_splits_the_longer_side_with_room() {
    let wide = AutoFacts { width: 800.0, height: 400.0, room_right: true, room_down: true };
    assert_eq!(panes::auto_direction(wide).fitting, Some(Direction::Right));
    let tall = AutoFacts { width: 400.0, height: 800.0, ..wide };
    assert_eq!(panes::auto_direction(tall).preferred, Direction::Down);
    let only_down = AutoFacts { room_right: false, ..wide };
    assert_eq!(panes::auto_direction(only_down).fitting, Some(Direction::Down));
    let none = AutoFacts { room_right: false, room_down: false, ..wide };
    assert_eq!(panes::auto_direction(none).fitting, None);
    let tie = AutoFacts { width: 500.0, height: 500.0, ..wide };
    assert_eq!(panes::auto_direction(tie).preferred, Direction::Right);
}

#[test]
fn tab_bar_refusals() {
    let app = panes::tab_bar(TabBarFacts { app_pane: true, ..Default::default() });
    assert_eq!(
        (app.toggle, app.new_tab),
        (Some(TabBarRefusal::AppPaneHasNoTabBar), Some(TabBarRefusal::AppPaneHasNoTabBar))
    );
    let chief = panes::tab_bar(TabBarFacts { pinned_dock: true, ..Default::default() });
    assert_eq!((chief.toggle, chief.new_tab), (None, Some(TabBarRefusal::ChiefPaneHasNoTabBar)));
    let home = panes::tab_bar(TabBarFacts {
        pinned_dock: true,
        pinned_dock_hides_tab_bar: true,
        ..Default::default()
    });
    assert_eq!(home.toggle, Some(TabBarRefusal::ChiefPaneHasNoTabBar));
    let plain = panes::tab_bar(TabBarFacts::default());
    assert_eq!((plain.toggle, plain.new_tab), (None, None));
}

#[test]
fn strip_visibility_decides_each_pane_and_the_person_choice_wins() {
    let shown = |visibility, choice, shown_tabs| {
        panes::strip(StripFacts { visibility, choice, shown_tabs }).shown
    };
    let every = [
        StripVisibility::Auto,
        StripVisibility::Always,
        StripVisibility::WhenMultiple,
        StripVisibility::Never,
    ];
    for tabs in [0, 1, 2, 5] {
        assert!(shown(StripVisibility::Auto, None, tabs), "auto shows at {tabs} tabs");
        assert!(shown(StripVisibility::Always, None, tabs), "always shows at {tabs} tabs");
        assert!(!shown(StripVisibility::Never, None, tabs), "never hides at {tabs} tabs");
        assert_eq!(shown(StripVisibility::WhenMultiple, None, tabs), tabs > 1);
        // Hide Tab Bar and Show Tab Bar win over every value.
        for visibility in every {
            assert!(!shown(visibility, Some(false), tabs));
            assert!(shown(visibility, Some(true), tabs));
        }
    }
    let shown_again = panes::strip(StripFacts {
        visibility: StripVisibility::Never,
        choice: Some(true),
        shown_tabs: 1,
    });
    assert!(shown_again.shown && !shown_again.shown_by_setting);
    // Unset is today's behaviour: every pane shows its strip.
    let unset = panes::strip(StripFacts::default());
    assert!(unset.shown && unset.shown_by_setting);
}

#[test]
fn terminal_tables() {
    assert_eq!(panes::TERMINAL_BINDINGS.len(), 9);
    assert_eq!(panes::clear_failure_kind("error: not connected to host"), "not connected");
    assert_eq!(panes::clear_failure_kind("/Users/x/secret"), "other");
    assert_eq!(panes::shell_quoted("/tmp/it's here.png"), "'/tmp/it'\\''s here.png'");
}

#[test]
fn go_to_directory_types_one_cd_line() {
    let go = panes::go_to_directory_input;
    assert_eq!(go("/tmp/it's here").as_deref(), Some("\u{15}cd -- '/tmp/it'\\''s here'\r"));
    assert_eq!(go("  ~/src/cmux ").as_deref(), Some("\u{15}cd -- ~/'src/cmux'\r"));
    assert_eq!(go("~").as_deref(), Some("\u{15}cd -- ~\r"));
    assert_eq!(go("~/").as_deref(), Some("\u{15}cd -- ~/\r"));
    assert_eq!(go("../lib").as_deref(), Some("\u{15}cd -- '../lib'\r"));
    // `~user` is not the home shorthand this rule expands: quoted, as typed.
    assert_eq!(go("~bob").as_deref(), Some("\u{15}cd -- '~bob'\r"));
    assert_eq!(go("a;rm -rf ~").as_deref(), Some("\u{15}cd -- 'a;rm -rf ~'\r"));
    assert_eq!(go(""), None);
    assert_eq!(go("   "), None);
    assert_eq!(go("/tmp\nrm -rf ~"), None);
}

#[test]
fn every_tab_the_switch_acts_on_shows_it() {
    let chat = ToggleFacts {
        chat: true,
        agent: Some("claude".into()),
        session: Some("s".into()),
        ..Default::default()
    };
    // A chat no terminal runs switches to a new terminal that resumes it, mid-turn or not.
    assert!(terminal_chat_toggle(&chat).shows_toggle());
    assert!(terminal_chat_toggle(&ToggleFacts { busy: true, ..chat.clone() }).shows_toggle());
    // Where nothing can start that terminal (the phone, another machine's chat) it shows none.
    let nowhere = ToggleFacts { cannot_start_terminal: true, ..chat.clone() };
    assert!(!terminal_chat_toggle(&nowhere).shows_toggle());
    // Half of a live pair shows it: a chat a terminal runs, a terminal running its session.
    assert!(terminal_chat_toggle(&ToggleFacts { running: true, ..chat.clone() }).shows_toggle());
    let terminal = ToggleFacts { terminal: true, chat: false, ..chat.clone() };
    assert!(terminal_chat_toggle(&terminal).shows_toggle());
    // A hand-off an earlier Toggle started still shows it, so the new terminal is reachable.
    let hand_off = HandOff { deadline: 160.0, tab: None };
    assert!(
        terminal_chat_toggle(&ToggleFacts { hand_off: Some(hand_off), now: 100.0, ..chat })
            .shows_toggle()
    );
    // No session, an unsupported harness, not an agent tab, nowhere to start a terminal: none.
    for route in [
        TerminalChatToggle::NotAgentTab,
        TerminalChatToggle::NoSession,
        TerminalChatToggle::UnsupportedHarness,
        TerminalChatToggle::Busy,
        TerminalChatToggle::NoTerminal,
    ] {
        assert!(!route.shows_toggle(), "{route:?}");
    }
}
