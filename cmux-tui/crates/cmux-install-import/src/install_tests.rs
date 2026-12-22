use std::path::Path;

use cmux_agent_pane_policy::build_identity::BuildIdentity;

use super::*;

fn env(home: &Path) -> Env {
    Env { user_home: home.to_path_buf(), app_folders: vec![home.join("Applications")] }
}

#[test]
fn shipped_builds_share_the_config_folder_and_dev_builds_keep_their_own() {
    let home = Path::new("/Users/me");
    let env = env(home);
    let nightly = Places::of(&BuildIdentity::new(Some("com.cmuxterm.app.nightly"), None), &env);
    let next = Places::of(&BuildIdentity::new(Some(NEXT_BUNDLE_ID), None), &env);
    let dev = Places::of(&BuildIdentity::new(Some("com.cmuxterm.app.debug.my.tag"), None), &env);
    assert_eq!(nightly.config_dir, home.join(".config").join(cmux_config::location::NEXT_DIR));
    assert_eq!(next.config_dir, nightly.config_dir);
    assert_eq!(
        dev.config_dir,
        home.join(
            "Library/Application Support/cmux-next/builds/com.cmuxterm.app.debug.my.tag/config"
        )
    );
    assert_eq!(nightly.chief_home, home.join(".cmux/chief/default"));
    assert_eq!(next.chief_home, home.join(".cmux/chief").join(NEXT_BUNDLE_ID));
    assert_eq!(dev.acpmux_home, home.join(".acpmux/builds/com.cmuxterm.app.debug.my.tag"));
    assert_eq!(
        nightly.launch_snapshot.as_deref(),
        Some(
            home.join(format!(
                "Library/Application Support/cmux-next/tags/nightly/tui/{}/launch-snapshot.json",
                session_storage_component("cmux-app-nightly")
            ))
            .as_path()
        )
    );
}

#[test]
fn session_folder_names_match_the_daemon() {
    // The real NIGHTLY folder on a Mac: `cmux-app-nightly-1d6bc9a9bb32a162`.
    assert_eq!(session_storage_component("cmux-app-nightly"), "cmux-app-nightly-1d6bc9a9bb32a162");
}

#[test]
fn detect_lists_a_dev_build_whose_app_is_gone_and_marks_this_build() {
    let dir = tempfile::tempdir().unwrap();
    let env = env(dir.path());
    let key = "com.cmuxterm.app.debug.old.tag";
    let config = env.next_support().join("builds").join(key).join("config");
    std::fs::create_dir_all(config.join("themes")).unwrap();
    std::fs::write(config.join("cmux-next.json"), "{}").unwrap();
    std::fs::write(config.join("themes/Night.json"), "{}").unwrap();
    let this = BuildIdentity::new(Some("com.cmuxterm.app.debug.new.tag"), None);
    let found = detect(&env, Some(&this));
    let old = found.iter().find(|install| install.key == key).expect("the old DEV build");
    assert!(old.has.contains(&Category::Settings) && old.has.contains(&Category::Themes));
    assert!(!old.this);
    assert!(found.iter().any(|install| install.this && install.key == this.key()));
    assert!(old.matches("old-tag") && old.matches(key) && !old.matches("nightly"));
}

#[test]
fn a_shipped_build_sharing_this_builds_config_is_no_settings_source() {
    let home = tempfile::tempdir().unwrap();
    let env = env(home.path());
    let config = home.path().join(".config").join(cmux_config::location::NEXT_DIR);
    std::fs::create_dir_all(&config).unwrap();
    std::fs::write(config.join(cmux_config::location::NEXT_FILE_NAME), "{}").unwrap();
    // NEXT keeps its own Chief home: that stays a source; its settings are release's own file.
    let next_chief = home.path().join(".cmux/chief").join(NEXT_BUNDLE_ID).join("optchat");
    std::fs::create_dir_all(&next_chief).unwrap();
    std::fs::write(next_chief.join("person.md"), "me").unwrap();
    let release = BuildIdentity::new(Some(release_bundle_id()), None);
    let found = detect(&env, Some(&release));
    let next =
        found.iter().find(|install| install.bundle_id.as_deref() == Some(NEXT_BUNDLE_ID)).unwrap();
    assert_eq!(next.has, vec![Category::ChiefProfile]);
    assert!(!found.iter().any(|install| install.bundle_id.as_deref() == Some(NIGHTLY_BUNDLE_ID)));
    let this = found.iter().find(|install| install.this).unwrap();
    assert!(this.has.contains(&Category::Settings));
}
