//! Consolidated integration test harness for `cmux-palette-eval`.

use std::fs;
use std::path::Path;

#[path = "../support/catalog.rs"]
mod support_catalog;
#[path = "../support/eval.rs"]
mod support_eval;

#[path = "../catalog_queries.rs"]
mod catalog_queries;
#[path = "../eval.rs"]
mod eval;
#[path = "../pane_moves.rs"]
mod pane_moves;
#[path = "../settings_rows.rs"]
mod settings_rows;
#[path = "../stop_sharing_queries.rs"]
mod stop_sharing_queries;
#[path = "../tab_moves.rs"]
mod tab_moves;
#[path = "../theme_queries.rs"]
mod theme_queries;

#[test]
fn every_test_file_in_tests_is_registered() {
    let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    let tests_dir = manifest_dir.join("tests");
    let main_src = fs::read_to_string(tests_dir.join("it/main.rs")).unwrap_or_default();
    let cargo_toml = fs::read_to_string(manifest_dir.join("Cargo.toml")).unwrap_or_default();
    let mut missing = Vec::new();
    for entry in fs::read_dir(&tests_dir).unwrap() {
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
