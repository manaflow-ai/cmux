//! The binary run as `cmux` shows and accepts only the curated scopes; run as
//! `cmux-tui` it keeps the full grammar its own tooling uses
//! (plans/cmux-next/state-ownership.md, section 5).
#![cfg(unix)]

use std::fs;
use std::os::unix::fs::symlink;
use std::path::PathBuf;
use std::process::{Command, Output};
use std::time::{SystemTime, UNIX_EPOCH};

struct Names {
    dir: PathBuf,
}

impl Names {
    fn new(label: &str) -> Self {
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir()
            .join(format!("cmux-surface-{label}-{}-{stamp}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        for name in ["cmux", "cmux-tui"] {
            symlink(env!("CARGO_BIN_EXE_cmux-tui"), dir.join(name)).unwrap();
        }
        Self { dir }
    }

    fn run(&self, name: &str, args: &[&str]) -> Output {
        Command::new(self.dir.join(name))
            .args(args)
            .env("LC_ALL", "C")
            .env("LANG", "C")
            .env_remove("CMUX_TUI_SOCKET")
            .env_remove("CMUX_SOCKET_PATH")
            .env_remove("CMUX_BUNDLE_ID")
            .env_remove("CMUX_TAG")
            .output()
            .unwrap()
    }

    fn missing(&self, name: &str) -> String {
        self.dir.join(name).display().to_string()
    }
}

impl Drop for Names {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

#[test]
fn ios_verify_help_works_without_a_checkout_or_git() {
    let names = Names::new("ios-verify-help");
    for flag in ["-h", "--help"] {
        let output = Command::new(names.dir.join("cmux"))
            .args(["ios", "verify", flag])
            .current_dir(&names.dir)
            .env("CMUX_UI_LAYER_REPO", &names.dir)
            .env("PATH", &names.dir)
            .output()
            .unwrap();
        assert!(output.status.success(), "{flag}: {}", text(&output.stderr));
        let help = text(&output.stdout);
        assert!(help.contains("Usage: cmux ios verify"), "{help}");
        assert!(help.contains("--plan"), "{help}");
    }
}

#[test]
fn cmux_help_lists_only_the_curated_scopes() {
    let names = Names::new("help");
    let output = names.run("cmux", &["--help"]);
    assert!(output.status.success(), "{}", text(&output.stderr));
    let help = text(&output.stdout);
    // `machine` is curated since the machine catalog reads (59d0076c54c):
    // `cmux machine list` and `cmux machine <selector> show` only.
    for scope in
        ["workspace", "terminal", "notification", "acp", "window", "settings", "events", "machine"]
    {
        assert!(help.contains(&format!("  {scope} ")), "{scope} missing:\n{help}");
    }
    for hidden in ["raw", "provider", "pairing", "projection", "sidebar"] {
        assert!(!help.contains(&format!("  {hidden} ")), "{hidden} listed:\n{help}");
    }
    assert!(help.contains("--idempotency-key"), "{help}");
    // `cmux-tui` still documents its full grammar.
    let full = text(&names.run("cmux-tui", &["--help"]).stdout);
    assert!(full.contains("  raw "), "{full}");
}

#[test]
fn cmux_refuses_hidden_scopes_before_touching_a_socket() {
    let names = Names::new("refuse");
    let socket = names.missing("mux.sock");
    for args in [
        vec!["raw", "command", "--request-json", "{\"cmd\":\"identify\"}"],
        vec!["projection", "show"],
        vec!["provider", "authority", "install"],
    ] {
        let mut argv = vec!["--socket", socket.as_str(), "--app-socket", socket.as_str()];
        argv.extend(&args);
        let output = names.run("cmux", &argv);
        assert_eq!(output.status.code(), Some(2), "{args:?}: {}", text(&output.stderr));
        assert!(text(&output.stderr).contains("is not part of cmux"), "{}", text(&output.stderr));
    }
}

#[test]
fn cmux_tui_still_sends_the_cloud_guest_spellings() {
    let names = Names::new("guest");
    let socket = names.missing("mux.sock");
    // Parsing succeeds; only the missing socket fails (exit 3, not usage 2).
    for args in [
        vec!["raw", "command", "--request-json", "{\"cmd\":\"url-open\"}"],
        vec!["--json", "session", "current", "snapshot"],
    ] {
        let mut argv = vec!["--socket", socket.as_str()];
        argv.extend(&args);
        let output = names.run("cmux-tui", &argv);
        assert_eq!(output.status.code(), Some(3), "{args:?}: {}", text(&output.stderr));
    }
}

/// Workspace groups, rooms and closed history are daemon resources: the
/// `cmux` name sends them to the session socket, never to the app.
#[test]
fn cmux_state_scopes_go_to_the_session_daemon() {
    let names = Names::new("group");
    let socket = names.missing("mux.sock");
    for args in [
        vec!["workspace", "group", "list"],
        vec!["room", "list"],
        vec!["closed", "list"],
        vec!["tab", "group", "list"],
    ] {
        let mut full = vec!["--socket", socket.as_str()];
        full.extend(args.iter().copied());
        let output = names.run("cmux", &full);
        let stderr = text(&output.stderr);
        assert_eq!(output.status.code(), Some(3), "{args:?}: {stderr}");
        assert!(stderr.contains("no cmux session is running"), "{args:?}: {stderr}");
    }
}

#[test]
fn private_process_modes_run_under_the_cmux_name() {
    let names = Names::new("process");
    for args in [
        ["machine-agent", "--help"],
        ["relay", "--help"],
        ["wg", "--help"],
        ["remote-probe", "--help"],
        ["remote-link", "--help"],
        ["install-self", "--help"],
    ] {
        let output = names.run("cmux", &args);
        let stderr = text(&output.stderr);
        assert!(
            !stderr.contains("not part of cmux") && !stderr.contains("unknown resource scope"),
            "{args:?}: {stderr}"
        );
        assert!(!output.stdout.is_empty() || !stderr.is_empty(), "{args:?} printed nothing");
    }
}

/// A classic cmux verb that has no route here names its resource command
/// (tests/tool-evals r3h: an agent tried `rename-workspace` and
/// `workspace-action --action rename` before finding `workspace rename`).
#[test]
fn a_classic_verb_names_its_resource_command() {
    let names = Names::new("classic-verbs");
    for (args, command) in [
        (&["rename-workspace", "shop api"][..], "cmux workspace current rename <name>"),
        (
            &["workspace-action", "--action", "rename", "--title", "x"][..],
            "cmux workspace current rename <name>",
        ),
        (&["list-workspaces"][..], "cmux workspace list"),
        (&["send", "ls"][..], "cmux terminal <terminal> write --text <text>"),
        (&["list-surfaces"][..], "cmux tab list"),
        (&["list-pane-surfaces"][..], "cmux tab list"),
        (&["new-surface"][..], "cmux tab create terminal"),
        (&["rename-surface", "x"][..], "cmux tab <tab> rename <name>"),
        (&["close-surface"][..], "cmux tab <tab> close"),
        (&["rpc", "action.list", "{}"][..], "cmux action list"),
        (&["rpc", "snapshot.get"][..], "cmux action list"),
    ] {
        let output = names.run("cmux", args);
        let stderr = text(&output.stderr);
        assert!(!output.status.success(), "{args:?}");
        assert!(stderr.contains(command), "{args:?}: {stderr}");
    }
}

/// An app action the CLI offers (`cmux pane screenshot`) with no app to run it says it
/// needs the app, not "unknown or incomplete pane action", which sent agents looking
/// for another way (tests/tool-evals r13d).
#[test]
fn an_app_action_with_no_app_says_it_needs_the_app() {
    let names = Names::new("no-app-action");
    let dir = cmux_unix_socket::short_test_dir("cmux-noapp");
    let missing = dir.path().join("app.sock");
    let socket = missing.display().to_string();
    let output = names.run(
        "cmux",
        &[
            "--app-socket",
            socket.as_str(),
            "pane",
            "screenshot",
            "--target",
            "pane_1",
            "--out",
            "x.png",
        ],
    );
    let stderr = text(&output.stderr);
    assert!(!output.status.success(), "{stderr}");
    // `--app-socket` names a socket where nothing listens: the error says so.
    assert!(stderr.contains("nothing is listening at"), "{stderr}");
    assert!(!stderr.contains("unknown or incomplete"), "{stderr}");
}

/// A one-connection app socket that answers every request with `result`.
/// The socket lives in a short directory from the shared helper, so its path
/// fits sun_path whatever $TMPDIR is. The returned guard removes it.
fn fake_app(
    result: serde_json::Value,
) -> (cmux_unix_socket::TestDir, PathBuf, std::thread::JoinHandle<()>) {
    use std::io::{BufRead, BufReader, Write};
    let dir = cmux_unix_socket::short_test_dir("cmux-sfc");
    let socket = dir.path().join("app.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    let handle = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let mut writer = stream;
        let mut line = String::new();
        while reader.read_line(&mut line).unwrap() > 0 {
            let request: serde_json::Value = serde_json::from_str(&line).unwrap();
            line.clear();
            let reply = serde_json::json!({"id": request["id"], "ok": true, "result": result});
            writeln!(writer, "{reply}").unwrap();
        }
    });
    (dir, socket, handle)
}

#[test]
fn accounts_list_warns_on_stderr_when_handles_are_not_stable() {
    for (stable, warns) in [(false, true), (true, false)] {
        let names = Names::new(&format!("handles-{stable}"));
        let result =
            serde_json::json!({"signed_in": true, "handles_stable": stable, "providers": []});
        let (_socket_dir, socket, app) = fake_app(result);
        let socket = socket.display().to_string();
        let output = names.run("cmux", &["--app-socket", &socket, "accounts", "list"]);
        app.join().unwrap();
        let stderr = text(&output.stderr);
        assert!(output.status.success(), "{stderr}");
        assert_eq!(
            stderr.contains("account handles change after restart: Keychain unavailable"),
            warns,
            "handles_stable {stable}: {stderr}"
        );
    }
}

/// The classic top-level discovery verbs that skills and agents still run
/// (`cmux identify`, `cmux --id-format both identify --json`, `cmux ping`,
/// `cmux capabilities`) reach the app's `system.*` methods instead of failing
/// as an unknown resource scope (cx-4w47 D1: a Chief turn ran `cmux identify`).
#[test]
fn classic_discovery_verbs_ask_the_app() {
    use std::io::{BufRead, BufReader, Write};
    let cases: [(&[&str], &str); 5] = [
        (&["identify"], "system.identify"),
        (&["--id-format", "both", "identify", "--json"], "system.identify"),
        (&["identify", "--id-format", "uuids"], "system.identify"),
        (&["ping"], "system.ping"),
        (&["capabilities", "--json"], "system.capabilities"),
    ];
    for (index, (args, method)) in cases.into_iter().enumerate() {
        let names = Names::new(&format!("classic-{index}"));
        let dir = cmux_unix_socket::short_test_dir("cmux-cls");
        let socket = dir.path().join("app.sock");
        let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        let app = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut writer = stream;
            let mut line = String::new();
            let mut methods = Vec::new();
            while reader.read_line(&mut line).unwrap() > 0 {
                let request: serde_json::Value = serde_json::from_str(&line).unwrap();
                line.clear();
                methods.push(request["method"].as_str().unwrap_or_default().to_owned());
                let result = serde_json::json!({"app": "cmux-next", "method": request["method"]});
                let reply = serde_json::json!({"id": request["id"], "ok": true, "result": result});
                writeln!(writer, "{reply}").unwrap();
            }
            methods
        });
        let socket = socket.display().to_string();
        let mut argv = vec!["--app-socket", socket.as_str()];
        argv.extend_from_slice(args);
        let output = names.run("cmux", &argv);
        let methods = app.join().unwrap();
        let stdout = text(&output.stdout);
        let stderr = text(&output.stderr);
        assert!(output.status.success(), "{args:?}: {stderr}");
        assert!(!stderr.contains("unknown resource scope"), "{args:?}: {stderr}");
        assert!(methods.iter().any(|sent| sent == method), "{args:?}: sent {methods:?}");
        assert!(stdout.contains(method), "{args:?}: {stdout}");
    }
    let names = Names::new("classic-help");
    for args in [&["identify", "--help"][..], &["help", "identify"][..]] {
        let output = names.run("cmux", args);
        let stdout = text(&output.stdout);
        assert!(output.status.success(), "{args:?}: {}", text(&output.stderr));
        assert!(stdout.contains("cmux identify | ping | capabilities"), "{args:?}: {stdout}");
    }
}

