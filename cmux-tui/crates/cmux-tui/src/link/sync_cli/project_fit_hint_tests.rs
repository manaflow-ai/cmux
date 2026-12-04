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
fn a_folder_that_fits_is_remembered_as_walked_with_nothing_left() {
    let (_dir, folder) = folder_with(&["one"]);
    let store_dir = tempfile::tempdir().unwrap();
    let store = Store::at(store_dir.path());
    store.save(&folder, 1_000, &[]);
    assert!(store.load(&folder, 1_000).is_empty());
    assert!(store.walked_within(&folder, 1_000, Duration::from_secs(60)));
    store.forget(&folder);
    assert!(!store.walked_within(&folder, 1_000, Duration::from_secs(60)));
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

#[test]
fn a_prewarm_walks_a_folder_once_then_finds_it_fresh() {
    let (_dir, folder) = folder_with(&[]);
    for index in 0..30 {
        std::fs::create_dir_all(folder.join("big")).unwrap();
        std::fs::write(folder.join(format!("big/file-{index:02}.txt")), b"x\n").unwrap();
    }
    std::fs::write(folder.join("README.md"), b"x\n").unwrap();
    let store_dir = tempfile::tempdir().unwrap();
    let store = Store::at(store_dir.path());
    // A budget the folder is past: `big/` stays on the Mac.
    let budget = 400;
    let first = prewarm_with(&store, &folder, budget, Duration::from_secs(60)).unwrap();
    assert_eq!(first["warm"], "walked", "{first}");
    assert_eq!(first["left"], 1, "{first}");
    let second = prewarm_with(&store, &folder, budget, Duration::from_secs(60)).unwrap();
    assert_eq!(second["warm"], "fresh", "{second}");
    // A folder a machine takes whole is remembered as walked too, never walked on every keystroke.
    let roomy = prewarm_with(&store, &folder, u64::MAX / 2, Duration::from_secs(60)).unwrap();
    assert_eq!(roomy["warm"], "walked", "{roomy}");
    assert_eq!(roomy["left"], 0, "{roomy}");
    let again = prewarm_with(&store, &folder, u64::MAX / 2, Duration::from_secs(60)).unwrap();
    assert_eq!(again["warm"], "fresh", "{again}");
}

#[test]
fn a_prewarm_gives_way_to_a_walk_already_out() {
    let (_dir, folder) = folder_with(&["one"]);
    let store_dir = tempfile::tempdir().unwrap();
    let store = Store::at(store_dir.path());
    let held = store.walk_lock(&folder).unwrap();
    let answer = prewarm_with(&store, &folder, 400, Duration::from_secs(60)).unwrap();
    assert_eq!(answer["warm"], "busy", "{answer}");
    drop(held);
}

#[test]
fn the_home_folder_and_above_are_too_broad_to_prewarm() {
    let home = std::fs::canonicalize(std::env::var_os("HOME").unwrap()).unwrap();
    assert!(too_broad(&home));
    assert!(too_broad(Path::new("/")));
    assert!(!too_broad(&home.join("some-project-that-is-not-there")));
}
