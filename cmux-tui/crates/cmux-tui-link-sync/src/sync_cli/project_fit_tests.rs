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
    let mut dirs = head.dirs;
    let in_mem = fit(&folder, &mut set, &mut dirs, budget).unwrap().unwrap();
    let note_idx = full_manifest.resolve(left_note::NAME).unwrap();
    let streamed_note = cmux_projection::link::Source::whole(&full.catalog, note_idx);
    assert_eq!(streamed_note, cmux_projection::wire::Part::ok(note(&folder, &in_mem).into_bytes()));
}

/// The next whole listing of a folder walks none of the folders the last one left on this Mac: a
/// file added to `big/` after the first listing is not in the second, which still lists `big/`
/// empty and names it in the note.
#[test]
fn the_next_listing_does_not_walk_what_the_last_one_left_on_the_mac() {
    let (_dir, folder) = folder();
    let store_dir = tempfile::tempdir().unwrap();
    let store = super::super::fit_hint::Store::at(store_dir.path());
    let head = head::list_head(&folder).unwrap();
    let budget = whole(&folder) - 40 * (ENTRY_BYTES + 11);
    let first =
        build::build_hinted(&folder, false, &head.dirs, None, false, budget, Some(&store)).unwrap();
    let first_manifest = Manifest::decode(&first.snapshot.read_all().unwrap()).unwrap();
    let big = first_manifest.resolve("big").unwrap();
    assert_eq!(first_manifest.children(big).1.len(), 0);
    let hinted = store.load(&folder, budget);
    assert_eq!(hinted.iter().map(|left| left.path.as_str()).collect::<Vec<_>>(), vec!["big"]);
    assert_eq!(hinted[0].entries, 40);
    assert!(hinted[0].bytes >= 40 * (ENTRY_BYTES + 11), "{hinted:?}");

    write(&folder, "big/new-file.txt");
    let second =
        build::build_hinted(&folder, false, &head.dirs, None, false, budget, Some(&store)).unwrap();
    let second_manifest = Manifest::decode(&second.snapshot.read_all().unwrap()).unwrap();
    let big = second_manifest.resolve("big").unwrap();
    assert_eq!(second_manifest.entry(big).unwrap().kind, Kind::Dir);
    assert_eq!(second_manifest.children(big).1.len(), 0);
    assert!(second_manifest.resolve("deep/one/file-0.txt").is_some());
    let note_idx = second_manifest.resolve(left_note::NAME).unwrap();
    let note = cmux_projection::link::Source::whole(&second.catalog, note_idx);
    let text = String::from_utf8(note.bytes).unwrap();
    assert!(text.contains("- `big/`: 40 files and links"), "{text}");
    assert_eq!(second.entries, first.entries);
    // The hint stays for the listing after.
    assert_eq!(store.load(&folder, budget), hinted);

    // With hints off, the walk reads `big/` again and leaves it, new file and all.
    let unhinted =
        build::build_with_budget(&folder, false, &head.dirs, None, false, budget).unwrap();
    let manifest = Manifest::decode(&unhinted.snapshot.read_all().unwrap()).unwrap();
    let note_idx = manifest.resolve(left_note::NAME).unwrap();
    let note = cmux_projection::link::Source::whole(&unhinted.catalog, note_idx);
    let text = String::from_utf8(note.bytes).unwrap();
    assert!(text.contains("- `big/`: 41 files and links"), "{text}");
}

/// A listing still past the budget with its hinted folders left leaves more, and remembers both.
#[test]
fn a_listing_past_the_budget_with_its_hint_leaves_more_and_remembers_both() {
    let (_dir, folder) = folder();
    let store_dir = tempfile::tempdir().unwrap();
    let store = super::super::fit_hint::Store::at(store_dir.path());
    let head = head::list_head(&folder).unwrap();
    let budget = whole(&folder) - 40 * (ENTRY_BYTES + 11) - 6 * (ENTRY_BYTES + 10);
    let only_deep = super::super::fit_hint::Folder {
        path: "deep/one".to_owned(),
        entries: 6,
        bytes: 6 * (ENTRY_BYTES + 10),
    };
    store.save(&folder, budget, &[only_deep]);
    let built =
        build::build_hinted(&folder, false, &head.dirs, None, false, budget, Some(&store)).unwrap();
    let manifest = Manifest::decode(&built.snapshot.read_all().unwrap()).unwrap();
    for empty in ["big", "deep/one"] {
        let at = manifest.resolve(empty).unwrap();
        assert_eq!(manifest.children(at).1.len(), 0, "{empty}");
    }
    assert!(manifest.resolve("deep/keep.txt").is_some());
    let note_idx = manifest.resolve(left_note::NAME).unwrap();
    let note = cmux_projection::link::Source::whole(&built.catalog, note_idx);
    let text = String::from_utf8(note.bytes).unwrap();
    assert!(text.contains("- `big/`: 40 files and links"), "{text}");
    assert!(text.contains("- `deep/one/`: 6 files and links"), "{text}");
    let mut left: Vec<String> =
        store.load(&folder, budget).into_iter().map(|left| left.path).collect();
    left.sort();
    assert_eq!(left, vec!["big".to_owned(), "deep/one".to_owned()]);
}