/// Each scope `cmux --help` lists answers `<scope> --help` and `help <scope>`
/// with its own usage, never the root help (the app scopes route before the
/// resource grammar; `window` is the app's windows, not a screen shorthand).
#[test]
fn every_routed_scope_prints_its_own_help() {
    let names = Names::new("scope-help");
    let cases: &[(&[&str], &str)] = &[
        (&["settings", "--help"], "cmux settings get"),
        (&["help", "settings"], "cmux settings get"),
        (&["window", "--help"], "cmux window list"),
        (&["help", "window"], "cmux window list"),
        (&["events", "--help"], "cmux events [--after"),
        (&["history", "--help"], "cmux history search"),
        (&["bookmark", "--help"], "cmux bookmark search"),
        (&["app", "--help"], "cmux app ping"),
        (&["action", "--help"], "cmux action describe"),
        (&["accounts", "--help"], "cmux accounts list"),
        (&["open", "--help"], "cmux open <path|url>"),
        (&["keybinding", "--help"], "cmux keybinding list"),
        (&["ghostty", "--help"], "cmux ghostty diagnostics"),
        (&["errors", "--help"], "cmux errors clear"),
        (&["browser", "page", "--help"], "cmux browser <tab_…|page|right> navigate"),
        (&["browser", "--help"], "cmux browser page|<tab_…>"),
        (&["browser", "--help"], "cmux browser open <url> [--workspace <selector>]"),
        (&["browser", "--help"], "cmux tab create browser --url <url>"),
        (&["notify", "--help"], "cmux notify --clear"),
        (&["help", "notify"], "cmux notify --clear"),
        (&["notification", "--help"], "cmux notification ack --client"),
    ];
    for (args, expected) in cases {
        let output = names.run("cmux", args);
        let stdout = text(&output.stdout);
        assert!(output.status.success(), "{args:?}: {}", text(&output.stderr));
        assert!(stdout.contains(expected), "{args:?} printed:\n{stdout}");
        assert!(!stdout.contains("cmux screen list"), "{args:?} printed screen help:\n{stdout}");
        assert!(!stdout.starts_with("cmux - terminal multiplexer"), "{args:?} printed root help");
    }
}

