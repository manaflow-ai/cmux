use super::*;

fn names() -> Vec<String> {
    SHARED.iter().map(|s| (*s).to_owned()).collect()
}

fn sh(dir: &Path, line: &str) {
    let ok = Command::new("sh").arg("-c").arg(line).current_dir(dir).status().unwrap().success();
    assert!(ok, "{line}");
}

#[test]
fn shared_folders_are_found_once_and_never_inside_another_or_a_nested_repository() {
    let top = tempfile::tempdir().unwrap();
    let t = top.path();
    for dir in [
        "node_modules/a/node_modules",
        "packages/web/node_modules",
        "target/debug",
        ".hidden/node_modules",
        "vendor/other/.git",
        "vendor/other/node_modules",
        "a/b/c/node_modules",
    ] {
        std::fs::create_dir_all(t.join(dir)).unwrap();
    }
    std::fs::write(t.join(".venv"), "a file, not a folder").unwrap();
    let found = candidates(t, &names());
    assert_eq!(
        found,
        ["node_modules", "packages/web/node_modules", "target"].map(PathBuf::from).to_vec()
    );
}

#[test]
fn only_ignored_folders_are_shared_and_a_disk_without_clones_says_so() {
    let top = tempfile::tempdir().unwrap();
    let source = top.path().join("repo");
    let root = top.path().join("wt");
    std::fs::create_dir_all(source.join("node_modules/pkg")).unwrap();
    std::fs::create_dir_all(source.join("target")).unwrap();
    std::fs::create_dir_all(&root).unwrap();
    std::fs::write(source.join("node_modules/pkg/index.js"), "x").unwrap();
    std::fs::write(source.join("target/tracked.txt"), "t").unwrap();
    // node_modules is ignored; target is tracked here, so the checkout already has it.
    sh(&source, "git init -q . && echo node_modules > .gitignore && git add -A . 2>/dev/null");
    match share(&source, &root, &names()) {
        Ok(shared) => {
            assert_eq!(shared, [Shared { path: "node_modules".into(), ok: true }]);
            assert_eq!(std::fs::read(root.join("node_modules/pkg/index.js")).unwrap(), b"x");
            // A snapshot: a write in the worktree leaves the source as it was.
            std::fs::write(root.join("node_modules/pkg/index.js"), "y").unwrap();
            assert_eq!(std::fs::read(source.join("node_modules/pkg/index.js")).unwrap(), b"x");
            assert!(!root.join("target").exists());
        }
        // A temp folder on a disk with no copy-on-write (ext4, tmpfs): nothing copied, said so.
        Err(why) => {
            assert!(why.contains("cannot share files"), "{why}");
            assert!(!root.join("node_modules").exists());
        }
    }
    // Sharing again finds the folder there and does nothing.
    std::fs::create_dir_all(root.join("node_modules")).unwrap();
    assert_eq!(share(&source, &root, &names()), Ok(Vec::new()));
}
