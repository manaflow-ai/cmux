//! Consolidated integration test binary for `cmux-worktree-care`.
//!
//! `care_bounds` and `care_rescan` temporarily override process-global `PATH`/`HOME`
//! under an exclusive `ENV_LOCK.write()` guard while `care_lifecycle` tests run
//! concurrently under `ENV_LOCK.read()` so git subprocesses never observe a shim PATH.

pub(crate) static ENV_LOCK: std::sync::RwLock<()> = std::sync::RwLock::new(());

#[cfg(unix)]
#[path = "../care_bounds.rs"]
mod care_bounds;
#[path = "../care_lifecycle.rs"]
mod care_lifecycle;
#[cfg(unix)]
#[path = "../care_rescan.rs"]
mod care_rescan;

#[test]
fn every_test_file_in_tests_is_registered() {
    let manifest_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let tests_dir = manifest_dir.join("tests");
    let main_src = std::fs::read_to_string(tests_dir.join("it/main.rs")).unwrap_or_default();
    let cargo_toml = std::fs::read_to_string(manifest_dir.join("Cargo.toml")).unwrap_or_default();
    let mut missing = Vec::new();
    for entry in std::fs::read_dir(&tests_dir).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().and_then(|e| e.to_str()) != Some("rs") {
            continue;
        }
        let name = path.file_name().unwrap().to_str().unwrap();
        let in_it = main_src.contains(&format!("../{name}"));
        let in_toml = cargo_toml.contains(&format!("tests/{name}"));
        if !in_it && !in_toml {
            missing.push(name.to_owned());
        }
    }
    missing.sort();
    assert!(
        missing.is_empty(),
        "unregistered integration test file(s) in tests/ (autotests = false): {missing:?}"
    );
}
