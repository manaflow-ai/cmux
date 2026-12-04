//! What a projection server holds for each file it serves, for its whole life, and its peak
//! while it lists them (cmux#74045). Every projected chat runs its own server: at a 3.6 million
//! file folder each held 2.2 GB for as long as it served (about 620 bytes a file: an absolute and a
//! relative path beside the manifest's own name) and peaked at 5 GB listing it, seven of them 13.5
//! GB on one Mac. The probe lists a folder of [`FILES`] files in a fresh copy of the test binary
//! and counts every thread's heap ([`crate::heap_profile::test_heap`]): no other test allocates meanwhile.

use super::*;

const PROBE_ENV: &str = "CMUX_TEST_PROJECTION_HEAP_PROBE";
const PROBE_LINE: &str = "projection heap: ";
/// Files in the probe's folder: 100 folders of 200, at paths as long as a web app's.
const FILES: usize = 20_000;
/// The most heap bytes a served file may keep, the manifest's entry included (its name is 30
/// bytes): the entry, its name and the file's [`Served`]. 505 before cmux#74045, 175 after.
const HELD_PER_FILE: isize = 250;
/// The most heap bytes a listing may hold at once, per file, from the walk to the encoded
/// manifest. 911 before cmux#74045, 397 after.
const PEAK_PER_FILE: isize = 600;

fn folder() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    for folder in 0..FILES / 200 {
        let at = dir
            .path()
            .join(format!("packages/module_{:03}/src/components/feature_{folder:03}", folder / 10));
        std::fs::create_dir_all(&at).unwrap();
        for file in 0..200 {
            std::fs::write(at.join(format!("component_file_number_{file:04}.tsx")), "x").unwrap();
        }
    }
    dir
}

/// Run only as the child of `a_served_file_keeps_no_path_and_its_listing_peaks_low`.
#[test]
fn heap_probe() {
    if std::env::var_os(PROBE_ENV).is_none() {
        return;
    }
    let dir = folder();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    crate::heap_profile::test_heap::process_start();
    let listed = list(&root).unwrap();
    let (held, listing_peak) = crate::heap_profile::test_heap::process_now();
    let encoded = listed.manifest.encode().unwrap();
    let (_, peak) = crate::heap_profile::test_heap::process_now();
    drop(encoded);
    let served = listed.served.iter().flatten().count();
    assert_eq!(served, FILES, "every file is served");
    println!("{PROBE_LINE}{held} {peak} {listing_peak} {}", listed.manifest.len());
}

#[test]
fn a_served_file_keeps_no_path_and_its_listing_peaks_low() {
    let probed = crate::heap_profile::test_heap::probe(
        &format!("{}::heap_probe", module_path!()),
        PROBE_ENV,
        PROBE_LINE,
    );
    let [held, peak, ..] = probed[..] else { panic!("no counts in {probed:?}") };
    let files = FILES as isize;
    eprintln!(
        "projection heap: {} bytes held a file, {} at the peak ({probed:?})",
        held / files,
        peak / files
    );
    assert!(
        held <= HELD_PER_FILE * files,
        "the listing of {FILES} files holds {held} bytes, {} a file (at most {HELD_PER_FILE}): \
         a served file keeps no path of its own, the manifest names it",
        held / files
    );
    assert!(
        peak <= PEAK_PER_FILE * files,
        "listing {FILES} files peaked at {peak} bytes, {} a file (at most {PEAK_PER_FILE})",
        peak / files
    );
}

/// Every plain file is served from its manifest path: a file kept with a path of its own (or a
/// bigger [`Served`]) is what made a big folder's server hold gigabytes.
#[test]
fn a_listed_file_is_served_from_its_manifest_path() {
    assert!(std::mem::size_of::<Option<Served>>() <= 64, "{}", std::mem::size_of::<Served>());
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(dir.path().join("src")).unwrap();
    std::fs::write(dir.path().join("src/main.rs"), "fn main() {}\n").unwrap();
    std::fs::write(dir.path().join("README.md"), "hi\n").unwrap();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let listed = list(&root).unwrap();
    let mut served = 0;
    for (entry, file) in listed.served.iter().enumerate() {
        let Some(file) = file else { continue };
        served += 1;
        let place = file.place.lock().unwrap().clone();
        assert!(matches!(place, Place::Here(Some(_))), "{}", listed.manifest.path_of(entry as u32));
        let entry = u32::try_from(entry).unwrap();
        let part = listed.read(entry, 0, 1024);
        let expected = std::fs::read(root.join(listed.manifest.path_of(entry))).unwrap();
        assert_eq!(part.bytes, expected, "{}", listed.manifest.path_of(entry));
    }
    assert_eq!(served, 2);
}

/// A projection lists each file at its own path as [`Origin::Here`], with no path of its own; a
/// copy's listing keeps [`Origin::File`], which a push opens.
#[test]
fn a_projection_lists_its_files_without_their_paths_and_a_copy_with_them() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(dir.path().join("src/deep")).unwrap();
    std::fs::write(dir.path().join("src/deep/a.rs"), "a\n").unwrap();
    std::fs::write(dir.path().join("b.txt"), "b\n").unwrap();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let lean = local::listed_lean(&root).unwrap();
    assert_eq!(lean.files.len(), 2);
    assert!(lean.files.values().all(|file| matches!(file.source, Origin::Here)));
    let (copy, _) = local::listed(&root, local::Rules::Copy, None).unwrap();
    assert_eq!(copy.files.len(), 2);
    for (relative, file) in &copy.files {
        assert!(matches!(&file.source, Origin::File(path) if *path == root.join(relative)));
    }
}
