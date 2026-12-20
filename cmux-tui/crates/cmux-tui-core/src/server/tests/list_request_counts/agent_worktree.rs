//! A terminal agent can change worktrees without its parent shell sending OSC 7.

use super::*;

#[test]
fn agent_worktree_follows_the_live_session_and_leaves_the_shell_alone() {
    let session = Session::of("agent-worktree", 2);
    let mux = &session.mux;
    let repo = session.repository("project", "main");
    session.give_directories(std::slice::from_ref(&repo));
    let linked = repo.join(".claude/worktrees/sunrise");
    let git = repo.join(".git/worktrees/sunrise");
    let nested = linked.join("module");
    std::fs::create_dir_all(&nested).unwrap();
    std::fs::create_dir_all(&git).unwrap();
    std::fs::write(linked.join(".git"), format!("gitdir: {}\n", git.display())).unwrap();
    std::fs::write(git.join("HEAD"), "ref: refs/heads/feature/sunrise\n").unwrap();
    std::fs::write(git.join("commondir"), "../..\n").unwrap();
    let surface = session.surfaces[0];
    let runtime = mux.surface(surface).unwrap();
    let terminal = runtime.terminal_public_id().unwrap();
    let shell = runtime.published_directory().unwrap();
    let render = Arc::new(RenderService::new());
    let app = Connection::open(mux, &render, &TAB_CAPABILITIES);
    let hook = |event, native, key| {
        let ingress = crate::agent_hooks::agent_hook_journal_ingress(
            "claude",
            event,
            Some(terminal.as_str()),
            native,
        )
        .unwrap();
        mux.append_journal_ingress(&ingress, "test", key).unwrap();
    };
    let root = json!({"session_id":"parent", "cwd":shell});
    let moved = json!({"session_id":"parent", "cwd":nested});
    hook("SessionStart", root.clone(), "start");
    hook("UserPromptSubmit", root.clone(), "prompt");
    let first = app.list_since(mux, &json!({}));
    let known = known_of(&first);
    let events = mux.subscribe();

    // A tool call changing only cwd has no roster transition.
    hook("PostToolUse", moved.clone(), "enter");
    assert_eq!(changed_tabs_on_branch(&events, "feature/sunrise"), [(surface, true)]);
    let tree = app.list_since(mux, &known);
    let tab = &tree["workspaces"][0]["screens"][0]["panes"][0]["tabs"][0];
    assert_eq!(tab["cwd"], json!(linked.canonicalize().unwrap()));
    assert_eq!(tab["git_branch"], "feature/sunrise");
    assert_eq!(tree["workspaces"][1]["screens"][0]["panes"][0]["tabs"][0]["git_branch"], "main");
    assert_eq!(runtime.published_directory().as_deref(), Some(shell.as_str()));

    hook("PreToolUse", moved.clone(), "repeat");
    hook("PreToolUse", json!({"session_id":"other", "cwd":shell}), "foreign");
    hook("PreToolUse", json!({"session_id":"parent", "agent_id":"child", "cwd":shell}), "child");
    hook("PreToolUse", json!({"session_id":"parent", "cwd":"../relative"}), "invalid");
    hook("PreToolUse", json!({"session_id":"parent", "cwd":repo.join("absent")}), "missing");
    assert!(changed_tabs(&events).is_empty(), "no update for repeated or unrelated hooks");

    // Stop also refreshes the notification badge. Every such tab still shows the worktree.
    hook("Stop", json!({"session_id":"parent"}), "idle");
    assert!(
        changed_tabs_on_branch(&events, "feature/sunrise")
            .iter()
            .all(|change| *change == (surface, true))
    );
    assert!(app.list(mux).contains("feature/sunrise"));

    hook("UserPromptSubmit", json!({"session_id":"parent", "cwd":repo}), "return");
    assert_eq!(changed_tabs_on_branch(&events, "main").last(), Some(&(surface, true)));
    assert_eq!(
        app.list_since(mux, &json!({}))["workspaces"][0]["screens"][0]["panes"][0]["tabs"][0]["cwd"],
        shell
    );
    hook("PostToolUse", moved.clone(), "enter");
    assert!(changed_tabs(&events).is_empty(), "replayed hook");
    // The launch subdirectory can disappear while the linked worktree stays valid.
    std::fs::remove_dir(&shell).unwrap();
    hook("PostToolUse", moved.clone(), "again");
    assert_eq!(changed_tabs_on_branch(&events, "feature/sunrise"), [(surface, true)]);
    hook("SessionEnd", moved.clone(), "end");
    assert_eq!(changed_tabs_on_branch(&events, "main").last(), Some(&(surface, true)));
    hook("PreToolUse", moved, "late");
    assert!(!app.list(mux).contains("feature/sunrise"));
    session.end();
}
