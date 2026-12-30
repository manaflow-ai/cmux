//! The helper grant table on disk: it survives a reload, and a file that may
//! not be trusted gives an empty table.

use super::*;

fn state_dir(name: &str) -> PathBuf {
    let mut suffix = [0u8; 6];
    getrandom::fill(&mut suffix).unwrap();
    let suffix: String = suffix.iter().map(|byte| format!("{byte:02x}")).collect();
    let dir = std::env::temp_dir()
        .join(format!("cmux-helper-grants-{name}-{}-{suffix}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn grant(access: HelperAccess, name: Option<&str>) -> HelperGrant {
    HelperGrant { access, name: name.map(str::to_string) }
}

fn file(dir: &Path) -> PathBuf {
    dir.join(KEY_DIRECTORY).join(GRANTS_FILE)
}

#[test]
fn the_table_survives_a_reload() {
    let dir = state_dir("reload");
    let grants = HelperGrants::load(Some(&dir));
    assert_eq!(grants.get("hk-a"), None, "a key with no entry has no access");
    grants.set("hk-a", Some(grant(HelperAccess::Control, Some("Notes")))).unwrap();
    grants.set("hk-b", Some(grant(HelperAccess::See, None))).unwrap();
    grants.set("hk-c", Some(grant(HelperAccess::See, None))).unwrap();
    grants.set("hk-c", None).unwrap();

    let reloaded = HelperGrants::load(Some(&dir));
    assert_eq!(reloaded.get("hk-a"), Some(grant(HelperAccess::Control, Some("Notes"))));
    assert_eq!(reloaded.get("hk-b"), Some(grant(HelperAccess::See, None)));
    assert_eq!(reloaded.get("hk-c"), None, "a removed helper came back");

    // Lowered, then reloaded: the lower level.
    reloaded.set("hk-a", Some(grant(HelperAccess::See, Some("Notes")))).unwrap();
    let again = HelperGrants::load(Some(&dir));
    assert_eq!(again.get("hk-a").map(|grant| grant.access), Some(HelperAccess::See));
    let _ = std::fs::remove_dir_all(dir);
}

#[cfg(unix)]
#[test]
fn the_file_is_private() {
    use std::os::unix::fs::PermissionsExt;
    let dir = state_dir("private");
    let grants = HelperGrants::load(Some(&dir));
    grants.set("hk-a", Some(grant(HelperAccess::See, None))).unwrap();
    let mode = |path: &Path| std::fs::metadata(path).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(&file(&dir)), 0o600);
    assert_eq!(mode(&dir.join(KEY_DIRECTORY)), 0o700);
    let _ = std::fs::remove_dir_all(dir);
}

#[cfg(unix)]
#[test]
fn a_file_that_may_not_be_trusted_gives_an_empty_table() {
    use std::os::unix::fs::PermissionsExt;
    let dir = state_dir("untrusted");
    let grants = HelperGrants::load(Some(&dir));
    grants.set("hk-a", Some(grant(HelperAccess::Control, None))).unwrap();
    let path = file(&dir);
    let saved = std::fs::read(&path).unwrap();

    // Readable by others: someone else may have written it.
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert_eq!(HelperGrants::load(Some(&dir)).get("hk-a"), None);
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    assert!(HelperGrants::load(Some(&dir)).get("hk-a").is_some(), "the trusted file reads");

    // A link in its place.
    let elsewhere = dir.join("planted.json");
    std::fs::write(&elsewhere, &saved).unwrap();
    std::fs::set_permissions(&elsewhere, std::fs::Permissions::from_mode(0o600)).unwrap();
    std::fs::remove_file(&path).unwrap();
    std::os::unix::fs::symlink(&elsewhere, &path).unwrap();
    assert_eq!(HelperGrants::load(Some(&dir)).get("hk-a"), None);
    std::fs::remove_file(&path).unwrap();

    // Not the table's JSON, a level this build does not know, a bad key.
    let write = |text: &str| {
        std::fs::write(&path, text).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    };
    write("not json");
    assert_eq!(HelperGrants::load(Some(&dir)).get("hk-a"), None);
    write(r#"{"v":2,"helpers":{"hk-a":{"access":"control"}}}"#);
    assert_eq!(HelperGrants::load(Some(&dir)).get("hk-a"), None);
    write(
        r#"{"v":1,"helpers":{"hk-a":{"access":"everything"},"bad key":{"access":"see"},"hk-b":{"access":"see"}}}"#,
    );
    let table = HelperGrants::load(Some(&dir));
    assert_eq!(table.get("hk-a"), None, "an unknown level is no access");
    assert_eq!(table.get("bad key"), None);
    assert_eq!(table.get("hk-b").map(|grant| grant.access), Some(HelperAccess::See));
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn a_failed_save_never_widens_and_still_narrows() {
    let dir = state_dir("unsaved");
    let grants = HelperGrants::load(Some(&dir));
    grants.set("hk-a", Some(grant(HelperAccess::Control, None))).unwrap();
    grants.set("hk-b", Some(grant(HelperAccess::See, None))).unwrap();
    // A folder with something in it where the file goes: no save replaces it.
    let path = file(&dir);
    std::fs::remove_file(&path).unwrap();
    std::fs::create_dir_all(path.join("in the way")).unwrap();

    assert!(grants.set("hk-b", Some(grant(HelperAccess::Control, None))).is_err());
    assert_eq!(grants.get("hk-b").map(|grant| grant.access), Some(HelperAccess::See));
    assert!(grants.set("hk-new", Some(grant(HelperAccess::See, None))).is_err());
    assert_eq!(grants.get("hk-new"), None);
    assert!(grants.set("hk-a", Some(grant(HelperAccess::See, None))).is_err());
    assert_eq!(grants.get("hk-a").map(|grant| grant.access), Some(HelperAccess::See));
    assert!(grants.set("hk-a", None).is_err());
    assert_eq!(grants.get("hk-a"), None, "a removal holds for this run");
    // And a table that is not a plain file gives nobody access at the next start.
    assert_eq!(HelperGrants::load(Some(&dir)).get("hk-b"), None);
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn an_in_memory_session_keeps_the_table_in_memory() {
    let grants = HelperGrants::load(None);
    grants.set("hk-a", Some(grant(HelperAccess::See, None))).unwrap();
    assert_eq!(grants.get("hk-a").map(|grant| grant.access), Some(HelperAccess::See));
    grants.set("hk-a", None).unwrap();
    assert_eq!(grants.get("hk-a"), None);
}

#[test]
fn a_display_name_is_cleaned_and_bounded() {
    assert_eq!(clean_helper_name("  Notes\u{1b}[31m\n "), Some("Notes[31m".to_string()));
    assert_eq!(clean_helper_name("\n\t "), None);
    let long = "n".repeat(500);
    assert_eq!(clean_helper_name(&long).map(|name| name.chars().count()), Some(80));
}

#[test]
fn levels_order_least_to_most() {
    assert!(None < Some(HelperAccess::See) && HelperAccess::See < HelperAccess::Control);
    for access in [HelperAccess::See, HelperAccess::Control] {
        assert_eq!(HelperAccess::from_wire(access.wire()), Some(access));
    }
    assert_eq!(HelperAccess::from_wire("none"), None);
}
