use super::*;

fn terminal() -> ClosingTab {
    ClosingTab { kind: TabKind::Pty, ..ClosingTab::default() }
}

fn browser(url: &str) -> ClosingTab {
    ClosingTab { kind: TabKind::Browser, url: Some(url.to_owned()), ..ClosingTab::default() }
}

fn agent(name: Option<&str>) -> ClosingTab {
    ClosingTab { agent_at_work: true, agent: name.map(str::to_owned), ..terminal() }
}

fn answer(title: &str, program: Option<&str>) -> TerminalAnswer {
    TerminalAnswer { title: title.to_owned(), answered: true, program: program.map(str::to_owned) }
}

fn no_answer(title: &str) -> TerminalAnswer {
    TerminalAnswer { title: title.to_owned(), answered: false, program: None }
}

const BOTH: Warnings = Warnings { warn_tab: true, warn_agent: true };

#[test]
fn pages_new_tab_pages_and_dead_tabs_reopen_free() {
    for url in ["", "about:blank", "ABOUT:BLANK", "chrome://newtab/", "chrome://newtab"] {
        assert!(reopens_free(&browser(url)), "{url}");
    }
    assert!(reopens_free(&ClosingTab { kind: TabKind::Browser, ..ClosingTab::default() }));
    assert!(!reopens_free(&browser("https://example.com")));
    assert!(reopens_free(&ClosingTab { page: true, ..ClosingTab::default() }));
    assert!(reopens_free(&ClosingTab { new_tab_page: true, ..ClosingTab::default() }));
    assert!(reopens_free(&ClosingTab { dead: true, ..terminal() }));
    assert!(!reopens_free(&terminal()));
    assert!(!reopens_free(&ClosingTab::default()));
}

#[test]
fn a_new_chat_with_typed_text_does_not_reopen_free() {
    let draft = ClosingTab { new_tab_page: true, unsent_draft: true, ..ClosingTab::default() };
    assert!(!reopens_free(&draft));
    assert_eq!(toast(&[draft]), Toast::Show);
}

#[test]
fn several_real_tabs_show_the_toast() {
    assert_eq!(toast(&[browser("https://a.test"), ClosingTab::default()]), Toast::Show);
}

#[test]
fn tabs_that_reopen_free_never_count() {
    assert_eq!(toast(&[browser("about:blank"), browser("https://a.test")]), Toast::Skip);
    assert_eq!(toast(&[]), Toast::Skip);
}

#[test]
fn a_working_tab_shows_the_toast() {
    assert_eq!(toast(&[agent(Some("claude"))]), Toast::Show);
    assert_eq!(toast(&[ClosingTab { status_working: true, ..ClosingTab::default() }]), Toast::Show);
}

#[test]
fn one_tab_that_is_not_working_closes_quietly() {
    // Lawrence 2026-11-09: "Closed “lawrence@…:~/fun/cmuxterm-hq”  Undo" is an unnecessary
    // dialog. Cmd-Z and Reopen Closed bring one tab back; the toast is for work at risk.
    assert_eq!(toast(&[browser("about:blank"), terminal()]), Toast::Skip);
    assert_eq!(toast(&[terminal()]), Toast::Skip);
    assert_eq!(toast(&[browser("https://a.test")]), Toast::Skip);
}

#[test]
fn nothing_reads_with_both_warnings_off_or_no_live_terminal() {
    assert_eq!(reads(&[terminal()], Warnings::default()), None);
    assert_eq!(
        reads(&[browser("https://a.test"), ClosingTab { dead: true, ..terminal() }], BOTH),
        None
    );
}

#[test]
fn a_working_agent_is_its_own_question_never_the_program_one() {
    let tabs = [agent(Some("claude")), browser("https://a.test"), terminal(), agent(None)];
    assert_eq!(
        reads(&tabs, BOTH),
        Some(Reads { agents: vec![Some("Claude".to_owned()), None], others: vec![2] })
    );
}

