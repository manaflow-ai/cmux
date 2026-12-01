use crate::sidebar_tab_hover_line::*;

fn words() -> Words {
    Words {
        this_mac: "This Mac".into(),
        cloud: "Cloud".into(),
        new_tab: "New Tab".into(),
        paused: "Paused".into(),
        working: "Working".into(),
        done: "Done".into(),
        activity: None,
        kind_terminal: "Terminal".into(),
        kind_remote_terminal: "Remote Terminal".into(),
        kind_browser: "Browser".into(),
        kind_agent_chat: "Agent Chat".into(),
        kind_tab: "Tab".into(),
    }
}

fn standard() -> Style {
    Style {
        detail: vec![
            Field::Command,
            Field::Place,
            Field::Model,
            Field::State,
            Field::Machine,
            Field::Time,
        ],
        trailing: None,
        names_local_machine: false,
    }
}

fn tab(kind: TabKind, title: &str) -> Tab {
    Tab { title: title.into(), kind: Some(kind), ..Tab::default() }
}

fn local() -> Machine {
    Machine { kind: MachineKind::Local, name: "mbp".into() }
}

fn cloud() -> Machine {
    Machine { kind: MachineKind::Cloud, name: "box-1".into() }
}

fn some(s: &str) -> Option<String> {
    Some(s.to_owned())
}

#[test]
fn terminal_line_orders_command_place_time() {
    let mut t = tab(TabKind::Terminal, "zsh");
    t.command = some("cargo test");
    t.folder = some("~/fun/cmux");
    t.age = some("5m");
    let line = line(&t, &standard(), None, &words());
    assert_eq!(line.parts, ["cargo test", "~/fun/cmux", "5m"]);
    assert_eq!(line.place_index, Some(1));
    assert_eq!(line.trailing, None);
    assert_eq!(line.state_word, None);
    assert_eq!(line.title, "zsh");
}

#[test]
fn drops_parts_equal_to_title_case_insensitively_and_duplicates() {
    let mut t = tab(TabKind::Terminal, "~/FUN");
    t.folder = some("~/fun");
    t.command = some("vim");
    t.branch = some("vim");
    let style = Style { detail: vec![Field::Place, Field::Command, Field::Branch], ..standard() };
    let line = line(&t, &style, None, &words());
    assert_eq!(line.parts, ["vim"]);
    assert_eq!(line.place_index, None);
}

#[test]
fn work_line_goes_first_and_shifts_the_place() {
    let mut t = tab(TabKind::AgentChat, "chat");
    t.folder = some("~/a");
    t.work = some("2 subagents");
    let line = line(&t, &standard(), None, &words());
    assert_eq!(line.parts, ["2 subagents", "~/a"]);
    assert_eq!(line.place_index, Some(1));
    let mut empty = t.clone();
    empty.work = some("");
    assert_eq!(
        crate::sidebar_tab_hover_line::line(&empty, &standard(), None, &words()).parts,
        ["~/a"]
    );
}

#[test]
fn work_line_without_place_keeps_no_place_index() {
    let mut t = tab(TabKind::AgentChat, "chat");
    t.work = some("1 command");
    let line = line(&t, &standard(), None, &words());
    assert_eq!(line.parts, ["1 command"]);
    assert_eq!(line.place_index, None);
}

#[test]
fn trailing_field_leaves_the_detail_line() {
    let mut t = tab(TabKind::Terminal, "zsh");
    t.folder = some("~/a");
    t.age = some("3h");
    let style = Style { trailing: Some(Field::Time), ..standard() };
    let line = line(&t, &style, None, &words());
    assert_eq!(line.parts, ["~/a"]);
    assert_eq!(line.trailing.as_deref(), Some("3h"));
}

#[test]
fn no_fact_no_line() {
    let line = line(&tab(TabKind::NewTab, "New"), &standard(), None, &words());
    assert!(line.parts.is_empty());
}

#[test]
fn kind_field_and_words() {
    let w = words();
    let s = Style { detail: vec![Field::Kind], ..standard() };
    for (kind, word) in [
        (TabKind::Terminal, "Terminal"),
        (TabKind::RemoteTerminal, "Remote Terminal"),
        (TabKind::Browser, "Browser"),
        (TabKind::Conversation, "Agent Chat"),
        (TabKind::AgentChat, "Agent Chat"),
        (TabKind::NewTab, "Tab"),
        (TabKind::Other, "Tab"),
    ] {
        assert_eq!(text(Field::Kind, &tab(kind, "x"), None, &s, &w).as_deref(), Some(word));
    }
    // A tab with no kind reads as other.
    let none = Tab { title: "x".into(), ..Tab::default() };
    assert_eq!(text(Field::Kind, &none, None, &s, &w).as_deref(), Some("Tab"));
}

