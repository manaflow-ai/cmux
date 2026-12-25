use std::path::Path;

use cmux_agent_pane_policy::build_identity::BuildIdentity;

use super::*;
use crate::install::{Env, Install};
use crate::plan::{self, Category};

fn dev(home: &Path, tag: &str) -> Install {
    let env = Env { user_home: home.to_path_buf(), app_folders: Vec::new() };
    Install::new(
        BuildIdentity::new(Some(&format!("com.cmuxterm.app.debug.{tag}")), None),
        None,
        &env,
    )
}

fn write(path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}

/// The whole flow between two DEV builds: dry run, apply without consent
/// (adds only, the differing value kept), apply with consent (replaced, the
/// old file in the backup), and the source never written.
#[test]
fn import_adds_then_replaces_only_with_consent_and_backs_up_first() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let (source, target) = (dev(home, "from"), dev(home, "to"));
    let (from, to) = (&source.places.config_dir, &target.places.config_dir);
    write(
        &from.join("cmux-next.json"),
        r#"{"terminal": {"fontSize": 15, "fontFamily": "Iosevka"}}"#,
    );
    write(&to.join("cmux-next.json"), "{\n  // mine\n  \"terminal\": {\"fontSize\": 12}\n}\n");
    write(&from.join("themes/Night.json"), r#"{"name": "Night"}"#);
    write(&from.join("keybindings.json"), r#"[{"key": "cmd+j", "command": "jump"}]"#);
    let source_before = std::fs::read(from.join("cmux-next.json")).unwrap();
    // Re-read what the source has now that its files exist.
    let source = dev(home, "from");

    let dry = plan::plan(&source, &target, &[]);
    let settings = dry.items.iter().find(|item| item.category == Category::Settings).unwrap();
    assert_eq!(settings.action, Action::Merge);
    assert_eq!(settings.added, ["terminal.fontFamily"]);
    assert_eq!(settings.differing, ["terminal.fontSize"]);
    assert!(!to.join("themes/Night.json").exists(), "a dry run writes nothing");

    let backups = target.places.import_dir.join("backups/one");
    let report = apply(&dry, Options { replace: false }, &backups);
    assert!(report.failed.is_empty(), "{:?}", report.failed);
    let after = std::fs::read_to_string(to.join("cmux-next.json")).unwrap();
    let value = cmux_config::jsonc::parse(&after).unwrap();
    assert_eq!(
        (value["terminal"]["fontSize"].clone(), value["terminal"]["fontFamily"].clone()),
        (12.into(), "Iosevka".into())
    );
    assert!(after.contains("// mine"));
    assert!(to.join("themes/Night.json").is_file() && to.join("keybindings.json").is_file());
    assert!(report.kept.iter().any(|kept| kept.starts_with("settings:")));
    assert_eq!(
        std::fs::read_to_string(backups.join("settings/cmux-next.json")).unwrap(),
        "{\n  // mine\n  \"terminal\": {\"fontSize\": 12}\n}\n"
    );

    let again = plan::plan(&source, &target, &[]);
    let backups = target.places.import_dir.join("backups/two");
    apply(&again, Options { replace: true }, &backups);
    let value =
        cmux_config::jsonc::parse(&std::fs::read_to_string(to.join("cmux-next.json")).unwrap())
            .unwrap();
    assert_eq!(value["terminal"]["fontSize"], 15);
    assert!(backups.join("settings/cmux-next.json").is_file());
    assert_eq!(
        std::fs::read(from.join("cmux-next.json")).unwrap(),
        source_before,
        "the source is never written"
    );
}

#[test]
fn shipped_builds_share_settings_so_nothing_is_imported() {
    let dir = tempfile::tempdir().unwrap();
    let env = Env { user_home: dir.path().to_path_buf(), app_folders: Vec::new() };
    let nightly =
        Install::new(BuildIdentity::new(Some("com.cmuxterm.app.nightly"), None), None, &env);
    write(&nightly.places.config_dir.join("cmux-next.json"), "{}");
    let nightly =
        Install::new(BuildIdentity::new(Some("com.cmuxterm.app.nightly"), None), None, &env);
    let rc = Install::new(BuildIdentity::new(Some("com.cmuxterm.app.rc"), None), None, &env);
    let dry = plan::plan(&nightly, &rc, &[]);
    let settings = dry.items.iter().find(|item| item.category == Category::Settings).unwrap();
    assert_eq!(settings.action, Action::Shared);
    assert!(!dry.has_changes(true));
}

#[test]
fn stamps_are_utc_dates() {
    assert_eq!(stamp(0), "19700101-000000");
    assert_eq!(stamp(1_797_379_200_000), "20261216-000000");
}
