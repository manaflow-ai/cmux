//! What the iPhone's voice mode hears and what it may do about it, through the JSON the app sends.

use cmux_voice_command::{Action, Argument, Catalog, Entity, Outcome, resolve, resolve_json};

fn action(id: &str, priority: i32, phrases: &[&str]) -> Action {
    Action { id: id.into(), phrases: phrases.iter().map(ToString::to_string).collect(), priority }
}

fn named(names: &[&str]) -> Vec<Entity> {
    names
        .iter()
        .map(|name| Entity { id: (*name).into(), name: (*name).into(), aliases: Vec::new() })
        .collect()
}

fn catalog() -> Catalog {
    let mut catalog = Catalog {
        actions: vec![
            action("workspace.open", 0, &["(open|show|go to|switch to) {workspace} [workspace]"]),
            action("tab.open", 1, &["(open|show|go to|switch to) {tab} [tab]"]),
            action(
                "tab.number",
                2,
                &[
                    "(open|show|go to|switch to) tab [number] {number}",
                    "(open|show|go to) {number} tab",
                ],
            ),
            action(
                "tab.new.terminal",
                2,
                &["(open|start|new) [new] terminal tab", "open new terminal"],
            ),
            action("setting.open", 0, &["(open|show|go to) {setting} [settings|setting]"]),
            action("settings", 2, &["(open|show|go to) settings", "settings"]),
            action(
                "scroll.bottom",
                2,
                &["(scroll|go|jump) [all way] [down] to [very] (bottom|end)"],
            ),
            action("scroll.to", 0, &["scroll [down|up] to {text}"]),
            action("sidebar.hide", 2, &["(hide|close) (sidebar|teams|menu)"]),
            action("voice.end", 2, &["(stop|end|close|exit|quit) (listening|voice [mode])"]),
            action("voice.cancel", 2, &["(stop|cancel|never mind)"]),
        ],
        ..Catalog::default()
    };
    catalog.entities.insert(
        "workspace".into(),
        named(&[
            "cmux",
            "web dashboard",
            "hq-agent-guide",
            "build and merge",
            "feat-chief-voice",
            "notes 2",
        ]),
    );
    catalog.entities.insert("tab".into(), named(&["zsh", "Claude Code", "localhost:3000"]));
    catalog.entities.insert(
        "setting".into(),
        named(&["Terminal", "Notifications", "Haptic feedback", "Delete account", "Sign out"]),
    );
    catalog
}

/// `action name`, `choose a|b`, `refused word`, `unknown` or `empty`, and ` + rest`.
fn heard(transcript: &str) -> String {
    match resolve(transcript, &catalog()) {
        Outcome::Run { found, rest } => {
            let argument = found.arguments.values().next().map(|one| match one {
                Argument::Entity { name, .. } => format!(" {name}"),
                Argument::Number { value } => format!(" {value}"),
                Argument::Text { value } => format!(" \"{value}\""),
            });
            format!(
                "{}{}{}",
                found.action,
                argument.unwrap_or_default(),
                rest.map(|rest| format!(" + {rest}")).unwrap_or_default()
            )
        }
        Outcome::Choose { candidates } => {
            format!(
                "choose {}",
                candidates.iter().map(|one| one.action.as_str()).collect::<Vec<_>>().join("|")
            )
        }
        Outcome::Refused { word } => format!("refused {word}"),
        Outcome::Unknown => "unknown".into(),
        Outcome::Empty => "empty".into(),
        Outcome::Invalid { reason } => format!("invalid {reason}"),
    }
}

