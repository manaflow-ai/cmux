//! Consolidated integration test binary for `cmux-cas`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.

#[path = "../dedup.rs"]
mod dedup;
#[path = "../lazy.rs"]
mod lazy;
#[path = "../lockstep.rs"]
mod lockstep;
#[path = "../patch_fetch.rs"]
mod patch_fetch;
#[path = "../publish_fetch.rs"]
mod publish_fetch;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "dedup.rs",
        "lazy.rs",
        "lockstep.rs",
        "npm.rs",
        "patch_fetch.rs",
        "public.rs",
        "publish_fetch.rs",
        "round_trip.rs",
        "seed.rs",
    ]
    .into_iter()
    .collect();
    let tests_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests");
    let mut on_disk = std::collections::BTreeSet::new();
    for entry in std::fs::read_dir(&tests_dir).expect("read tests dir") {
        let path = entry.expect("dir entry").path();
        if path.extension().and_then(|e| e.to_str()) == Some("rs") {
            on_disk.insert(
                path.file_name().expect("file name").to_str().expect("utf-8 file name").to_owned(),
            );
        }
    }
    let on_disk_refs: std::collections::BTreeSet<&str> =
        on_disk.iter().map(String::as_str).collect();
    assert_eq!(
        on_disk_refs, registered,
        "cmux-cas: every tests/*.rs file must be wired in tests/it_store/main.rs, tests/it_public/main.rs, or Cargo.toml [[test]]"
    );
}