/// `cmux route` is gone (Leo, 2026-10-21: "literally nobody but us is using
/// cmux "route" so just removing it is fine"): neither `cmux route …` nor
/// `cmux acp route …` answers with the route grammar any more, and
/// `cmux accounts` keeps its own help.
#[test]
fn cmux_route_is_gone() {
    let names = Names::new("route-gone");
    for args in [&["route", "--help"][..], &["route", "add", "--help"], &["acp", "route", "--help"]]
    {
        let output = names.run("cmux", args);
        let all = format!("{}{}", text(&output.stdout), text(&output.stderr));
        assert!(!all.contains("route file"), "{args:?} still describes routes:\n{all}");
        assert!(!all.contains("--kind"), "{args:?} still takes route add's flags:\n{all}");
    }
    let acp = names.run("cmux", &["acp", "route", "--help"]);
    assert!(!acp.status.success(), "acp route is still a subcommand");
    assert!(text(&acp.stderr).contains("unrecognized subcommand 'route'"), "{}", text(&acp.stderr));
    let accounts = names.run("cmux", &["accounts", "--help"]);
    assert!(accounts.status.success(), "{}", text(&accounts.stderr));
    assert!(text(&accounts.stdout).contains("cmux accounts list"), "{}", text(&accounts.stdout));
}

