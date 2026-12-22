use super::*;

/// Drive the PTY with the bytes ssh relays. A plain sh leaves the report
/// intact until host loss, with no local prompt hook to overwrite it.
#[test]
fn cmux_next_host_loss_during_ssh_restores_local_shells_and_new_tabs() {
    let _exclusive = exclusive_process_test();
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    let root = fs::canonicalize(temp.path()).unwrap();
    let mut harness = respawn_harness_unstarted("ssh-cwd");
    harness.shell_integration = false;
    // Kill only the host that owns each test shell, including on macOS
    // where the shared holder is the default.
    harness.extra_env.push(("CMUX_TUI_TERMINAL_HOST_MODEL".into(), "hosts".into()));
    harness.extra_env.push(("HOME".into(), root.display().to_string()));
    harness.restart();

    let wait_cwd = |name: &str, expected: Option<&str>| {
        let deadline = Instant::now() + test_timeout(Duration::from_secs(10));
        loop {
            let tab = tab_named(&harness, name);
            if tab["cwd"].as_str() == expected {
                break;
            }
            assert!(Instant::now() < deadline, "{name} expected {expected:?}: {tab}");
            std::thread::sleep(Duration::from_millis(25));
        }
    };
    let local_report = r#"printf '\033]7;file://localhost%s\007' "$PWD""#;
    let mut terminals = Vec::new();
    for (name, report) in [
        ("fish", r"printf '\033]7;file://other.invalid/home/other-user\007'"),
        (
            "iterm",
            r"printf '\033]1337;RemoteHost=user@other.invalid\007\033]1337;CurrentDir=/usr\007'",
        ),
        ("deleted", r"printf '\033]7;file://other.invalid/usr\007'"),
    ] {
        let dir = root.join(name);
        fs::create_dir(&dir).unwrap();
        let (id, old, surface) = start_default_shell(&harness, name);
        assert!(!old.is_empty(), "{name} had no original incarnation");
        send_line(&harness.socket, surface, &format!("cd '{}' && {local_report}", dir.display()));
        wait_cwd(name, Some(dir.to_str().unwrap()));
        send_line(&harness.socket, surface, report);
        wait_cwd(name, None);
        if name == "deleted" {
            // The saved local folder disappears while the remote shell owns the prompt.
            send_line(&harness.socket, surface, "cd /");
            assert_eq!(echo_value(&harness, surface, "left", "$PWD"), "/");
            fs::remove_dir(&dir).unwrap();
        }
        terminals.push((name, id, old, dir));
    }
    for (_, id, _, _) in &terminals {
        kill_current_shell_and_host(&harness, id);
    }
    for (name, id, old, dir) in terminals {
        let new = wait_for_respawn(&harness, &id, &old);
        let lines = wait_for_respawn_lines(&harness, &id, 1);
        assert_eq!(lines.len(), 1, "{name}: {lines:?}");
        assert_eq!(lines[0]["old_incarnation"], old.as_str());
        assert_eq!(lines[0]["new_incarnation"], new.as_str());
        assert_eq!(lines[0]["cause"], "died_without_exit_status");
        let tab = tab_named(&harness, name);
        assert_eq!(tab["terminal_id"].as_str(), Some(id.as_str()));
        assert_eq!(tab["dead"], false, "{tab}");
        let surface = tab["surface"].as_u64().unwrap();
        let expected = if name == "deleted" { &root } else { &dir };
        let expected = expected.to_str().unwrap();
        assert_eq!(echo_value(&harness, surface, "recovered", "$PWD"), expected);

        // Open the tab before the first local prompt in the collision case.
        // A fresh OSC 7 could otherwise hide an inherited remote /usr.
        // Exercise ordinary prompt inheritance in the other two panes.
        if name != "iterm" {
            send_line(&harness.socket, surface, local_report);
            wait_cwd(name, Some(expected));
        }
        let tree = request(&harness.socket, serde_json::json!({"cmd":"list-workspaces"}));
        let workspace =
            tree["workspaces"].as_array().unwrap().iter().find(|w| w["name"] == name).unwrap();
        let pane = workspace["screens"][0]["panes"][0]["id"].as_u64().unwrap();
        let created = request(&harness.socket, serde_json::json!({"cmd":"new-tab","pane":pane}));
        let next = created["surface"].as_u64().expect("new-tab returned no surface");
        assert_ne!(next, surface);
        let inherited = echo_value(&harness, next, "inherited", "$PWD");
        assert_ne!(inherited, "/usr", "new tab inherited the remote folder");
        if name == "iterm" && inherited != expected {
            // A cleared folder selects the daemon's default. This harness
            // starts it in the test runner's cwd with a private HOME.
            let default = fs::canonicalize(".").unwrap();
            let default = if default.parent().is_some() { &default } else { &root };
            assert_eq!(fs::canonicalize(&inherited).unwrap(), *default, "{tab}");
        } else {
            assert_eq!(inherited, expected, "{tab}");
        }
    }
}
