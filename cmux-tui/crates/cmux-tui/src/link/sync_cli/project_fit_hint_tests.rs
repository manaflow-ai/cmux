use super::*;

fn folder_with(dirs: &[&str]) -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    for name in dirs {
        std::fs::create_dir_all(dir.path().join(name)).unwrap();
    }
    let path = std::fs::canonicalize(dir.path()).unwrap();
    (dir, path)
}

fn left(path: &str) -> Folder {
    Folder { path: path.to_owned(), entries: 10, bytes: 100 }
}

#[test]
fn a_saved_hint_comes_back_for_the_same_folder_and_budget() {
    let (_dir, folder) = folder_with(&["one", "two/deep"]);
    let store_dir = tempfile::tempdir().unwrap();
    let store = Store::at(store_dir.path());
    store.save(&folder, 1_000, &[left("one"), left("two/deep")]);
    assert_eq!(store.load(&folder, 1_000), vec![left("one"), left("two/deep")]);
    // Another budget (a machine that decodes more) lists the folder whole.
    assert!(store.load(&folder, 2_000).is_empty());
}

#[test]
fn a_hint_never_names_a_folder_gone_a_link_or_a_heads() {
    let (_dir, folder) = folder_with(&["kept", ".claude/skills", "elsewhere"]);
    std::os::unix::fs::symlink(folder.join("elsewhere"), folder.join("linked")).unwrap();
    let store_dir = tempfile::tempdir().unwrap();
    let store = Store::at(store_dir.path());
    store.save(
        &folder,
        1_000,
        &[left("kept"), left("gone"), left("linked"), left(".claude/skills"), left("../up")],
    );
    assert_eq!(store.load(&folder, 1_000), vec![left("kept")]);
}

#[test]
fn saving_nothing_forgets_the_hint() {
    let (_dir, folder) = folder_with(&["one"]);
    let store_dir = tempfile::tempdir().unwrap();
    let store = Store::at(store_dir.path());
    store.save(&folder, 1_000, &[left("one")]);
    store.save(&folder, 1_000, &[]);
    assert!(store.load(&folder, 1_000).is_empty());
}

#[test]
fn another_folders_hint_is_not_used() {
    let (_dir, folder) = folder_with(&["one"]);
    let (_other_dir, other) = folder_with(&["one"]);
    let store_dir = tempfile::tempdir().unwrap();
    let store = Store::at(store_dir.path());
    store.save(&folder, 1_000, &[left("one")]);
    assert!(store.load(&other, 1_000).is_empty());
}