/// `cmux route list` reaches the resource grammar, which refuses the word
/// before touching a socket or starting an acpmux daemon.
#[test]
fn cmux_route_list_is_an_unknown_scope() {
    let names = Names::new("route-unknown");
    let output = names.run("cmux", &["route", "list"]);
    let stderr = text(&output.stderr);
    assert_eq!(output.status.code(), Some(2), "{stderr}");
    assert!(stderr.contains("\"route\""), "{stderr}");
}

/// `cmux notify --help` names the flags `notify` takes (cx-894rb): it said
/// `--reply` was refused, while a reply banner typed into the terminal live.
#[test]
fn notify_help_names_reply_and_desktop() {
    let names = Names::new("notify-help");
    let output = names.run("cmux", &["notify", "--help"]);
    let stdout = text(&output.stdout);
    assert!(output.status.success(), "{}", text(&output.stderr));
    assert!(stdout.contains("[--reply]"), "{stdout}");
    assert!(stdout.contains("[--desktop true|false]"), "{stdout}");
    assert!(!stdout.contains("refused"), "{stdout}");
}

/// `acp` and `link` take their own options, so a cmux global option before
/// them names the fix instead of calling them unknown scopes. (`--json`
/// there is carried after the scope, docs/cli-conventions.md in cmuxterm-hq;
/// any other global option is refused, under `--json` as the error object.)
#[test]
fn global_options_before_acp_or_link_name_the_fix() {
    let names = Names::new("acp-globals");
    for scope in ["acp", "link", "harness"] {
        let output = names.run("cmux", &["--json", "--socket", "/nonexistent.sock", scope, "list"]);
        assert_eq!(output.status.code(), Some(2));
        let error: serde_json::Value = serde_json::from_slice(&output.stdout)
            .or_else(|_| serde_json::from_slice(&output.stderr))
            .unwrap();
        let message = error["message"].as_str().unwrap();
        assert!(!message.contains("unknown resource scope"), "{scope}: {message}");
        assert!(message.contains(&format!("cmux {scope} --help")), "{scope}: {message}");
    }
}

