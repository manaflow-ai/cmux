//! Consolidated integration test binary for `cmux-terminal-prediction`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.
//! Standalone `[[test]]` entries remain in `Cargo.toml` for files that
//! mutate process-global state, declare helper submodules, or are invoked
//! directly by `--test <name>`.

#[path = "../common/mod.rs"]
mod common;

#[path = "../engine.rs"]
mod engine;
#[path = "../engine_edge_cases.rs"]
mod engine_edge_cases;
#[path = "../full_screen.rs"]
mod full_screen;
#[path = "../input.rs"]
mod input;
#[path = "../layout.rs"]
mod layout;
#[path = "../prediction_break_delete.rs"]
mod prediction_break_delete;
#[path = "../prediction_break_engine.rs"]
mod prediction_break_engine;
#[path = "../prediction_break_perf.rs"]
mod prediction_break_perf;
#[path = "../prediction_break_render_race.rs"]
mod prediction_break_render_race;
#[path = "../prediction_break_secret.rs"]
mod prediction_break_secret;
#[path = "../quickcheck_oracle.rs"]
mod quickcheck_oracle;
#[path = "../scanner.rs"]
mod scanner;
#[path = "../simulation.rs"]
mod simulation;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "engine.rs",
        "engine_edge_cases.rs",
        "full_screen.rs",
        "input.rs",
        "layout.rs",
        "prediction_break_delete.rs",
        "prediction_break_engine.rs",
        "prediction_break_perf.rs",
        "prediction_break_render_race.rs",
        "prediction_break_secret.rs",
        "quickcheck_oracle.rs",
        "scanner.rs",
        "simulation.rs",
    ]
    .into_iter()
    .collect();
    let tests_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests");
    let mut on_disk = std::collections::BTreeSet::new();
    for entry in std::fs::read_dir(&tests_dir).expect("read tests dir") {
        let path = entry.expect("dir entry").path();
        if path.extension().and_then(|e| e.to_str()) == Some("rs") {
            on_disk.insert(path.file_name().unwrap().to_string_lossy().into_owned());
        }
    }
    let missing: Vec<_> =
        on_disk.iter().filter(|name| !registered.contains(name.as_str())).cloned().collect();
    assert!(
        missing.is_empty(),
        "unregistered tests/*.rs files (autotests = false): {missing:?}. Add them to tests/it/main.rs or as [[test]] in Cargo.toml."
    );
}