/// A hint whose folders would all fit now is forgotten, so the next listing walks them again.
#[test]
fn a_hint_whose_folders_would_fit_is_forgotten() {
    let (_dir, folder) = folder();
    let store_dir = tempfile::tempdir().unwrap();
    let store = super::super::fit_hint::Store::at(store_dir.path());
    let head = head::list_head(&folder).unwrap();
    let budget = whole(&folder);
    let small = super::super::fit_hint::Folder { path: "big".to_owned(), entries: 40, bytes: 5 };
    store.save(&folder, budget, &[small]);
    // `big/` lists empty this once, unwalked; the whole listing would fit, so the hint goes.
    let second =
        build::build_hinted(&folder, false, &head.dirs, None, false, budget, Some(&store)).unwrap();
    let manifest = Manifest::decode(&second.snapshot.read_all().unwrap()).unwrap();
    assert!(manifest.resolve("big/file-00.txt").is_none());
    assert!(store.load(&folder, budget).is_empty());
    let third =
        build::build_hinted(&folder, false, &head.dirs, None, false, budget, Some(&store)).unwrap();
    let manifest = Manifest::decode(&third.snapshot.read_all().unwrap()).unwrap();
    assert!(manifest.resolve("big/file-00.txt").is_some());
    assert!(manifest.resolve(left_note::NAME).is_none());
}

#[test]
fn select_left_from_tape_handles_sibling_prefixes_nested_picks_and_ties() {
    use super::select_left_from_tape;
    use std::io::Write as _;

    fn write_rec(f: &mut std::fs::File, path: &str, bytes: u64, leaves: u64) {
        f.write_all(&(path.len() as u32).to_le_bytes()).unwrap();
        f.write_all(&bytes.to_le_bytes()).unwrap();
        f.write_all(&leaves.to_le_bytes()).unwrap();
        f.write_all(path.as_bytes()).unwrap();
    }

    let mut tape = tempfile::tempfile().unwrap();
    write_rec(&mut tape, ".git/objects", 900_000, 900);
    // Duplicate path: later record wins.
    write_rec(&mut tape, "pkg/sub", 5_000, 5);
    write_rec(&mut tape, "pkg/sub", 20_000, 20);
    write_rec(&mut tape, "pkg/sub/leaf", 10_000, 10);
    write_rec(&mut tape, "pkg", 50_000, 50);
    // Siblings with ASCII bytes `< '/'` (`-`, `.`) and `> '/'` (`0`) must not be pruned with `pkg/`.
    write_rec(&mut tape, "pkg-extra", 20_000, 20);
    write_rec(&mut tape, "pkg.bak", 20_000, 20);
    write_rec(&mut tape, "pkg0", 15_000, 15);
    // Equal-length names with identical subtree_bytes produce identical saved bytes for tie-break.
    write_rec(&mut tape, "aaaa", 30_000, 30);
    write_rec(&mut tape, "bbbb", 30_000, 30);

    // Already under budget returns empty without picking any folder.
    let under = select_left_from_tape(Path::new("/tmp"), &mut tape, 50_000, 60_000).unwrap();
    assert!(under.folders.is_empty());
    assert_eq!(under.after, 50_000);

    // Single-pick tie between `aaaa` and `bbbb` (same saved bytes): lexicographically smaller `aaaa` wins.
    let single = select_left_from_tape(Path::new("/tmp"), &mut tape, 100_000, 75_000).unwrap();
    assert_eq!(single.folders, vec![("aaaa".to_owned(), 30)]);
    assert!(single.after <= 75_000);

    // Multi-pick needs `pkg` (49_952), then `aaaa` (29_951, tie-break over `bbbb`), then `pkg0` (14_951).
    let multi = select_left_from_tape(Path::new("/tmp"), &mut tape, 100_000, 10_000).unwrap();
    assert!(multi.after <= 10_000);
    assert!(multi.folders.iter().any(|(p, _)| p == "pkg"));
    assert!(multi.folders.iter().all(|(p, _)| !p.starts_with("pkg/")));
    assert!(multi.folders.iter().any(|(p, _)| p == "aaaa"));
    assert!(multi.folders.iter().any(|(p, _)| p == "pkg0"));

    // Picking `parent` prunes `parent/child` so an infeasible budget fails cleanly, while a
    // feasible budget with sibling `other` picks `parent` + `other` and excludes `parent/child`.
    let mut nested = tempfile::tempfile().unwrap();
    write_rec(&mut nested, "parent/child", 40_000, 40);
    write_rec(&mut nested, "parent", 60_000, 60);
    assert!(select_left_from_tape(Path::new("/tmp"), &mut nested, 100_000, 10_000).is_err());

    write_rec(&mut nested, "other", 40_000, 40);
    let r = select_left_from_tape(Path::new("/tmp"), &mut nested, 100_000, 10_000).unwrap();
    assert_eq!(r.folders, vec![("parent".to_owned(), 60), ("other".to_owned(), 40)]);
    assert!(r.saved.contains_key("parent"));
    assert!(r.saved.contains_key("other"));
    assert!(!r.saved.contains_key("parent/child"));
}