#[test]
fn agent_names_read_capitalized() {
    assert_eq!(display_name(Some("claude")), Some("Claude".to_owned()));
    assert_eq!(display_name(Some("éclair")), Some("Éclair".to_owned()));
    assert_eq!(display_name(Some("")), None);
    assert_eq!(display_name(None), None);
}

#[test]
fn the_agent_warning_comes_first() {
    let agents = [Some("Claude".to_owned()), Some("Codex".to_owned())];
    assert_eq!(
        warning(&agents, &[answer("zsh", Some("vim"))], true, BOTH),
        Some(Warning::Agent { name: Some("Claude".to_owned()) })
    );
    let off = Warnings { warn_agent: false, ..BOTH };
    assert_eq!(
        warning(&agents, &[answer("zsh", Some("vim"))], true, off),
        Some(Warning::Programs { programs: vec!["vim".to_owned()], unanswered: vec![] })
    );
}

#[test]
fn programs_are_unique_and_sorted_and_a_shell_asks_nothing() {
    let answers = [
        answer("a", Some("vim")),
        answer("b", Some("htop")),
        answer("c", Some("vim")),
        answer("d", None),
    ];
    assert_eq!(
        warning(&[], &answers, false, BOTH),
        Some(Warning::Programs {
            programs: vec!["htop".to_owned(), "vim".to_owned()],
            unanswered: vec![]
        })
    );
    assert_eq!(warning(&[], &[answer("a", None)], true, BOTH), None);
}

#[test]
fn a_terminal_with_no_answer_asks_only_a_persons_close() {
    let answers = [no_answer("build"), answer("b", None)];
    assert_eq!(
        warning(&[], &answers, true, BOTH),
        Some(Warning::Programs { programs: vec![], unanswered: vec!["build".to_owned()] })
    );
    assert_eq!(warning(&[], &answers, false, BOTH), None);
    let tab_off = Warnings { warn_tab: false, ..BOTH };
    assert_eq!(warning(&[], &answers, true, tab_off), None);
}