/// `cmux harness …` is `cmux acp harness …` (BRING-YOUR-OWN-HARNESS): the
/// short spelling the doctor fixes, the guide and the docs name works.
#[test]
fn cmux_harness_is_acp_harness() {
    let names = Names::new("harness-alias");
    let long = names.run("cmux", &["acp", "harness", "guide"]);
    let short = names.run("cmux", &["harness", "guide"]);
    assert!(long.status.success(), "cmux acp harness guide: {}", text(&long.stderr));
    assert!(short.status.success(), "cmux harness guide: {}", text(&short.stderr));
    assert_eq!(text(&short.stdout), text(&long.stdout));
    assert!(text(&short.stdout).contains("cmux harness doctor"), "{}", text(&short.stdout));
}

/// `cmux chats …` and `cmux harness …` name themselves in usage and errors,
/// not the long `cmux acp chats …` spelling.
#[test]
fn chats_and_harness_aliases_name_the_short_command_in_usage() {
    let names = Names::new("alias-usage");
    for (args, expected) in [
        (&["chats", "--help"][..], "Usage: cmux chats"),
        (&["chats", "open", "--help"][..], "Usage: cmux chats open"),
        (&["harness", "--help"][..], "Usage: cmux harness"),
    ] {
        let output = names.run("cmux", args);
        let stdout = text(&output.stdout);
        assert!(output.status.success(), "{args:?}: {}", text(&output.stderr));
        assert!(stdout.contains(expected), "{args:?} printed:\n{stdout}");
        assert!(!stdout.contains("cmux acp"), "{args:?} printed:\n{stdout}");
    }
    let output = names.run("cmux", &["chats", "bogus"]);
    let stderr = text(&output.stderr);
    assert_eq!(output.status.code(), Some(2), "{stderr}");
    assert!(stderr.contains("Usage: cmux chats"), "{stderr}");
    assert!(!stderr.contains("cmux acp"), "{stderr}");
    let long = names.run("cmux", &["acp", "chats", "--help"]);
    assert!(text(&long.stdout).contains("Usage: cmux acp chats"), "{}", text(&long.stdout));
}

#[test]
fn link_help_succeeds_on_stdout() {
    let names = Names::new("link-help");
    let output = names.run("cmux", &["link", "--help"]);
    assert!(output.status.success(), "{}", text(&output.stderr));
    assert!(text(&output.stdout).contains("cmux link <init|show"), "{}", text(&output.stdout));
}

#[test]
fn history_and_bookmark_search_without_text_say_what_is_missing() {
    let names = Names::new("search-text");
    for scope in ["history", "bookmark"] {
        let output = names.run("cmux", &[scope, "search"]);
        assert_eq!(output.status.code(), Some(2));
        let stderr = text(&output.stderr);
        assert!(stderr.contains(&format!("cmux {scope} search <text>")), "{scope}: {stderr}");
    }
}

/// `help <process scope>` is the same as `<process scope> --help`.
#[test]
fn help_names_the_process_scopes() {
    let names = Names::new("process-help");
    for (scope, expected) in
        [("acp", "Usage: cmux acp"), ("mcp", "cmux mcp serve"), ("link", "cmux link <init|show")]
    {
        let direct = names.run("cmux", &[scope, "--help"]);
        let output = names.run("cmux", &["help", scope]);
        let stdout = text(&output.stdout);
        assert!(output.status.success(), "help {scope}: {}", text(&output.stderr));
        assert!(stdout.contains(expected), "help {scope} printed:\n{stdout}");
        assert_eq!(stdout, text(&direct.stdout), "help {scope} differs from {scope} --help");
    }
}