#[test]
fn branch_field() {
    let mut t = tab(TabKind::Terminal, "zsh");
    assert_eq!(text(Field::Branch, &t, None, &standard(), &words()), None);
    t.branch = some("");
    assert_eq!(text(Field::Branch, &t, None, &standard(), &words()), None);
    t.branch = some("main");
    assert_eq!(text(Field::Branch, &t, None, &standard(), &words()).as_deref(), Some("main"));
}

#[test]
fn state_field_skips_spinning_tabs() {
    let w = Words { activity: some("Needs input"), ..words() };
    let mut t = tab(TabKind::AgentChat, "chat");
    for (state, field, word) in [
        (TabState::Working, None, Some("Working")),
        (TabState::Busy, None, Some("Working")),
        (TabState::Paused, Some("Paused"), Some("Paused")),
        (TabState::Success, Some("Done"), Some("Done")),
        (TabState::Waiting, Some("Needs input"), Some("Needs input")),
        (TabState::Error, Some("Needs input"), Some("Needs input")),
    ] {
        t.state = state;
        assert_eq!(text(Field::State, &t, None, &standard(), &w).as_deref(), field, "{state:?}");
        assert_eq!(state_word(state, &w).as_deref(), word, "{state:?}");
    }
    assert_eq!(state_word(TabState::Idle, &words()), None);
}

#[test]
fn time_field_is_the_given_age() {
    let mut t = tab(TabKind::Terminal, "zsh");
    assert_eq!(text(Field::Time, &t, None, &standard(), &words()), None);
    t.age = some("2d");
    assert_eq!(text(Field::Time, &t, None, &standard(), &words()).as_deref(), Some("2d"));
}

#[test]
fn model_only_for_chats_command_only_for_terminals() {
    let s = standard();
    let w = words();
    for kind in [TabKind::AgentChat, TabKind::Conversation] {
        let t = Tab { model: some("opus"), command: some("ls"), ..tab(kind, "c") };
        assert_eq!(text(Field::Model, &t, None, &s, &w).as_deref(), Some("opus"));
        assert_eq!(text(Field::Command, &t, None, &s, &w), None);
    }
    for kind in [TabKind::Terminal, TabKind::RemoteTerminal] {
        let t = Tab { model: some("opus"), command: some("ls"), ..tab(kind, "c") };
        assert_eq!(text(Field::Model, &t, None, &s, &w), None);
        assert_eq!(text(Field::Command, &t, None, &s, &w).as_deref(), Some("ls"));
    }
    let empty = Tab { model: some(""), ..tab(TabKind::AgentChat, "c") };
    assert_eq!(text(Field::Model, &empty, None, &s, &w), None);
}

#[test]
fn page_place() {
    let w = words();
    let mut t = tab(TabKind::Browser, "Pull request");
    assert_eq!(crate::sidebar_tab_hover_line::page_place(&t, &w), None);
    t.host = some("github.com");
    assert_eq!(crate::sidebar_tab_hover_line::page_place(&t, &w).as_deref(), Some("github.com"));
    t.path = some("/manaflow-ai/cmux/pull/12");
    assert_eq!(
        text(Field::Place, &t, None, &standard(), &w).as_deref(),
        Some("github.com/manaflow-ai/cmux/pull/12")
    );
    // A page whose title is its host: the path alone, or nothing.
    t.title = "GitHub.com".into();
    assert_eq!(
        crate::sidebar_tab_hover_line::page_place(&t, &w).as_deref(),
        Some("/manaflow-ai/cmux/pull/12")
    );
    t.path = None;
    assert_eq!(crate::sidebar_tab_hover_line::page_place(&t, &w), None);
    // A browser's place is never its folder.
    let folder = Tab { folder: some("~/a"), ..tab(TabKind::Browser, "x") };
    assert_eq!(text(Field::Place, &folder, None, &standard(), &w), None);
}

#[test]
fn machine_text_kinds() {
    let w = words();
    for kind in [TabKind::Browser, TabKind::NewTab, TabKind::Other] {
        let t = Tab { machine: some("box"), ..tab(kind, "x") };
        assert_eq!(machine_text(&t, Some(&cloud()), true, &w), None);
    }
}

