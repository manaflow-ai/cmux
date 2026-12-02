use super::*;

fn terminal(agent: Option<&str>, session: Option<&str>) -> TerminalChatFacts {
    TerminalChatFacts {
        toggle_on: true,
        terminal: true,
        agent: agent.map(str::to_owned),
        session: session.map(str::to_owned),
        ..TerminalChatFacts::default()
    }
}

fn chat(agent: &str, session: Option<&str>, running: bool) -> TerminalChatFacts {
    TerminalChatFacts {
        toggle_on: true,
        chat: true,
        agent: Some(agent.to_owned()),
        session: session.map(str::to_owned),
        running,
        ..TerminalChatFacts::default()
    }
}

fn candidate(id: &str, harness: &str, session: &str, watching: bool, status: &str) -> TerminalChatCandidate {
    TerminalChatCandidate {
        session_id: id.to_owned(),
        harness: harness.to_owned(),
        agent_session_id: Some(session.to_owned()),
        watching,
        status: status.to_owned(),
    }
}

#[test]
fn a_terminal_running_claude_code_or_codex_opens_on_its_terminal() {
    for (agent, harness) in [("claude", "claude"), ("claude-code", "claude"), ("Codex", "codex")] {
        let faces = terminal_chat_faces(terminal(Some(agent), Some("h-1")));
        assert!(faces.offered, "{agent}");
        assert_eq!(faces.default_face, TabFace::Terminal, "{agent}");
        assert!(faces.chat_enabled && faces.terminal_enabled, "{agent}");
        assert_eq!(faces.harness.as_deref(), Some(harness));
        assert_eq!(faces.session.as_deref(), Some("h-1"));
    }
}

#[test]
fn the_toggle_is_off_until_the_person_turns_it_on() {
    // Leo, 2026-11-17: "the toggle js just so a** rn it needs more baking tiem". Off (the
    // default), no tab offers it, a pair included, and a tap does nothing.
    for facts in [terminal(Some("claude"), Some("h-1")), chat("codex", Some("h-2"), true)] {
        let off = TerminalChatFacts { toggle_on: false, ..facts };
        let faces = terminal_chat_faces(off.clone());
        assert!(!faces.offered, "{off:?}");
        assert_eq!(
            terminal_chat_swap(off.clone(), faces.default_face, TabFace::Chat),
            TerminalChatSwap::Stay
        );
        assert_eq!(terminal_chat_swap(off, faces.default_face, TabFace::Terminal), TerminalChatSwap::Stay);
    }
    assert!(!TerminalChatFacts::default().toggle_on);
}

#[test]
fn a_terminal_with_no_adoptable_session_is_only_a_terminal() {
    for facts in [
        terminal(None, None),
        terminal(Some("claude"), None),
        terminal(Some("claude"), Some("  ")),
        terminal(Some("opencode"), Some("h-1")),
        terminal(None, Some("h-1")),
    ] {
        let faces = terminal_chat_faces(facts.clone());
        assert!(!faces.offered, "{facts:?}");
        assert_eq!(faces.default_face, TabFace::Terminal, "{facts:?}");
        assert!(faces.terminal_enabled && !faces.chat_enabled, "{facts:?}");
        assert_eq!(terminal_chat_swap(facts, TabFace::Terminal, TabFace::Chat), TerminalChatSwap::Stay);
    }
}

#[test]
fn a_chat_a_terminal_runs_offers_both_faces() {
    let faces = terminal_chat_faces(chat("codex", Some("h-2"), true));
    assert!(faces.offered);
    assert_eq!(faces.default_face, TabFace::Chat);
    assert!(faces.chat_enabled && faces.terminal_enabled);
    assert_eq!(faces.harness.as_deref(), Some("codex"));
}

// Leo, 2026-11-17: "bro this is pretty goofy / why is this even a behaviour that happens /
// just... stop showijg the toggle on gui." A chat no terminal runs is only a chat on the
// phone (it cannot start a terminal): no toggle, so no tap lands on a face that cannot show.
#[test]
fn a_chat_no_terminal_runs_shows_no_toggle() {
    for facts in [chat("claude", Some("h-3"), false), chat("codex", Some("h-3"), false)] {
        let faces = terminal_chat_faces(facts.clone());
        assert!(!faces.offered, "{facts:?}");
        assert_eq!(faces.default_face, TabFace::Chat);
        assert!(faces.chat_enabled && !faces.terminal_enabled);
        assert_eq!(terminal_chat_swap(facts, TabFace::Chat, TabFace::Terminal), TerminalChatSwap::Stay);
    }
}