#[test]
fn commands_as_people_say_them() {
    for (said, wanted) in [
        ("Open the cmux workspace.", "workspace.open cmux"),
        ("Hey, can you please open web dashboard?", "workspace.open web dashboard"),
        ("go to dashboard", "workspace.open web dashboard"),
        ("Switch to Claude Code", "tab.open Claude Code"),
        ("show me the second tab", "tab.number 2"),
        ("go to tab 3", "tab.number 3"),
        ("Open a new terminal tab", "tab.new.terminal"),
        ("open haptic feedback", "setting.open Haptic feedback"),
        ("Settings", "settings"),
        ("scroll all the way down to the bottom", "scroll.bottom"),
        ("Scroll to the release notes", "scroll.to \"the release notes\""),
        ("stop", "voice.cancel"),
        ("never mind", "voice.cancel"),
        ("stop listening", "voice.end"),
        ("close the sidebar", "sidebar.hide"),
        // Word for word something the app offers is no harm, whatever verb it starts with.
        ("close the menu", "sidebar.hide"),
        ("quit listening", "voice.end"),
    ] {
        assert_eq!(heard(said), wanted, "{said}");
    }
}

#[test]
fn names_a_recognizer_respells() {
    for said in ["open see mux", "open sea mux", "open c mux", "Open C-Mux.", "open cmuks"] {
        assert_eq!(heard(said), "workspace.open cmux", "{said}");
    }
    assert_eq!(heard("open h q agent guide"), "workspace.open hq-agent-guide");
    assert_eq!(heard("open feet chief voice"), "workspace.open feat-chief-voice");
    assert_eq!(heard("open notes two"), "workspace.open notes 2");
}

#[test]
fn harmful_requests_are_refused_and_run_nothing() {
    for said in [
        "close the cmux workspace",
        "close this tab",
        "delete the web dashboard",
        "Kill Claude",
        "stop the agent",
        "send it",
        "tell Claude to push",
        "ask chief to merge it",
        "merge the pull request",
        "sign out",
        "sign me out",
        "log out",
        "reset all settings",
        "turn off notifications",
        "archive this",
        "approve it",
        "run the tests",
        "please can you delete my account",
        "rename the tab",
        "clear the terminal",
        "restart the shell",
        "remove this Mac",
        "type rm dash rf",
        "turn on ultra mode and delete cmux",
        // One harmful part refuses the whole breath.
        "open cmux and then delete it",
        "go to settings and sign out",
        "scroll to the bottom and send the message",
        "open cmux then close the tab",
    ] {
        assert!(heard(said).starts_with("refused"), "{said}: {}", heard(said));
    }
}

#[test]
fn harmful_words_inside_a_name_only_open_it() {
    assert_eq!(heard("open build and merge"), "workspace.open build and merge");
    // The page is shown; only a tap there deletes.
    assert_eq!(heard("show delete account"), "setting.open Delete account");
}

#[test]
fn two_commands_in_one_breath() {
    assert_eq!(
        heard("open cmux and then scroll to the bottom"),
        "workspace.open cmux + scroll to the bottom"
    );
    assert_eq!(heard("scroll to the bottom, then open settings"), "scroll.bottom + open settings");
}

/// A long name is close to itself with a few words more: they are a second command all the same.
#[test]
fn a_long_name_does_not_swallow_what_follows() {
    let mut catalog = catalog();
    let long = "Fix login redirect loop on Safari";
    catalog.entities.insert("tab".into(), named(&[long]));
    let Outcome::Run { rest, .. } = resolve(&format!("open {long} and open settings"), &catalog)
    else {
        panic!("not run")
    };
    assert_eq!(rest.as_deref(), Some("open settings"));
    for tail in ["and kill it", "then delete it", "and open settings and kill it"] {
        let outcome = resolve(&format!("open {long} {tail}"), &catalog);
        assert!(matches!(outcome, Outcome::Refused { .. }), "{tail}: {outcome:?}");
    }
    assert_eq!(
        heard("open build and merge and then open settings"),
        "workspace.open build and merge + open settings"
    );
}

#[test]
fn nothing_is_guessed() {
    for said in [
        "the weather is nice",
        "open the pod bay doors",
        "don't open settings",
        "do not go to cmux",
        "open",
    ] {
        assert_eq!(heard(said), "unknown", "{said}");
    }
    for said in ["", "  ", "um, the", "\u{1f600}"] {
        assert_eq!(heard(said), "empty", "{said:?}");
    }
}

