use std::fs;

use serde_json::{Value, json};

use crate::{Action, COMMAND_MARKER, Plan, run_with_context, tests::context};

#[test]
fn kiro_v3_global_hooks_install_preserve_foreign_and_enforce_ownership() {
    let root = tempfile::tempdir().unwrap();
    let context = context(root.path());
    let path = context.home.join(".kiro/hooks/cmux.json");

    // 1. Fresh install creates Kiro V3 global hooks JSON with silent commands (no `echo {}`).
    let install = Plan { action: Action::Install, providers: vec!["kiro".into()] };
    let result = run_with_context(&install, &context);
    assert!(!result.failed, "{}", result.value);
    assert_eq!(result.value["providers"][0]["state"], "installed");
    let doc: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(doc["version"], "v1");
    let hooks = doc["hooks"].as_array().unwrap();
    assert_eq!(hooks.len(), 4, "{doc}");
    for (entry, trigger) in
        hooks.iter().zip(["SessionStart", "UserPromptSubmit", "Stop", "SessionEnd"])
    {
        assert_eq!(entry["trigger"], trigger);
        assert_eq!(entry["enabled"], true);
        let cmd = entry["action"]["command"].as_str().unwrap();
        assert!(cmd.contains(COMMAND_MARKER), "{cmd}");
        assert!(cmd.contains(">/dev/null 2>&1"), "Kiro V3 must suppress stdout: {cmd}");
        assert!(!cmd.contains("echo {}"), "Kiro V3 must not echo JSON to stdout: {cmd}");
    }

    // 2. Foreign user hook preserved across reinstall and partial uninstall (ownership marker left disabled).
    let mut with_user = doc.clone();
    let user_hook = json!({
        "name": "user-lint",
        "trigger": "Stop",
        "action": {"type": "command", "command": "/usr/local/bin/user-lint"},
        "enabled": true,
    });
    with_user["hooks"].as_array_mut().unwrap().push(user_hook.clone());
    fs::write(&path, serde_json::to_vec(&with_user).unwrap()).unwrap();

    let uninstall = Plan { action: Action::Uninstall, providers: vec!["kiro".into()] };
    let result = run_with_context(&uninstall, &context);
    assert!(!result.failed, "{}", result.value);
    let after_uninstall: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    let kept = after_uninstall["hooks"].as_array().unwrap();
    assert!(kept.iter().any(|h| h == &user_hook), "foreign hook preserved: {after_uninstall}");
    assert!(
        kept.iter().any(|h| h["name"] == "cmux-ownership" && h["enabled"] == false),
        "disabled ownership marker preserved: {after_uninstall}"
    );

    // Status ignores the disabled ownership marker and reports absent.
    let status = Plan { action: Action::Status, providers: vec!["kiro".into()] };
    let st = run_with_context(&status, &context);
    assert_eq!(st.value["providers"][0]["state"], "absent", "{}", st.value);

    // Reinstall adopts the file via the disabled ownership marker and keeps the user hook.
    let reinstall = run_with_context(&install, &context);
    assert!(!reinstall.failed, "{}", reinstall.value);
    let after_reinstall: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(after_reinstall["hooks"].as_array().unwrap().len(), 5, "{after_reinstall}");
    assert!(after_reinstall["hooks"].as_array().unwrap().iter().any(|h| h == &user_hook));

    // 3. Unowned file with same name is refused by install and flagged as conflict by status.
    fs::write(&path, serde_json::to_vec(&json!({"version": "v1", "hooks": [user_hook]})).unwrap())
        .unwrap();
    let st = run_with_context(&status, &context);
    assert_eq!(st.value["providers"][0]["state"], "conflict", "{}", st.value);
    assert_eq!(st.value["providers"][0]["reason"], "not_owned", "{}", st.value);
    let refused = run_with_context(&install, &context);
    assert!(refused.failed, "unowned file must not be overwritten: {}", refused.value);

    // 4. Classic cmux Kiro V3 global hooks file is adopted cleanly.
    fs::write(
        &path,
        serde_json::to_vec(&json!({
            "version": "v1",
            "hooks": [
                {
                    "name": "cmux-stop",
                    "trigger": "Stop",
                    "action": {"type": "command", "command": "{ export CMUX_KIRO_GLOBAL_HOOK=1; : cmux-kiro-global-hook; } >/dev/null 2>&1; exit 0"},
                    "timeout": 5,
                    "enabled": true,
                },
                user_hook.clone(),
            ]
        }))
        .unwrap(),
    )
    .unwrap();
    let adopted = run_with_context(&install, &context);
    assert!(!adopted.failed, "{}", adopted.value);
    let after_adopt: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(after_adopt["hooks"].as_array().unwrap().len(), 5, "{after_adopt}");
    assert!(after_adopt["hooks"].as_array().unwrap().iter().any(|h| h == &user_hook));
}
