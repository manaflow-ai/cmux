use super::*;

use serde_json::json;

fn words(w: &[&str]) -> Vec<String> {
    w.iter().map(|s| (*s).to_owned()).collect()
}

fn pats(p: &[&str]) -> Vec<String> {
    words(p)
}

/// A user settings file with env, model, permissions, statusLine and four hooks: two a guard
/// provider owns (a command and an http entry) and two it does not.
fn user() -> Value {
    json!({
        "env": {"A": "user", "B": "user"},
        "model": "user-model",
        "permissions": {"allow": ["Bash(true)"], "defaultMode": "acceptEdits"},
        "statusLine": {"type": "command", "command": "echo sl"},
        "hooks": {
            "PreToolUse": [
                {"matcher": "Bash", "hooks": [
                    {"type": "command", "command": "bash /opt/guards/pretool-hook.sh"},
                    {"type": "command", "command": "my-own-check"},
                ]},
                {"hooks": [{"type": "http", "url": "http://127.0.0.1:9/pretool"}]},
            ],
            "Stop": [{"hooks": [{"type": "command", "command": "/opt/guards/stop-hook.sh --x"}]}],
            "SessionStart": [{"hooks": [{"type": "command", "command": "echo hi"}]}],
        }
    })
}

const OWNS: &[&str] = &["*/guards/*-hook.sh*", "http://127.0.0.1:9/"];

/// A scratch folder with `settings.json` (`user`) in `cfg/` and a project folder `proj/`.
fn scratch(user: &Value) -> (tempfile::TempDir, std::path::PathBuf, std::path::PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let cfg = dir.path().join("cfg");
    let proj = dir.path().join("proj");
    std::fs::create_dir_all(&cfg).unwrap();
    std::fs::create_dir_all(proj.join(".claude")).unwrap();
    std::fs::write(cfg.join("settings.json"), user.to_string()).unwrap();
    (dir, cfg, proj)
}

/// The value of the one `--settings` in `argv`.
fn settings_of(argv: &[String]) -> Value {
    assert_eq!(argv.iter().filter(|a| *a == "--settings").count(), 1, "{argv:?}");
    let at = argv.iter().position(|a| a == "--settings").unwrap();
    serde_json::from_str(&argv[at + 1]).unwrap()
}

fn sources_of(argv: &[String]) -> String {
    assert_eq!(argv.iter().filter(|a| *a == SOURCES_FLAG).count(), 1, "{argv:?}");
    let at = argv.iter().position(|a| a == SOURCES_FLAG).unwrap();
    argv[at + 1].clone()
}

#[test]
fn glob_matches_whole_commands() {
    assert!(glob("*/guards/*-hook.sh*", "bash /opt/guards/pretool-hook.sh"));
    assert!(glob("*/guards/*-hook.sh*", "/opt/guards/stop-hook.sh --x"));
    assert!(!glob("*/guards/*-hook.sh*", "/opt/guards/stop.sh"));
    assert!(glob("a?c", "abc"));
    assert!(!glob("a?c", "abbc"));
    assert!(glob("*", ""));
    assert!(!glob("abc", "abcd"), "a glob matches the whole command");
    assert!(glob("**x*", "aaxbb"));
}

#[test]
fn http_patterns_own_http_entries_by_url_prefix_only() {
    let p = pats(&["http://127.0.0.1:9/"]);
    assert!(owns_entry(&p, &json!({"type": "http", "url": "http://127.0.0.1:9/pretool"})));
    assert!(!owns_entry(&p, &json!({"type": "http", "url": "http://127.0.0.1:90/pretool"})));
    assert!(
        !owns_entry(&p, &json!({"type": "command", "command": "http://127.0.0.1:9/x"})),
        "a URL pattern never owns a command"
    );
    let g = pats(&["*"]);
    assert!(!owns_entry(&g, &json!({"type": "http", "url": "http://x"})), "a glob owns commands");
    assert!(owns_entry(&g, &json!({"command": "x"})), "no type is a command");
}

#[test]
fn owned_entries_leave_and_empty_groups_and_events_go() {
    let Value::Object(mut s) = user() else { unreachable!() };
    assert_eq!(without_owned(&mut s, &pats(OWNS)), 3);
    assert_eq!(
        s["hooks"],
        json!({
            "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "my-own-check"}]}],
            "SessionStart": [{"hooks": [{"type": "command", "command": "echo hi"}]}],
        })
    );
    assert_eq!(without_owned(&mut s, &pats(OWNS)), 0);
}

