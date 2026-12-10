//! A personal group a Chief subagent's workspace joins is made where `workspaces.newPlacement`
//! says a new workspace goes: last only under `bottom`, else first (`afterCurrent`, the default,
//! with no settings file either, and `top`). Before, the group was always made last, so the workspace the Chief
//! made landed at the very end of the sidebar.

use optchat_chief::workspaces::new_group_index;
use std::path::Path;

/// The settings file the Chief reads for home `home`: cmux-config's path (on macOS NEXT's own
/// `~/.config/cmux-next/cmux-next.json`, not the Classic `~/.config/cmux/` folder).
fn settings_path(home: &std::path::Path) -> std::path::PathBuf {
    cmux_config::location::config_path_from(|name| {
        (name == "HOME").then(|| home.as_os_str().to_owned())
    })
}

fn home_with(settings: Option<&str>) -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    if let Some(text) = settings {
        let file = settings_path(dir.path());
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(file, text).unwrap();
    }
    dir
}

#[test]
fn no_settings_file_puts_a_new_group_first() {
    let home = home_with(None);
    assert_eq!(new_group_index(home.path()), Some(0));
}

#[test]
fn a_settings_file_without_the_key_puts_a_new_group_first() {
    let home = home_with(Some(r#"{"workspaces": {"autoName": true}}"#));
    assert_eq!(new_group_index(home.path()), Some(0));
}

#[test]
fn top_puts_a_new_group_first() {
    let home = home_with(Some(r#"{"workspaces": {"newPlacement": "top"}}"#));
    assert_eq!(new_group_index(home.path()), Some(0));
}

#[test]
fn an_unknown_value_gets_the_default() {
    let home = home_with(Some(r#"{"workspaces": {"newPlacement": "sideways"}}"#));
    assert_eq!(new_group_index(home.path()), Some(0));
}

#[test]
fn bottom_keeps_the_daemon_place_last() {
    let home = home_with(Some(r#"{"workspaces": {"newPlacement": "bottom"}}"#));
    assert_eq!(new_group_index(home.path()), None);
}

#[test]
fn after_current_puts_a_new_group_first_never_last() {
    let home = home_with(Some(r#"{"workspaces": {"newPlacement": "afterCurrent"}}"#));
    assert_eq!(new_group_index(home.path()), Some(0));
}

#[test]
fn a_missing_home_reads_as_the_default() {
    assert_eq!(
        new_group_index(Path::new("/nonexistent/cmux-home-for-test")),
        Some(0)
    );
}