/// Remote errors name the program that ran (`cmux`, not `cmux-tui`), and
/// `remote known-daemons` takes the global --socket like every other scope.
#[test]
fn remote_errors_name_the_invoked_program_and_known_daemons_takes_socket() {
    let names = Names::new("remote-errors");
    for args in [&["remote", "bogus"][..], &["remote", "known-daemons", "--bogus"][..]] {
        let output = names.run("cmux", args);
        let stderr = text(&output.stderr);
        assert!(!output.status.success(), "{args:?}");
        assert!(stderr.starts_with("cmux: "), "{args:?}: {stderr}");
    }
    let state = names.dir.join("state");
    let state = state.display().to_string();
    let output = names.run(
        "cmux",
        &[
            "--socket",
            "/nonexistent.sock",
            "--json",
            "remote",
            "known-daemons",
            "--state-dir",
            &state,
        ],
    );
    assert!(output.status.success(), "{}", text(&output.stderr));
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap(),
        serde_json::json!([])
    );
}

#[test]
fn welcome_prints_cmux_next_shortcuts_and_supports_help_and_json() {
    let names = Names::new("welcome");

    let colored = Command::new(names.dir.join("cmux"))
        .arg("welcome")
        .env("LC_ALL", "C")
        .env("LANG", "C")
        .env("TERM", "xterm-256color")
        .env_remove("NO_COLOR")
        .output()
        .unwrap();
    assert!(colored.status.success(), "{}", text(&colored.stderr));
    let banner = text(&colored.stdout);
    assert!(banner.contains("38;2;0;212;255m"), "missing gradient logo:\n{banner}");
    for expected in [
        "Shortcuts",
        "⌘N",
        "New Workspace",
        "^ + `",
        "New Terminal Tab",
        "⌘J S",
        "New Agent Chat",
        "⌘I",
        "Show/Hide Chief",
        "⇧⌘P",
        "Command Palette…",
        "https://cmux.com/next/docs",
        "https://discord.gg/xsgFEVrWCZ",
        "https://github.com/manaflow-ai/cmux",
        "founders@cmux.com",
        "cmux --help",
        "cmux settings keyboard-shortcuts",
        "cmux feedback",
    ] {
        assert!(banner.contains(expected), "missing {expected:?} in:\n{banner}");
    }
    assert!(!banner.contains("Toggle Right Sidebar"), "stale classic shortcut in:\n{banner}");

    let plain = Command::new(names.dir.join("cmux"))
        .arg("welcome")
        .env("LC_ALL", "C")
        .env("LANG", "C")
        .env("NO_COLOR", "1")
        .output()
        .unwrap();
    assert!(plain.status.success(), "{}", text(&plain.stderr));
    assert!(
        !text(&plain.stdout).contains("\x1b["),
        "NO_COLOR kept escapes:\n{}",
        text(&plain.stdout)
    );

    let help_flag = names.run("cmux", &["welcome", "--help"]);
    let help_word = names.run("cmux", &["help", "welcome"]);
    assert!(help_flag.status.success(), "{}", text(&help_flag.stderr));
    assert!(help_word.status.success(), "{}", text(&help_word.stderr));
    assert!(text(&help_flag.stdout).contains("Usage: cmux welcome"));
    assert_eq!(text(&help_flag.stdout), text(&help_word.stdout));

    for argv in [&["welcome", "--json"][..], &["--json", "welcome"][..]] {
        let json_out = names.run("cmux", argv);
        assert!(json_out.status.success(), "{argv:?}: {}", text(&json_out.stderr));
        let parsed: serde_json::Value = serde_json::from_slice(&json_out.stdout).unwrap();
        assert!(!parsed["shortcuts"].as_array().unwrap().is_empty());
        assert_eq!(parsed["commands"]["shortcuts"], "cmux settings keyboard-shortcuts");
    }

    let quiet = names.run("cmux", &["welcome", "--quiet"]);
    assert!(quiet.status.success(), "{}", text(&quiet.stderr));
    assert!(quiet.stdout.is_empty());

    let bogus = names.run("cmux", &["welcome", "--bogus"]);
    assert_eq!(bogus.status.code(), Some(2));
    let stderr = text(&bogus.stderr);
    assert!(stderr.contains("--bogus"), "{stderr}");
    assert!(!stderr.contains("unknown resource scope"), "{stderr}");

    // Every command named in the welcome footer parses without being an unknown scope.
    let missing_app = names.missing("no-app.sock");
    for argv in [
        vec!["--help"],
        vec!["--app-socket", missing_app.as_str(), "settings", "keyboard-shortcuts"],
        vec!["--app-socket", missing_app.as_str(), "feedback"],
    ] {
        let res = names.run("cmux", &argv);
        let stderr = text(&res.stderr);
        assert_ne!(res.status.code(), Some(2), "{argv:?}: {stderr}");
        assert!(!stderr.contains("unknown resource scope"), "{argv:?}: {stderr}");
    }
}
