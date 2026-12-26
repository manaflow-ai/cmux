//! NEW-TERMINAL-INHERITS-CWD (cx-zld): through a real daemon, a terminal
//! that moved to another folder (`cd`, then its OSC 7 report) gives that
//! folder to every new terminal created beside it without a `cwd`: a new
//! tab, a split, a new pane and a new screen of its workspace. Like
//! Ghostty's `tab-`, `split-` and `window-inherit-working-directory`. Also
//! `workspace create --cwd` with a command.
#![cfg(unix)]

use super::*;

/// The JSON `terminal list`, keyed by terminal id.
fn terminals(server: &HeadlessServer) -> Vec<(String, Option<String>)> {
    let listed = json_output(&json_cli(server, &["terminal", "list"]));
    listed
        .as_array()
        .unwrap_or_else(|| panic!("terminal list returns an array: {listed}"))
        .iter()
        .map(|terminal| {
            let id = terminal["id"].as_str().unwrap_or_else(|| panic!("no id: {terminal}"));
            (id.to_string(), terminal["cwd"].as_str().map(str::to_string))
        })
        .collect()
}

/// Waits until terminal `id` reports `folder`; returns what it reported last.
fn wait_for_cwd(server: &HeadlessServer, id: &str, folder: &str) -> Option<String> {
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        let cwd =
            terminals(server).into_iter().find(|(each, _)| each == id).and_then(|(_, cwd)| cwd);
        if cwd.as_deref() == Some(folder) || Instant::now() > deadline {
            return cwd;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn new_terminals_start_in_the_folder_the_focused_terminal_moved_to() {
    let launch = unique_temp_dir("inherit-cwd-launch");
    let target = unique_temp_dir("inherit-cwd-target");
    fs::create_dir_all(&launch).unwrap();
    fs::create_dir_all(&target).unwrap();
    // The daemon reports physical paths (macOS /tmp is /private/tmp).
    let launch = launch.canonicalize().unwrap();
    let target = target.canonicalize().unwrap();
    let target = target.to_str().unwrap();
    let server = HeadlessServer::start_in("inherit-cwd", &launch);

    assert_success(&json_cli(&server, &["tab", "create", "terminal"]));
    let first = terminals(&server);
    assert_eq!(first.len(), 1, "one terminal: {first:?}");
    let first = first[0].0.clone();
    let tree = raw_json(&server, serde_json::json!({"id": "tree", "cmd": "list-workspaces"}));
    let workspace = &tree["workspaces"][0];
    let screen = &workspace["screens"][0];
    let pane = screen["active_pane"].as_u64().unwrap_or_else(|| panic!("no pane: {tree}"));
    let surface = screen["panes"][0]["tabs"][0]["surface"]
        .as_u64()
        .unwrap_or_else(|| panic!("no surface: {tree}"));

    // The person moves the terminal: `cd`, and the shell reports the folder (OSC 7).
    let text = format!("cd '{target}' && printf '\\033]7;file://localhost%s\\007' \"$PWD\"\n");
    raw_json(
        &server,
        serde_json::json!({"id": "cd", "cmd": "send", "surface": surface, "text": text}),
    );
    assert_eq!(
        wait_for_cwd(&server, &first, target).as_deref(),
        Some(target),
        "the first terminal moved"
    );

    let creations = [
        ("new tab", serde_json::json!({"cmd": "new-tab", "pane": pane, "cols": 80, "rows": 24})),
        (
            "split",
            serde_json::json!({"cmd": "split", "pane": pane, "dir": "right", "cols": 80, "rows": 24}),
        ),
        ("new pane", serde_json::json!({"cmd": "new-pane", "pane": pane, "cols": 80, "rows": 24})),
        (
            "new screen",
            serde_json::json!({"cmd": "new-screen", "workspace": workspace["id"], "cols": 80, "rows": 24}),
        ),
    ];
    let mut failures = Vec::new();
    for (index, (what, mut request)) in creations.into_iter().enumerate() {
        // Every creation targets the moved terminal's pane or its workspace.
        let before = terminals(&server).into_iter().map(|(id, _)| id).collect::<Vec<_>>();
        request["id"] = serde_json::json!(format!("create-{index}"));
        raw_json(&server, request);
        let created = terminals(&server)
            .into_iter()
            .filter(|(id, _)| !before.contains(id))
            .map(|(id, _)| id)
            .collect::<Vec<_>>();
        assert_eq!(created.len(), 1, "{what}: one new terminal, got {created:?}");
        let cwd = wait_for_cwd(&server, &created[0], target);
        if cwd.as_deref() != Some(target) {
            failures.push(format!("{what} started in {cwd:?}"));
        }
    }
    assert!(failures.is_empty(), "new terminals must start in {target}: {failures:?}");
}

/// The text in `path` once a writer finished its line.
fn wait_for_line(path: &std::path::Path) -> String {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        if let Ok(text) = fs::read_to_string(path)
            && text.ends_with('\n')
        {
            return text;
        }
        assert!(Instant::now() < deadline, "{} never appeared", path.display());
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// `workspace create --cwd` with a command (hq#1870 P1 9, classic
/// `new-workspace --cwd --command`): the first terminal runs it in that folder.
#[test]
fn workspace_create_runs_its_first_terminal_in_the_given_folder_and_command() {
    let server = HeadlessServer::start("workspace-create-launch");
    // The daemon reports physical paths (macOS /tmp is /private/tmp).
    let folder = unique_temp_dir("workspace-create-cwd");
    fs::create_dir_all(&folder).unwrap();
    let folder = folder.canonicalize().unwrap();
    let folder_text = folder.to_str().unwrap();

    let argv_out = server.dir.join("argv.out");
    let created = json_cli(
        &server,
        &[
            "workspace",
            "create",
            "--name",
            "build",
            "--cwd",
            folder_text,
            "--",
            "/bin/sh",
            "-c",
            &format!("pwd -P > '{}'", argv_out.display()),
        ],
    );
    assert_success(&created);
    assert!(json_output(&created)["value"]["workspace_id"].is_string(), "{created:?}");
    assert_eq!(wait_for_line(&argv_out), format!("{folder_text}\n"));

    let shell_out = server.dir.join("shell.out");
    let created = json_cli(
        &server,
        &[
            "workspace",
            "create",
            "--cwd",
            folder_text,
            "--shell",
            &format!("pwd -P > '{}'", shell_out.display()),
        ],
    );
    assert_success(&created);
    assert_eq!(wait_for_line(&shell_out), format!("{folder_text}\n"));

    // An empty workspace has no terminal to launch.
    let refused = json_cli(&server, &["workspace", "create", "--empty", "--cwd", folder_text]);
    assert!(!refused.status.success(), "an empty workspace took a cwd");
    assert_eq!(json_error(&refused)["code"], "validation.invalid", "{refused:?}");
}

/// The Mac opens a surface stream when a tab first appears. Reading the
/// saved screen through the CLI alone misses a refusal on this path.
fn check_late_attach(server: &HeadlessServer, terminal: &str, marker: &str) {
    use base64::Engine as _;

    let tree = raw_json(server, serde_json::json!({"id": "tree", "cmd": "list-workspaces"}));
    let tab = tree["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .map(|workspace| &workspace["screens"][0]["panes"][0]["tabs"][0])
        .find(|tab| tab["content_resource_id"] == terminal)
        .expect("kept terminal in workspace tree");
    assert_eq!(tab["dead"], true);
    let mut stream = UnixStream::connect(&server.socket).unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    let attach = serde_json::json!({
        "id": 1, "cmd": "attach-surface", "surface": tab["surface"],
        "cols": 101, "rows": 33,
        "expected_generation": tree["generation"], "expected_terminal_id": terminal,
    });
    writeln!(stream, "{attach}").unwrap();
    let mut line = String::new();
    BufReader::new(stream).read_line(&mut line).unwrap();
    let event: serde_json::Value = serde_json::from_str(&line).unwrap();
    assert_eq!(event["event"], "vt-state", "{event}");
    let bytes =
        base64::engine::general_purpose::STANDARD.decode(event["data"].as_str().unwrap()).unwrap();
    let replay = String::from_utf8_lossy(&bytes);
    assert!(replay.contains(marker), "{replay:?}");
}

/// Keep the workspace, its output and the actual exit code even when the
/// command finishes before a client can attach to its terminal.
fn check_workspace_exit(
    server: &HeadlessServer,
    command: &[&str],
    code: u32,
    marker: &str,
) -> String {
    let created = json_cli(server, &[&["workspace", "create"][..], command].concat());
    assert_success(&created);
    let result = json_output(&created);
    let value = &result["value"];
    let terminal = value["terminal_id"].as_str().unwrap();
    let waited =
        json_cli(server, &["terminal", terminal, "process", "wait", "--timeout-ms", "10000"]);
    assert_success(&waited);
    let shown = json_output(&json_cli(server, &["terminal", terminal, "show"]));
    assert_eq!(shown["lifecycle"], "exited", "{shown}");
    assert_eq!(shown["exit"]["outcome"], serde_json::json!({"kind":"exit","code":code}), "{shown}");
    let listed = json_output(&json_cli(server, &["workspace", "list"]));
    assert!(
        listed.as_array().unwrap().iter().any(|workspace| workspace["id"] == value["workspace_id"]),
        "{listed}"
    );
    check_late_attach(server, terminal, marker);
    let text = wait_for_screen(server, terminal, marker);
    assert!(text.contains(marker), "{text}");
    text
}

#[test]
fn workspace_create_keeps_command_exit_and_diagnoses_shell_path() {
    let server =
        HeadlessServer::start_with_options("workspace-exit", None, None, &[("SHELL", "/bin/sh")]);
    let output = check_workspace_exit(
        &server,
        &["--", "/bin/sh", "-c", "echo finished; exit 7"],
        7,
        "finished",
    );
    assert!(!output.contains("cmux: Shell exited"), "{output}");
    check_workspace_exit(&server, &["--shell", "echo success"], 0, "success");
    let text = check_workspace_exit(
        &server,
        &["--shell", "PATH=/usr/local/bin:/private/fixture; cmux_missing_path_fixture_command"],
        127,
        "Missing from search path: /opt/homebrew/bin",
    );
    assert!(text.contains("cmux: Shell exited 127"), "{text}");
    assert!(!text.contains("Missing from search path: /usr/local/bin"), "{text}");
    assert!(!text.contains("/private/fixture"), "{text}");
}

#[test]
fn workspace_create_respects_fish_syntax_and_path() {
    let Ok(found) = Command::new("/bin/sh").args(["-c", "command -v fish"]).output() else {
        return;
    };
    if !found.status.success() {
        return;
    }
    let fish = std::str::from_utf8(&found.stdout).unwrap().trim();
    let server =
        HeadlessServer::start_with_options("workspace-fish", None, None, &[("SHELL", fish)]);
    check_workspace_exit(&server, &["--shell", "set v success; echo $v"], 0, "success");
    let text = check_workspace_exit(
        &server,
        &["--shell", "set -gx PATH /opt/homebrew/bin; cmux_missing_path_fixture_command"],
        127,
        "Missing from search path: /usr/local/bin",
    );
    assert!(!text.contains("Missing from search path: /opt/homebrew/bin"), "{text}");
}
