use std::path::Path;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::*;

fn args(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

#[test]
fn parse_refuses_replace_without_consent() {
    assert_eq!(parse(&args(&[])).unwrap().verb, Verb::List);
    let dry = parse(&args(&["--from", "nightly", "--only", "settings,themes"])).unwrap();
    assert_eq!((dry.verb, dry.apply, dry.only.len()), (Verb::Plan, false, 2));
    assert!(parse(&args(&["--from", "x", "--apply", "--replace"])).unwrap_err().contains("--yes"));
    assert!(parse(&args(&["--from", "x", "--replace", "--yes"])).is_err());
    assert!(parse(&args(&["--from", "x", "--apply", "--replace", "--yes"])).unwrap().replace);
    assert!(parse(&args(&["--only", "settings"])).is_err());
    assert!(parse(&args(&["--from", "x", "--only", "nope"])).is_err());
    assert_eq!(parse(&args(&["offer", "--answered"])).unwrap().verb, Verb::Offer);
}

/// Answers each app verb the import runs as the app would.
#[derive(Default)]
struct Fake {
    calls: Vec<Vec<String>>,
    panes: usize,
}

impl Runner for Fake {
    fn cmux(&mut self, args: &[String]) -> Ran {
        self.calls.push(args.to_vec());
        let words: Vec<&str> = args.iter().map(String::as_str).collect();
        let result = match words.as_slice() {
            [_, "workspace", "create", ..] => json!({"created": {"workspace": "ws_new"}}),
            [_, "workspace", _, "show"] => {
                json!({"workspace": {"id": "ws_new", "screens": [{"panes": [{"id": "pane_1"}]}]}})
            }
            [_, "pane", _, "split", ..] => {
                self.panes += 1;
                json!({"created": {"pane": format!("pane_s{}", self.panes)}})
            }
            [_, "workspace", "group", "create", ..] => json!({"group": {"id": "grp_9"}}),
            [_, "browser", "profile", "list"] => json!({"profiles": [{"name": "Default"}]}),
            _ => json!({}),
        };
        Ran {
            code: 0,
            stdout: json!({"ok": true, "result": result}).to_string(),
            stderr: String::new(),
        }
    }
    fn pause(&mut self, _: Duration) {}
    fn now(&mut self) -> Instant {
        Instant::now()
    }
    fn fresh_name(&mut self) -> String {
        "fresh".into()
    }
}

fn write(path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}

fn context(home: &Path, bundle: &str) -> Context {
    Context {
        env: install::Env {
            user_home: home.to_path_buf(),
            app_folders: vec![home.join("Applications")],
        },
        this: Some(BuildIdentity::new(Some(bundle), None)),
        xdg_config_home: None,
    }
}

/// A DEV build's settings, theme, workspace (two terminals side by side in
/// their folders, a page, a group) and browser profile come into the
/// release build; a second run makes the workspace no second time.
#[test]
fn imports_a_dev_build_into_the_release_build_once() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let dev = BuildIdentity::new(Some("com.cmuxterm.app.debug.feature.x"), None);
    let env = install::Env { user_home: home.to_path_buf(), app_folders: Vec::new() };
    let places = install::Places::of(&dev, &env);
    write(&places.config_dir.join("cmux-next.json"), r#"{"terminal": {"fontSize": 15}}"#);
    write(&places.config_dir.join("themes/Night.json"), r#"{"name": "Night"}"#);
    write(
        &places.bundle_support.clone().unwrap().join("BrowserProfiles/profiles.json"),
        r#"[{"id": "default", "name": "Default"}, {"id": "u1", "name": "Work", "color": "blue"}]"#,
    );
    let snapshot = json!({
        "personal": {"groups": [{"id": "g", "name": "Team"}], "workspaces": [{"workspace_key": "k1", "group": "g"}]},
        "tree": {"workspaces": [{"kind": "normal", "key": "k1", "name": "api", "screens": [{
            "layout": {"type": "split", "dir": "right", "ratio": 0.4,
                       "a": {"type": "leaf", "pane": 1}, "b": {"type": "leaf", "pane": 2}},
            "panes": [
                {"id": 1, "tabs": [{"kind": "pty", "cwd": "/src/api"}]},
                {"id": 2, "tabs": [{"kind": "pty", "cwd": "/src/web"}, {"kind": "browser", "url": "https://example.com"}]}
            ]
        }]}]}
    });
    write(places.launch_snapshot.as_deref().unwrap(), &snapshot.to_string());

    let context = context(home, "com.cmuxterm.app");
    let command = parse(&args(&["--from", "feature-x", "--apply"])).unwrap();
    let mut runner = Fake::default();
    assert_eq!(execute(&context, &command, OutputMode::Json, &mut runner).unwrap(), 0);

    let release = install::Places::of(&BuildIdentity::new(Some("com.cmuxterm.app"), None), &env);
    assert_eq!(release.config_dir, home.join(".config").join(cmux_config::location::NEXT_DIR));
    assert!(release.config_dir.join("themes/Night.json").is_file());
    let settings = cmux_config::jsonc::parse(
        &std::fs::read_to_string(release.config_dir.join("cmux-next.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(settings["terminal"]["fontSize"], 15);

    let calls: Vec<String> = runner.calls.iter().map(|call| call[1..].join(" ")).collect();
    let expected = [
        "workspace create --name api --cwd /src/api",
        "workspace ws_new show",
        "pane pane_1 split --right --ratio 0.400 --cwd /src/web",
        "workspace ws_new open-url --url https://example.com",
        "workspace group create --name Team --reuse",
        "workspace group grp_9 add --workspace ws_new",
        "browser profile list",
        "browser profile create --name Work --color blue",
    ];
    for call in expected {
        assert!(calls.iter().any(|made| made == call), "{call} not in {calls:#?}");
    }

    let mut again = Fake::default();
    execute(&context, &command, OutputMode::Json, &mut again).unwrap();
    assert!(
        !again.calls.iter().any(|call| call.get(1).map(String::as_str) == Some("workspace")),
        "a workspace is made once: {:?}",
        again.calls
    );
}

#[test]
fn ghostty_settings_add_without_replacing() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    write(&home.join(".config/ghostty/config"), "font-size = 16\nfont-family = Menlo\n");
    let settings =
        home.join(".config").join(cmux_config::location::NEXT_DIR).join("cmux-next.json");
    write(&settings, "{\n  // mine\n  \"terminal\": {\"fontSize\": 12}\n}\n");
    let context = context(home, "com.cmuxterm.app");
    let command = parse(&args(&["--from", "ghostty", "--apply"])).unwrap();
    execute(&context, &command, OutputMode::Json, &mut Fake::default()).unwrap();
    let text = std::fs::read_to_string(&settings).unwrap();
    let value: Value = cmux_config::jsonc::parse(&text).unwrap();
    assert_eq!(
        (value["terminal"]["fontSize"].clone(), value["terminal"]["fontFamily"].clone()),
        (json!(12), json!("Menlo"))
    );
    assert!(text.contains("// mine"));
}

#[test]
fn the_offer_is_made_until_answered() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let key = "com.cmuxterm.app.debug.old";
    write(
        &home
            .join("Library/Application Support/cmux-next/builds")
            .join(key)
            .join("config/cmux-next.json"),
        "{\"a\": 1}",
    );
    let context = context(home, "com.cmuxterm.app");
    let installs = install::detect(&context.env, context.this.as_ref());
    assert!(installs.iter().any(|install| install.key == key));
    let this = installs.iter().find(|install| install.this).unwrap();
    assert!(!ledger::load(&this.places.import_dir).unwrap().offer_answered);
    let answered = parse(&args(&["offer", "--answered"])).unwrap();
    execute(&context, &answered, OutputMode::Json, &mut Fake::default()).unwrap();
    assert!(ledger::load(&this.places.import_dir).unwrap().offer_answered);
}
