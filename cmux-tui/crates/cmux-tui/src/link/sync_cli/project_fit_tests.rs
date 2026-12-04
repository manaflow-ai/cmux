use std::path::{Path, PathBuf};

use cmux_projection::manifest::{Kind, Manifest};

use super::super::super::local::{self, Rules};
use super::super::{build, head};
use super::*;

fn write(root: &Path, relative: &str) {
    let path = root.join(relative);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, b"x\n").unwrap();
}

/// A plain folder: the root's own files, a harness folder, `big/` (40 files), and `deep/one/`
/// (6 files) inside `deep/` beside `deep/keep.txt`.
fn folder() -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    write(dir.path(), "README.md");
    write(dir.path(), ".claude/settings.json");
    for index in 0..40 {
        write(dir.path(), &format!("big/file-{index:02}.txt"));
    }
    write(dir.path(), "deep/keep.txt");
    for index in 0..6 {
        write(dir.path(), &format!("deep/one/file-{index}.txt"));
    }
    let path = std::fs::canonicalize(dir.path()).unwrap();
    (dir, path)
}

/// The estimated manifest bytes of `folder`'s whole listing, as [`fit`] counts them.
fn whole(folder: &Path) -> u64 {
    let (set, _) = local::listed(folder, Rules::Copy, None).unwrap();
    estimate(&set, &[])
}

#[test]
fn a_listing_under_the_budget_is_left_whole() {
    let (_dir, folder) = folder();
    let (mut set, _) = local::listed(&folder, Rules::Copy, None).unwrap();
    let files = set.files.len();
    let mut dirs = Vec::new();
    assert_eq!(fit(&folder, &mut set, &mut dirs, budget()).unwrap(), None);
    assert_eq!(set.files.len(), files);
    assert!(!set.files.contains_key(left_note::NAME));
}

#[test]
fn the_smallest_folder_that_is_enough_stays_on_the_mac_as_an_empty_folder() {
    let (_dir, folder) = folder();
    // A little over: `deep/one`'s six files are enough, and they are the fewest that are.
    let budget = whole(&folder) - 3 * (ENTRY_BYTES + 10);
    let (mut set, _) = local::listed(&folder, Rules::Copy, None).unwrap();
    let mut dirs = Vec::new();
    let left = fit(&folder, &mut set, &mut dirs, budget).unwrap().unwrap();
    assert_eq!(left.folders, vec![("deep/one".to_owned(), 6)]);
    assert!(left.after <= budget, "{left:?}");
    assert!(set.files.keys().all(|path| !path.starts_with("deep/one/")));
    for kept in ["README.md", ".claude/settings.json", "deep/keep.txt", "big/file-00.txt"] {
        assert!(set.files.contains_key(kept), "{kept}");
    }
    assert_eq!(dirs, vec!["deep/one".to_owned()]);
    let note = match &set.files[left_note::NAME].source {
        Origin::Bytes(bytes) => String::from_utf8(bytes.clone()).unwrap(),
        _ => panic!("the note is made here"),
    };
    assert!(note.contains("- `deep/one/`: 6 files and links"), "{note}");
    assert!(note.contains("not missing"), "{note}");
}

#[test]
fn far_over_the_budget_the_largest_folders_go_until_it_fits() {
    let (_dir, folder) = folder();
    // Only the root's own files, the harness folder, `deep/keep.txt` and the empty folders fit:
    // `big/` alone (40 `file-NN.txt`) is not enough, so it goes first, then `deep/one/`.
    let budget = whole(&folder) - 40 * (ENTRY_BYTES + 11) - 6 * (ENTRY_BYTES + 10);
    let (mut set, _) = local::listed(&folder, Rules::Copy, None).unwrap();
    let mut dirs = Vec::new();
    let left = fit(&folder, &mut set, &mut dirs, budget).unwrap().unwrap();
    assert!(left.after <= budget, "{left:?}");
    assert_eq!(left.folders, vec![("big".to_owned(), 40), ("deep/one".to_owned(), 6)]);
    assert!(set.files.contains_key("deep/keep.txt"));
    assert!(set.files.contains_key("README.md"));
    assert!(set.files.contains_key(".claude/settings.json"));
}

#[test]
fn a_harness_folder_never_stays_on_the_mac() {
    let dir = tempfile::tempdir().unwrap();
    for index in 0..30 {
        write(dir.path(), &format!(".claude/skills/file-{index:02}.md"));
    }
    write(dir.path(), "README.md");
    let folder = std::fs::canonicalize(dir.path()).unwrap();
    let (mut set, _) = local::listed(&folder, Rules::Copy, None).unwrap();
    let mut dirs = Vec::new();
    let error = fit(&folder, &mut set, &mut dirs, 100).unwrap_err();
    assert!(error.to_string().contains("a Cloud machine takes"), "{error:#}");
    assert!(set.files.contains_key(".claude/skills/file-00.md"));
}

/// The machine refuses an extend that drops an entry the head mounted
/// (`projection.extend_not_superset`): a fitted listing still holds every one, as the same kind.
#[test]
fn a_fitted_whole_listing_still_holds_the_head() {
    let (_dir, folder) = folder();
    let head = head::list_head(&folder).unwrap();
    let head_manifest = Manifest::decode(&head.snapshot.read_all().unwrap()).unwrap();
    let budget = whole(&folder) - 40 * (ENTRY_BYTES + 11);
    let full = build::build_with_budget(&folder, false, &head.dirs, None, false, budget).unwrap();
    let full_manifest = Manifest::decode(&full.snapshot.read_all().unwrap()).unwrap();
    for index in 1..u32::try_from(head_manifest.len()).unwrap() {
        let path = head_manifest.path_of(index);
        let kind = head_manifest.entry(index).unwrap().kind;
        let found = full_manifest.resolve(&path).and_then(|at| full_manifest.entry(at));
        assert_eq!(found.map(|entry| entry.kind), Some(kind), "{path}");
    }
    let big = full_manifest.resolve("big").unwrap();
    assert_eq!(full_manifest.entry(big).unwrap().kind, Kind::Dir);
    assert_eq!(full_manifest.children(big).1.len(), 0);
    assert!(full_manifest.resolve(left_note::NAME).is_some());
    // Also verify streaming fit produces the exact same left-on-Mac note as in-memory `fit`.
    let (mut set, _) = local::listed(&folder, Rules::Copy, None).unwrap();
    let mut dirs = head.dirs.clone();
    let in_mem = fit(&folder, &mut set, &mut dirs, budget).unwrap().unwrap();
    let note_idx = full_manifest.resolve(left_note::NAME).unwrap();
    let streamed_note = cmux_projection::link::Source::whole(&full.catalog, note_idx);
    assert_eq!(streamed_note, cmux_projection::wire::Part::ok(note(&folder, &in_mem).into_bytes()));
}