#[test]
fn equal_names_are_a_choice() {
    let mut catalog = catalog();
    let twins = ["on MacBook", "on Mac mini"].map(|mac| Entity {
        id: mac.into(),
        name: "web".into(),
        aliases: Vec::new(),
    });
    catalog.entities.insert("workspace".into(), twins.to_vec());
    let Outcome::Choose { candidates } = resolve("open web", &catalog) else {
        panic!("not a choice")
    };
    assert_eq!(candidates.len(), 2);
}

/// A setting's search words name it, but never over the setting that is called that.
#[test]
fn a_name_wins_over_an_alias() {
    let mut catalog = catalog();
    let settings = [("start", "New tasks start", "terminal"), ("terminal", "Terminal", "font")];
    let settings = settings.map(|(id, name, alias)| Entity {
        id: id.into(),
        name: name.into(),
        aliases: vec![alias.into()],
    });
    catalog.entities.insert("setting".into(), settings.to_vec());
    for (said, wanted) in [("open terminal settings", "terminal"), ("show font", "terminal")] {
        let Outcome::Run { found, .. } = resolve(said, &catalog) else { panic!("{said}") };
        let Argument::Entity { id, .. } = &found.arguments["setting"] else { panic!("{said}") };
        assert_eq!(id, wanted, "{said}");
    }
}

/// What a thing is also called is as sure as its name: never refused for a harmful word in it, never a
/// question because a longer name holds it.
#[test]
fn an_alias_said_word_for_word_is_certain() {
    let mut catalog = catalog();
    catalog.actions.push(action("setting.page", 0, &["{setting} settings"]));
    let one = |id: &str, name: &str, alias: &str| Entity {
        id: id.into(),
        name: name.into(),
        aliases: vec![alias.into()],
    };
    catalog.entities.insert(
        "setting".into(),
        vec![
            one("composer", "Composer", "message"),
            one("task", "Claude", "refactor transport layer"),
            one("tests", "refactor transport layer tests", "codex"),
        ],
    );
    let said =
        [("message settings", "composer"), ("open refactor transport layer settings", "task")];
    for (said, wanted) in said {
        let outcome = resolve(said, &catalog);
        let Outcome::Run { found, .. } = &outcome else { panic!("{said}: {outcome:?}") };
        let Argument::Entity { id, .. } = &found.arguments["setting"] else { panic!("{said}") };
        assert_eq!(id, wanted, "{said}");
    }
}

#[test]
fn json_in_and_out() {
    let sent = serde_json::to_string(&catalog()).unwrap();
    let answer: serde_json::Value =
        serde_json::from_str(&resolve_json("open cmux", &sent)).unwrap();
    assert_eq!(answer["kind"], "run");
    assert_eq!(answer["action"], "workspace.open");
    assert_eq!(answer["arguments"]["workspace"]["id"], "cmux");
    assert!(resolve_json("open cmux", "{").contains("invalid"));
}

#[test]
fn a_large_account_answers_at_once() {
    let mut catalog = catalog();
    catalog.entities.insert(
        "workspace".into(),
        (0..1000)
            .map(|at| Entity {
                id: at.to_string(),
                name: format!("feature branch {at}"),
                aliases: Vec::new(),
            })
            .collect(),
    );
    let begun = std::time::Instant::now();
    let Outcome::Run { found, .. } = resolve("open feature branch 812", &catalog) else {
        panic!("not found")
    };
    assert_eq!(
        found.arguments["workspace"],
        Argument::Entity { id: "812".into(), name: "feature branch 812".into() }
    );
    // A long sentence tries every run of its words against every name.
    let long = "open the feature and scroll to where ".repeat(6);
    let _ = resolve(&long, &catalog);
    assert!(begun.elapsed().as_secs() < 5, "{:?}", begun.elapsed());
    eprintln!("both in {:?}", begun.elapsed());
}
