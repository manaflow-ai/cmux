//! Parity regression tests for Wave 172 hot-path optimizations in cmux-tui-link-sync.

use std::collections::{BTreeMap, BTreeSet};

use super::pull::{is_tree_path, pushed_folders};
use super::skips::{CREDENTIAL_FOLDERS, home_credential_folder, within};
use super::{Manifest, Pushed};

fn ref_pushed_folders(manifest: &Manifest) -> BTreeSet<String> {
    manifest
        .files
        .keys()
        .filter(|path| is_tree_path(path))
        .flat_map(|path| {
            let parts: Vec<&str> = path.split('/').collect();
            (1..parts.len()).map(move |end| parts[..end].join("/"))
        })
        .collect()
}

fn ref_home_credential_folder(folder: &str, home: &str) -> Option<&'static str> {
    CREDENTIAL_FOLDERS.iter().copied().find(|relative| {
        let secret = format!("{}/{relative}", home.trim_end_matches('/'));
        within(&secret, folder) || within(folder, &secret)
    })
}

fn dummy_pushed() -> Pushed {
    Pushed { sha256: "0".repeat(64), permissions: 0o644, revision: String::new() }
}

#[test]
fn pushed_folders_matches_reference() {
    let mut files = BTreeMap::new();
    for path in [
        "README.md",
        "src/lib.rs",
        "src/a/b/c/file1.rs",
        "src/a/b/c/file2.rs",
        "src/a/b/d/file3.rs",
        "crates/foo/bar/baz/qux.toml",
        "a//b",
        ".cmux-sync.json",
        "dir_a/x",
        "dir_a/sub/y",
        "dir_a/sub/z",
    ] {
        files.insert(path.to_owned(), dummy_pushed());
    }
    let manifest = Manifest {
        version: 1,
        files,
        git: None,
        links: BTreeMap::new(),
        projected: false,
        repos: BTreeMap::new(),
    };
    assert_eq!(pushed_folders(&manifest), ref_pushed_folders(&manifest));
    let empty = Manifest {
        version: 1,
        files: BTreeMap::new(),
        git: None,
        links: BTreeMap::new(),
        projected: false,
        repos: BTreeMap::new(),
    };
    assert!(pushed_folders(&empty).is_empty());
}

#[test]
fn home_credential_folder_matches_reference() {
    let homes = ["/Users/alice", "/Users/alice/", "/", "", "/Users/üser"];
    let folders = [
        "/",
        "/Users",
        "/Users/alice",
        "/Users/alice/",
        "/Users/alice/projects/cmux",
        "/Users/alice/.ssh",
        "/Users/Alice/.SSH",
        "/Users/alice/.ssh/keys",
        "/Users/alice/.aws/sso",
        "/Users/alice/.config",
        "/Users/alice/.config/gcloud/logs",
        "/Users/alice/.ssh2/not-secret",
        "/tmp/work",
        "/.ssh",
        "//.ssh",
        "/Users/üser/.ssh",
        "/Users/üser/projects",
    ];
    for home in homes {
        for folder in folders {
            assert_eq!(
                home_credential_folder(folder, home),
                ref_home_credential_folder(folder, home),
                "mismatch for folder={folder:?} home={home:?}"
            );
        }
    }
}