#[test]
fn a_launch_loads_user_settings_without_owned_hooks() {
    let (_d, cfg, proj) = scratch(&user());
    let mut argv = words(&["claude", "--output-format", "stream-json", "--", "--settings"]);
    assert_eq!(apply(&mut argv, &proj, &cfg, &pats(OWNS)), 3);
    assert_eq!(argv[..3], words(&["claude", "--output-format", "stream-json"]));
    assert_eq!(sources_of(&argv), "project,local");
    assert_eq!(argv[argv.len() - 2..], words(&["--", "--settings"]), "positional words stay");
    let at = argv.iter().position(|a| a == "--settings").unwrap();
    let s: Value = serde_json::from_str(&argv[at + 1]).unwrap();
    assert_eq!(s["env"], json!({"A": "user", "B": "user"}));
    assert_eq!(s["model"], "user-model");
    assert_eq!(s["permissions"]["defaultMode"], "acceptEdits");
    assert_eq!(s["statusLine"]["command"], "echo sl");
    assert_eq!(
        s["hooks"]["PreToolUse"][0]["hooks"],
        json!([{"type": "command", "command": "my-own-check"}])
    );
    assert!(s["hooks"].get("Stop").is_none());
}

#[test]
fn the_launch_own_settings_stay_over_the_user_settings() {
    let (_d, cfg, proj) = scratch(&user());
    let own = json!({"model": "launch-model", "env": {"B": "launch"},
        "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "launch-stop"}]}]}});
    std::fs::write(proj.join("own.json"), own.to_string()).unwrap();
    let mut argv = words(&["claude", "--settings", r#"{"model":"x"}"#, "--settings=own.json"]);
    assert_eq!(apply(&mut argv, &proj, &cfg, &pats(OWNS)), 3);
    let s = settings_of(&argv);
    assert_eq!(s["model"], "launch-model");
    assert_eq!(s["env"], json!({"A": "user", "B": "launch"}));
    assert_eq!(
        s["hooks"]["Stop"],
        json!([{"hooks": [{"type": "command", "command": "launch-stop"}]}])
    );
    assert_eq!(s["permissions"]["allow"], json!(["Bash(true)"]));
}

#[test]
fn project_and_local_values_keep_ranking_over_the_user_values() {
    let (_d, cfg, proj) = scratch(&user());
    let project = json!({"model": "project-model", "permissions": {"allow": ["Read"]}});
    std::fs::write(proj.join(".claude/settings.json"), project.to_string()).unwrap();
    std::fs::write(proj.join(".claude/settings.local.json"), r#"{"env":{"A":"local"}}"#).unwrap();
    let mut argv = words(&["claude"]);
    apply(&mut argv, &proj, &cfg, &pats(OWNS));
    let s = settings_of(&argv);
    assert!(s.get("model").is_none(), "the project's model ranks over the user's: {s}");
    assert_eq!(s["env"], json!({"B": "user"}), "local's A ranks over the user's");
    assert_eq!(s["permissions"]["allow"], json!(["Bash(true)"]), "lists join across sources");
}

#[test]
fn named_sources_lose_only_user() {
    let (_d, cfg, proj) = scratch(&user());
    let mut argv = words(&["claude", "--setting-sources", "user,project"]);
    assert_eq!(apply(&mut argv, &proj, &cfg, &pats(OWNS)), 3);
    assert_eq!(sources_of(&argv), "project");

    let mut argv = words(&["claude", "--setting-sources=user"]);
    assert_eq!(apply(&mut argv, &proj, &cfg, &pats(OWNS)), 3);
    assert_eq!(sources_of(&argv), "");
    let s = settings_of(&argv);
    assert_eq!(s["model"], "user-model", "no project source: nothing shadows the user's");
}

#[test]
fn launches_with_nothing_owned_are_unchanged() {
    let (_d, cfg, proj) = scratch(&user());
    let start = words(&["claude", "--settings", r#"{"model":"x"}"#]);
    let same = |argv: &mut Vec<String>, cfg: &Path, owns: &[&str]| {
        assert_eq!(apply(argv, &proj, cfg, &pats(owns)), 0);
    };
    let mut argv = start.clone();
    same(&mut argv, &cfg, &[]);
    same(&mut argv, &cfg, &["nothing-matches"]);
    same(&mut argv, &proj.join("no-such-dir"), OWNS);
    assert_eq!(argv, start);

    let mut argv = words(&["claude", "--setting-sources", "project,local"]);
    same(&mut argv, &cfg, OWNS);
    assert_eq!(argv, words(&["claude", "--setting-sources", "project,local"]), "user not loaded");

    let mut argv = words(&["claude", "--settings", "missing.json"]);
    same(&mut argv, &cfg, OWNS);
    assert_eq!(argv, words(&["claude", "--settings", "missing.json"]), "unreadable own settings");

    std::fs::write(cfg.join("settings.json"), "{not json").unwrap();
    let mut argv = words(&["claude"]);
    same(&mut argv, &cfg, OWNS);
    assert_eq!(argv, words(&["claude"]), "unreadable user settings");
}

#[test]
fn config_dir_prefers_the_launch_env() {
    let env = std::collections::BTreeMap::from([
        ("CLAUDE_CONFIG_DIR".to_owned(), "/x/claude".to_owned()),
        ("HOME".to_owned(), "/h".to_owned()),
    ]);
    assert_eq!(config_dir(&env), Some("/x/claude".into()));
}