#[test]
fn machine_text_on_a_remote_workspace_names_only_another_machine() {
    let w = words();
    let mut t = tab(TabKind::Terminal, "zsh");
    assert_eq!(machine_text(&t, Some(&cloud()), true, &w), None);
    t.machine = some("cloud");
    assert_eq!(machine_text(&t, Some(&cloud()), true, &w), None, "same as the header word");
    t.machine = some("BOX-1");
    assert_eq!(machine_text(&t, Some(&cloud()), true, &w), None, "same as the workspace's name");
    t.machine = some("other");
    assert_eq!(machine_text(&t, Some(&cloud()), true, &w).as_deref(), Some("other"));
    let ssh = Machine { kind: MachineKind::Ssh, name: "pi".into() };
    t.machine = some("pi");
    assert_eq!(machine_text(&t, Some(&ssh), false, &w), None);
    let server = Machine { kind: MachineKind::Server, name: "srv".into() };
    assert_eq!(machine_text(&t, Some(&server), false, &w).as_deref(), Some("pi"));
}

#[test]
fn machine_text_on_a_local_or_unknown_workspace() {
    let w = words();
    let mut t = tab(TabKind::AgentChat, "chat");
    assert_eq!(machine_text(&t, None, true, &w), None);
    assert_eq!(machine_text(&t, Some(&local()), false, &w), None);
    assert_eq!(machine_text(&t, Some(&local()), true, &w).as_deref(), Some("This Mac"));
    t.machine = some("");
    assert_eq!(machine_text(&t, Some(&local()), true, &w).as_deref(), Some("This Mac"));
    t.machine = some("devbox");
    assert_eq!(machine_text(&t, None, false, &w).as_deref(), Some("devbox"));
    assert_eq!(machine_text(&t, Some(&local()), false, &w).as_deref(), Some("devbox"));
    // Through the style's flag.
    t.machine = None;
    let s = Style { names_local_machine: true, ..standard() };
    assert_eq!(text(Field::Machine, &t, Some(&local()), &s, &w).as_deref(), Some("This Mac"));
}

#[test]
fn machine_words() {
    let w = words();
    assert_eq!(machine_word(&local(), &w), "This Mac");
    assert_eq!(machine_word(&cloud(), &w), "Cloud");
    assert_eq!(machine_word(&Machine { kind: MachineKind::Ssh, name: "pi".into() }, &w), "pi");
    assert_eq!(machine_word(&Machine { kind: MachineKind::Server, name: "s".into() }, &w), "s");
}

#[test]
fn titles() {
    let w = words();
    assert_eq!(title(&tab(TabKind::Browser, "about:blank"), &w), "New Tab");
    assert_eq!(title(&tab(TabKind::Terminal, "about:blank"), &w), "about:blank");
    assert_eq!(
        title(&tab(TabKind::AgentChat, "gcp-codex-swarm-11/nightly-rollback"), &w),
        "nightly-rollback"
    );
    assert_eq!(title(&tab(TabKind::Conversation, "a/b"), &w), "b");
    assert_eq!(title(&tab(TabKind::AgentChat, "fix the a/b test"), &w), "fix the a/b test");
    assert_eq!(title(&tab(TabKind::AgentChat, "plain"), &w), "plain");
    assert_eq!(title(&tab(TabKind::Terminal, "a/b"), &w), "a/b");
}

#[test]
fn short_session_names_skip_empty_components() {
    // Swift's split drops empty pieces: "lane/" reads "lane"; "/" alone has none.
    assert_eq!(short_session_name(&tab(TabKind::AgentChat, "lane/")).as_deref(), Some("lane"));
    assert_eq!(short_session_name(&tab(TabKind::AgentChat, "/")), None);
    assert_eq!(short_session_name(&tab(TabKind::AgentChat, "")), None);
}

#[test]
fn the_short_title_drops_a_matching_part() {
    // The place equals the shown (short) title, not the raw one.
    let t = Tab { folder: some("Nightly"), ..tab(TabKind::AgentChat, "lane/nightly") };
    assert!(line(&t, &standard(), None, &words()).parts.is_empty());
}

#[test]
fn respond_round_trips_json() {
    let request: Request = serde_json::from_value(serde_json::json!({
        "tab": {"title": "zsh", "kind": "remote_terminal", "state": "success", "folder": "~/a",
                "command": "make", "machine": "devbox"},
        "style": {"detail": ["command", "place", "state", "machine"], "trailing": null},
        "machine": {"kind": "cloud", "name": "box"},
        "words": words(),
    }))
    .expect("request");
    let reply = serde_json::to_value(respond(request)).expect("reply");
    assert_eq!(
        reply,
        serde_json::json!({"parts": ["make", "~/a", "Done", "devbox"], "place_index": 1, "trailing": null,
                           "state_word": "Done", "title": "zsh"})
    );
}