/// Whatever the facts, an offered toggle has both faces working: no tab shows a toggle a
/// tap cannot follow.
#[test]
fn an_offered_toggle_always_has_both_faces() {
    let bools = [false, true];
    let agents = [None, Some("claude"), Some("codex"), Some("opencode")];
    let sessions = [None, Some("h"), Some(" ")];
    for toggle_on in bools {
        for terminal in bools {
            for chat in bools {
                for running in bools {
                    for chat_refused in bools {
                        for agent in agents {
                            for session in sessions {
                                let facts = TerminalChatFacts {
                                    toggle_on,
                                    terminal,
                                    chat,
                                    agent: agent.map(str::to_owned),
                                    session: session.map(str::to_owned),
                                    running,
                                    chat_refused,
                                };
                                let faces = terminal_chat_faces(facts.clone());
                                if faces.offered {
                                    assert!(faces.chat_enabled && faces.terminal_enabled, "{facts:?}");
                                    assert!(faces.harness.is_some() && faces.session.is_some(), "{facts:?}");
                                }
                                for (shown, to) in
                                    [(TabFace::Chat, TabFace::Terminal), (TabFace::Terminal, TabFace::Chat)]
                                {
                                    let swap = terminal_chat_swap(facts.clone(), shown, to);
                                    assert!(faces.offered || swap == TerminalChatSwap::Stay, "{facts:?}");
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

#[test]
fn a_chat_with_no_outside_session_is_only_a_chat() {
    for facts in [chat("claude", None, false), chat("opencode", Some("h"), true), chat("", Some("h"), true)] {
        let faces = terminal_chat_faces(facts.clone());
        assert!(!faces.offered, "{facts:?}");
        assert_eq!(faces.default_face, TabFace::Chat);
        assert!(faces.chat_enabled && !faces.terminal_enabled);
    }
    let neither =
        TerminalChatFacts { agent: Some("claude".into()), session: Some("h".into()), ..Default::default() };
    assert!(!terminal_chat_faces(neither).offered);
}

#[test]
fn a_terminal_swaps_its_own_faces_both_ways() {
    let facts = terminal(Some("claude"), Some("h-1"));
    assert_eq!(
        terminal_chat_swap(facts.clone(), TabFace::Chat, TabFace::Terminal),
        TerminalChatSwap::Show { face: TabFace::Terminal }
    );
    assert_eq!(
        terminal_chat_swap(facts.clone(), TabFace::Terminal, TabFace::Chat),
        TerminalChatSwap::Show { face: TabFace::Chat }
    );
    // A tap on the lit face does nothing.
    assert_eq!(terminal_chat_swap(facts, TabFace::Chat, TabFace::Chat), TerminalChatSwap::Stay);
}

#[test]
fn a_terminal_whose_chat_the_mac_refused_is_only_a_terminal() {
    let facts = TerminalChatFacts { chat_refused: true, ..terminal(Some("codex"), Some("h-7")) };
    let faces = terminal_chat_faces(facts.clone());
    assert!(!faces.offered);
    assert_eq!(faces.default_face, TabFace::Terminal);
    assert!(faces.terminal_enabled && !faces.chat_enabled);
    assert_eq!(terminal_chat_swap(facts, TabFace::Terminal, TabFace::Chat), TerminalChatSwap::Stay);
}

#[test]
fn a_chat_reveals_the_terminal_running_its_session() {
    assert_eq!(
        terminal_chat_swap(chat("claude", Some(" h-4 "), true), TabFace::Chat, TabFace::Terminal),
        TerminalChatSwap::RevealTerminal { harness: "claude".into(), session: "h-4".into() }
    );
    assert_eq!(
        terminal_chat_swap(chat("claude", Some("h-4"), true), TabFace::Terminal, TabFace::Chat),
        TerminalChatSwap::Show { face: TabFace::Chat }
    );
}

#[test]
fn the_session_s_view_only_chat_is_reused() {
    let chats = vec![
        candidate("a-closed", "claude", "h-1", true, "closed"),
        candidate("a-run", "claude", "h-1", false, "idle"),
        candidate("a-watch", "claude", "h-1", true, "running"),
        candidate("b-codex", "codex", "h-1", true, "idle"),
        candidate("c-other", "claude", "h-9", true, "idle"),
    ];
    assert_eq!(
        terminal_chat_session(chats.clone(), "claude".into(), "h-1".into()).as_deref(),
        Some("a-watch")
    );
    assert_eq!(
        terminal_chat_session(chats.clone(), "codex".into(), "h-1".into()).as_deref(),
        Some("b-codex")
    );
    // A chat that resumed it is the next best; a closed one never.
    let resumed = vec![
        candidate("a-closed", "claude", "h-1", true, "closed"),
        candidate("a-run", "claude", "h-1", false, "idle"),
    ];
    assert_eq!(terminal_chat_session(resumed, "claude-code".into(), "h-1".into()).as_deref(), Some("a-run"));
    // A profile of the harness counts as the harness.
    let profile = vec![candidate("p", "claude-cr", "h-2", true, "idle")];
    assert_eq!(terminal_chat_session(profile, "claude".into(), "h-2".into()).as_deref(), Some("p"));
    // None shows it, an empty session, or an agent acpmux does not adopt: ask acpmux.
    assert_eq!(terminal_chat_session(chats.clone(), "claude".into(), "h-5".into()), None);
    assert_eq!(terminal_chat_session(chats.clone(), "claude".into(), " ".into()), None);
    assert_eq!(terminal_chat_session(chats, "opencode".into(), "h-1".into()), None);
}

#[test]
fn a_harness_profile_names_its_family() {
    assert_eq!(terminal_chat_harness("claude-code".into()).as_deref(), Some("claude"));
    assert_eq!(terminal_chat_harness("claude-cr".into()).as_deref(), Some("claude"));
    assert_eq!(terminal_chat_harness("Codex".into()).as_deref(), Some("codex"));
    assert_eq!(terminal_chat_harness("opencode".into()), None);
}

#[test]
fn a_terminal_s_chat_resolves_live_then_opened_then_kept() {
    let watch = candidate("a-watch", "claude", "h-1", true, "idle");
    let other = candidate("b-other", "codex", "h-7", true, "idle");
    let pairing = |chat: Option<&str>, keep: bool, forget: bool| TerminalChatPairing {
        chat: chat.map(str::to_owned),
        keep,
        forget,
    };
    let some = |chat: &str| Some(chat.to_owned());
    type Row = (Vec<TerminalChatCandidate>, bool, Option<String>, Option<String>, TerminalChatPairing);
    // (chats, listed_whole, opened, kept) -> pairing, for Claude session h-1.
    let table: Vec<Row> = vec![
        // Online, the Mac's chat shows it: kept when new or another than the kept one.
        (vec![watch.clone()], true, None, None, pairing(Some("a-watch"), true, false)),
        (vec![watch.clone()], true, None, some("a-watch"), pairing(Some("a-watch"), false, false)),
        (vec![watch], true, None, some("a-kept"), pairing(Some("a-watch"), true, false)),
        // The chat this phone had the Mac open comes next.
        (vec![], false, some("w-9"), None, pairing(Some("w-9"), true, false)),
        (vec![], false, some("w-9"), some("w-9"), pairing(Some("w-9"), false, false)),
        // Offline relaunch: nothing listed, nothing opened this run; the kept chat shows.
        (vec![], false, None, some("a-kept"), pairing(Some("a-kept"), false, false)),
        (vec![], false, some(" "), some(" a-kept "), pairing(Some("a-kept"), false, false)),
        // The link still listing (not whole), the kept chat not in it yet: it shows.
        (vec![other.clone()], false, None, some("a-kept"), pairing(Some("a-kept"), false, false)),
        // Listed and still the session's: it shows, nothing new to keep.
        (
            vec![candidate("a-kept", "claude-cr", "h-1", false, "idle")],
            true,
            None,
            some("a-kept"),
            pairing(Some("a-kept"), false, false),
        ),
        // Stale: closed, watching another session, of another harness, missing from a whole list.
        (
            vec![candidate("a-kept", "claude", "h-1", true, "closed")],
            true,
            None,
            some("a-kept"),
            pairing(None, false, true),
        ),
        (
            vec![candidate("a-kept", "claude", "h-9", true, "idle")],
            false,
            None,
            some("a-kept"),
            pairing(None, false, true),
        ),
        (
            vec![candidate("a-kept", "codex", "h-1", true, "idle")],
            false,
            None,
            some("a-kept"),
            pairing(None, false, true),
        ),
        (vec![other], true, None, some("a-kept"), pairing(None, false, true)),
        // Nothing at all: the phone asks the Mac.
        (vec![], false, None, None, pairing(None, false, false)),
        (vec![], true, None, some(""), pairing(None, false, false)),
    ];
    for (row, (chats, whole, opened, kept, want)) in table.into_iter().enumerate() {
        let got = terminal_chat_pairing(chats, whole, "claude".into(), "h-1".into(), opened, kept);
        assert_eq!(got, want, "row {row}");
    }
}
