use super::*;

fn env<'a>(pairs: &'a [(&'a str, &'a str)]) -> impl Fn(&str) -> Option<String> + 'a {
    move |key| pairs.iter().find(|(k, _)| *k == key).map(|(_, v)| (*v).to_owned())
}

const DESKTOP: [(&str, &str); 5] = [
    ("CLAUDECODE", "1"),
    ("CLAUDE_CODE_ENTRYPOINT", "claude-desktop"),
    ("CLAUDE_CODE_SESSION_ID", "03214B87-953d-4ecf-98ae-93d337878273"),
    ("CLAUDE_CODE_MESSAGING_SOCKET", "/tmp/cc-socks/42.sock"),
    ("CLAUDE_CODE_MESSAGING_TOKEN", "tok"),
];

#[test]
fn the_shell_is_read_from_its_environment() {
    let desktop = Shell::Claude { proposed: "claude-desktop-03214b87".into() };
    assert_eq!(shell_of(env(&DESKTOP)), desktop);
    // A sender named for sends does not change which chat the shell is.
    let mut named = DESKTOP.to_vec();
    named.push(("ACPMUX_FROM", "someone"));
    assert_eq!(shell_of(env(&named)), desktop);
    assert_eq!(shell_of(env(&DESKTOP[..3])), Shell::ClaudeNoInbox);
    assert_eq!(shell_of(env(&[])), Shell::Other);
    let mut inside = DESKTOP.to_vec();
    inside.push(("ACPMUX_SESSION_ID", "s1"));
    inside.push((acpmux::hub::person::CALLER_TOKEN_ENV, "t"));
    assert_eq!(shell_of(env(&inside)), Shell::Acpmux);
}

/// `acpmux register` with no name: what the shell is, and the command to run.
#[test]
fn register_with_no_name_explains_itself_and_proposes_a_name() {
    let chat = Shell::Claude { proposed: "claude-desktop-03214b87".into() };
    let text = explain_text("acpmux", "build-mac", &chat, true);
    assert!(text.contains("\n  acpmux register claude-desktop-03214b87\n"), "{text}");
    assert!(text.contains("acpmux send build-mac/NAME MESSAGE"), "{text}");
    assert!(text.contains("One step"), "{text}");
    assert!(text.contains("acpmux register --install-hook"), "{text}");
    assert!(text.contains("acpmux register --list"), "{text}");
    let other = explain_text("cmux agent", "build-mac", &Shell::Other, true);
    assert!(other.contains("not inside a Claude Code chat"), "{other}");
    assert!(other.contains("ask it: \"run `cmux agent register NAME`\""), "{other}");
    assert!(other.contains("cmux agent new -m codex -n NAME"), "{other}");
    let inside = explain_text("acpmux", "h", &Shell::Acpmux, true);
    assert!(inside.contains("has a name already"), "{inside}");
    let no_inbox = explain_text("acpmux", "h", &Shell::ClaudeNoInbox, true);
    assert!(no_inbox.contains("CLAUDE_CODE_MESSAGING_SOCKET"), "{no_inbox}");
    // Off macOS nothing registers, whatever the shell.
    let linux = explain_text("acpmux", "h", &chat, false);
    assert!(linux.contains("only on macOS"), "{linux}");
    assert!(!linux.contains("acpmux register claude-desktop-03214b87"), "{linux}");
}

/// The one-step answer: the address, that delivery worked, and what keeps the name.
#[test]
fn a_one_step_register_says_how_to_reach_the_chat_and_how_it_survives_a_restart() {
    let v = json!({"name": "desktop-zoe", "family": "claude", "agentSessionId": "0321",
        "token": "registered", "oneStep": true, "delivered": true});
    let text = answer_text("acpmux", "build-mac", "desktop-zoe", &v, false);
    assert!(text.starts_with("registered desktop-zoe (claude session 0321)"), "{text}");
    assert!(text.contains("acpmux send build-mac/desktop-zoe MESSAGE"), "{text}");
    assert!(text.contains("delivery works"), "{text}");
    assert!(text.contains("acpmux register --install-hook"), "{text}");
    let kept = answer_text("acpmux", "build-mac", "desktop-zoe", &v, true);
    assert!(kept.contains("the renew hook is installed"), "{kept}");
    assert!(!kept.contains("--install-hook"), "{kept}");
    let mut failed = v.clone();
    failed["delivered"] = json!(false);
    failed["deliveryError"] = json!("connection refused");
    let text = answer_text("acpmux", "build-mac", "desktop-zoe", &failed, true);
    assert!(text.contains("did not reach this chat (connection refused)"), "{text}");
}