#[test]
fn the_wire_reads_the_apps_spelling() {
    let tab: ClosingTab = serde_json::from_str(
        r#"{"kind":"pty","agentAtWork":true,"agent":"claude","unsentDraft":false,"newTabPage":false}"#,
    )
    .expect("tab");
    assert_eq!(tab, agent(Some("claude")));
    let other: ClosingTab = serde_json::from_str(r#"{"kind":"markdown"}"#).expect("other kind");
    assert_eq!(other.kind, TabKind::Other);
    assert_eq!(
        serde_json::to_value(Toast::Skip).expect("toast"),
        serde_json::json!({"decision": "skip"})
    );
    assert_eq!(
        serde_json::to_value(Warning::Agent { name: None }).expect("warning"),
        serde_json::json!({"kind": "agent", "name": null})
    );
}

#[test]
fn tab_warnings_off_read_no_terminal() {
    let agent_only = Warnings { warn_tab: false, warn_agent: true };
    assert_eq!(
        reads(&[agent(Some("claude")), terminal()], agent_only),
        Some(Reads { agents: vec![Some("Claude".to_owned())], others: vec![] })
    );
}

#[test]
fn a_running_command_is_a_known_program() {
    let command = ProgramFacts {
        command_since_ms: Some(5),
        prompt_since_ms: Some(9),
        ..ProgramFacts::default()
    };
    assert!(runs_known_program(&command));
    assert!(!runs_known_program(&ProgramFacts::default()));
}

/// htop or vim (activity `in_use`, no `busy`) is a running command too, so
/// Cmd-W on it keeps the tab in place through the read: no hide and restore.
#[test]
fn an_interactive_command_is_a_known_program() {
    let htop = ProgramFacts {
        in_use_since_ms: Some(5),
        prompt_since_ms: Some(9),
        ..ProgramFacts::default()
    };
    assert!(runs_known_program(&htop));
    assert!(runs_known_program(&ProgramFacts { prompt_since_ms: None, ..htop }));
}

#[test]
fn an_agent_or_program_status_counts_only_without_a_prompt() {
    let agent = ProgramFacts { agent_done: Some(false), ..ProgramFacts::default() };
    assert!(runs_known_program(&agent));
    assert!(!runs_known_program(&ProgramFacts { prompt_since_ms: Some(1), ..agent }));
    // An agent whose session ended (`done`) runs nothing known.
    assert!(!runs_known_program(&ProgramFacts {
        agent_done: Some(true),
        ..ProgramFacts::default()
    }));
    let status = ProgramFacts { program_status: true, ..ProgramFacts::default() };
    assert!(runs_known_program(&status));
    assert!(!runs_known_program(&ProgramFacts { prompt_since_ms: Some(1), ..status }));
}

#[test]
fn known_to_ask_needs_a_working_agent_with_its_warning_or_a_known_program() {
    let both = Warnings { warn_tab: true, warn_agent: true };
    let agent_off = Warnings { warn_tab: true, warn_agent: false };
    let agents = Reads { agents: vec![None], others: vec![] };
    assert!(known_to_ask(&agents, &[], both));
    assert!(!known_to_ask(&agents, &[], agent_off));
    let shell = ProgramFacts { prompt_since_ms: Some(1), ..ProgramFacts::default() };
    let running = ProgramFacts { command_since_ms: Some(1), ..ProgramFacts::default() };
    let others = Reads { agents: vec![], others: vec![0, 1] };
    assert!(!known_to_ask(&others, &[shell, shell], both));
    assert!(known_to_ask(&others, &[shell, running], agent_off));
    // An index past the tabs sent is no known program.
    assert!(!known_to_ask(&Reads { agents: vec![], others: vec![2] }, &[running, running], both));
}

fn chat(at_work: bool) -> ClosingChat {
    ClosingChat { session: true, at_work, agent: at_work.then(|| "claude".to_owned()) }
}

#[test]
fn keep_is_the_default_and_never_asks() {
    assert_eq!(
        serde_json::from_str::<ChatSessionClose>("\"keep\"").unwrap(),
        ChatSessionClose::Keep
    );
    assert_eq!(
        serde_json::from_str::<ChatSessionClose>("\"later\"").unwrap(),
        ChatSessionClose::Keep
    );
    assert_eq!(ChatSessionClose::default(), ChatSessionClose::Keep);
    for user in [true, false] {
        assert_eq!(
            chat_close(&[chat(false), chat(true)], ChatSessionClose::Keep, true, user),
            ChatClose::Keep
        );
    }
}

#[test]
fn ask_asks_a_person_for_an_idle_chat_too_and_never_a_script() {
    assert_eq!(
        chat_close(&[chat(false)], ChatSessionClose::Ask, true, true),
        ChatClose::Choose { count: 1, working: false, agent: None }
    );
    assert_eq!(
        chat_close(&[chat(false), chat(true)], ChatSessionClose::Ask, false, true),
        ChatClose::Choose { count: 2, working: true, agent: Some("Claude".to_owned()) }
    );
    assert_eq!(chat_close(&[chat(true)], ChatSessionClose::Ask, true, false), ChatClose::Keep);
}

#[test]
fn end_ends_and_confirms_only_a_working_agent_with_its_warning_on() {
    assert_eq!(chat_close(&[chat(false)], ChatSessionClose::End, true, true), ChatClose::End);
    assert_eq!(
        chat_close(&[chat(false), chat(true)], ChatSessionClose::End, true, true),
        ChatClose::ConfirmEnd { agent: Some("Claude".to_owned()) }
    );
    assert_eq!(chat_close(&[chat(true)], ChatSessionClose::End, false, true), ChatClose::End);
    // `cmux tab close` and other scripted closes end without asking.
    assert_eq!(chat_close(&[chat(true)], ChatSessionClose::End, true, false), ChatClose::End);
}

#[test]
fn chats_without_a_session_never_ask_or_end() {
    let new_chat = ClosingChat::default();
    for setting in [ChatSessionClose::Keep, ChatSessionClose::End, ChatSessionClose::Ask] {
        assert_eq!(
            chat_close(std::slice::from_ref(&new_chat), setting, true, true),
            ChatClose::Keep
        );
        assert_eq!(chat_close(&[], setting, true, true), ChatClose::Keep);
    }
}
