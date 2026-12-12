use super::*;
use std::os::unix::fs::PermissionsExt as _;

fn shim_home() -> tempfile::TempDir {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join(SHIM_DIR);
    std::fs::create_dir_all(&dir).unwrap();
    let gh = dir.join("gh");
    std::fs::write(&gh, "#!/bin/sh\necho shim\n").unwrap();
    std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).unwrap();
    home
}

#[test]
fn the_gh_only_dir_goes_first_once_and_links_the_shim() {
    let home = shim_home();
    let old = OsString::from("/h/.local/bin:/opt/homebrew/bin:/usr/bin");
    let new = wanted_path(home.path(), Some(&old), None).expect("a new PATH");
    let gh_only = home.path().join(GH_ONLY_DIR);
    let entries: Vec<PathBuf> = std::env::split_paths(&new).collect();
    assert_eq!(entries[0], gh_only);
    assert_eq!(
        &entries[1..],
        [PathBuf::from("/h/.local/bin"), "/opt/homebrew/bin".into(), "/usr/bin".into()]
    );
    assert!(same_file(&gh_only.join("gh"), &home.path().join(SHIM_DIR).join("gh")));
    // Only gh is in it: the shim dir's other guards never move in front.
    assert_eq!(std::fs::read_dir(&gh_only).unwrap().count(), 1);
    // Already first: nothing to change.
    assert_eq!(wanted_path(home.path(), Some(&new), None), None);
}

#[test]
fn a_later_copy_of_the_gh_only_dir_moves_to_the_front() {
    let gh_only = Path::new("/h/.local/lib/gh-quota/gh-only");
    let got = path_with_gh_only(
        Some(OsStr::new("/h/.local/bin:/h/.local/lib/gh-quota/gh-only:/bin")),
        gh_only,
    )
    .unwrap();
    assert_eq!(got, OsString::from("/h/.local/lib/gh-quota/gh-only:/h/.local/bin:/bin"));
}

#[test]
fn no_shim_or_off_keeps_path() {
    let bare = tempfile::tempdir().unwrap();
    assert_eq!(wanted_path(bare.path(), Some(OsStr::new("/usr/bin")), None), None);
    assert!(!bare.path().join(GH_ONLY_DIR).exists());
    let home = shim_home();
    assert_eq!(wanted_path(home.path(), Some(OsStr::new("/usr/bin")), Some(OsStr::new("0"))), None);
}

#[test]
fn a_stale_link_is_replaced() {
    let home = shim_home();
    let gh_only = home.path().join(GH_ONLY_DIR);
    std::fs::create_dir_all(&gh_only).unwrap();
    std::os::unix::fs::symlink("/nonexistent/gh", gh_only.join("gh")).unwrap();
    assert!(ensure_link(&home.path().join(SHIM_DIR).join("gh"), &gh_only));
}