/// A register a script ran keeps the code step, and says why there is one.
#[test]
fn a_pending_register_says_why_a_code_went_and_who_finishes() {
    let v = json!({"pending": true, "name": "desktop-zoe", "pid": 42});
    let text = answer_text("cmux agent", "h", "desktop-zoe", &v, false);
    assert!(text.starts_with("not registered yet"), "{text}");
    assert!(text.contains("did not come straight from the chat's own shell"), "{text}");
    assert!(text.contains("`cmux agent register desktop-zoe --code ...`"), "{text}");
}

#[test]
fn the_list_says_which_chats_answer_and_whether_names_survive_a_restart() {
    let settings = Path::new("/home/p/.claude/settings.json");
    let v = json!({"host": "build-mac", "registered": [
        {"name": "desktop-zoe", "pid": 42, "answers": true, "why": null},
        {"name": "old", "pid": 7, "answers": false, "why": "its Claude Code process exited"},
    ]});
    let text = list_text("acpmux", &v, false, settings);
    assert!(text.contains("registered chats on build-mac"), "{text}");
    assert!(text.contains("\n  desktop-zoe  answers (process 42)"), "{text}");
    assert!(
        text.contains("\n  old          does not answer: its Claude Code process exited"),
        "{text}"
    );
    assert!(text.contains("renew hook: not in /home/p/.claude/settings.json"), "{text}");
    assert!(text.contains("acpmux register --install-hook"), "{text}");
    let none = list_text("acpmux", &json!({"host": "build-mac", "registered": []}), true, settings);
    assert!(none.contains("no chat is registered on build-mac"), "{none}");
    assert!(none.contains("`acpmux register NAME`"), "{none}");
    assert!(none.contains("renew hook: installed in"), "{none}");
}

#[test]
fn the_hook_is_added_once_and_everything_else_is_kept() {
    let doc = json!({
        "model": "opus",
        "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]},
    });
    let (next, added) = with_hook(&doc, "/usr/local/bin/acpmux register --renew").unwrap();
    assert_eq!(added, ["SessionStart", "Stop"]);
    assert_eq!(next["model"], "opus");
    assert_eq!(next["hooks"]["Stop"][0]["hooks"][0]["command"], "say done");
    assert_eq!(
        next["hooks"]["Stop"][1],
        json!({"hooks": [{"type": "command", "command": "/usr/local/bin/acpmux register --renew"}]})
    );
    assert_eq!(next["hooks"]["SessionStart"].as_array().unwrap().len(), 1);
    // A second run adds nothing.
    let (again, added) = with_hook(&next, "/usr/local/bin/acpmux register --renew").unwrap();
    assert!(added.is_empty());
    assert_eq!(again, next);
    // A wrapper script named for the renewal counts as installed.
    let wrapped = json!({"hooks": {
        "SessionStart": [{"hooks": [{"type": "command", "command": "~/t/acpmux_renew_hook.sh session-start"}]}],
        "Stop": [{"hooks": [{"type": "command", "command": "~/t/acpmux_renew_hook.sh stop"}]}],
    }});
    assert!(with_hook(&wrapped, "acpmux register --renew").unwrap().1.is_empty());
    // No file yet: a new document with only the hook.
    let (fresh, added) = with_hook(&Value::Null, "acpmux register --renew").unwrap();
    assert_eq!(added.len(), 2);
    assert_eq!(fresh.as_object().unwrap().len(), 1);
}

#[test]
fn settings_that_are_not_claude_codes_shape_are_refused_not_rewritten() {
    assert!(with_hook(&json!([1]), "c").is_err());
    assert!(with_hook(&json!({"hooks": "x"}), "c").is_err());
    assert!(with_hook(&json!({"hooks": {"Stop": {}}}), "c").is_err());
}

#[test]
fn the_installed_hook_is_read_from_the_settings_file() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("settings.json");
    assert!(!hook_installed(&path), "no file");
    std::fs::write(&path, b"{not json").unwrap();
    assert!(!hook_installed(&path));
    let (doc, _) = with_hook(&Value::Null, "acpmux register --renew").unwrap();
    std::fs::write(&path, serde_json::to_vec(&doc).unwrap()).unwrap();
    assert!(hook_installed(&path));
}

#[cfg(unix)]
#[test]
fn the_hook_command_names_the_cli_by_its_full_path() {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("my bin");
    std::fs::create_dir(&bin).unwrap();
    std::fs::write(bin.join("cmux"), b"").unwrap();
    let path = std::env::join_paths([dir.path().to_path_buf(), bin.clone()]).unwrap();
    assert_eq!(
        hook_command("cmux agent", Some(path.as_os_str())),
        format!("'{}' agent register --renew", bin.join("cmux").display())
    );
    // Not on PATH: the bare name.
    assert_eq!(hook_command("acpmux", Some(path.as_os_str())), "acpmux register --renew");
    assert_eq!(hook_command("acpmux", None), "acpmux register --renew");
}
