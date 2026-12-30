//! Consolidated integration test binary for `cmux-focus-core`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.
//! Standalone `[[test]]` entries remain in `Cargo.toml` for files that
//! mutate process-global state, declare helper submodules, or are invoked
//! directly by `--test <name>`.

#[path = "../agent_cursor_visibility.rs"]
mod agent_cursor_visibility;
#[path = "../close_selection.rs"]
mod close_selection;
#[path = "../focus_rules/main.rs"]
mod focus_rules;
#[path = "../input_router/main.rs"]
mod input_router;
#[path = "../restored_pane.rs"]
mod restored_pane;
#[path = "../stand_in_address_bar.rs"]
mod stand_in_address_bar;
#[path = "../state_rules.rs"]
mod state_rules;
#[path = "../successor_columns.rs"]
mod successor_columns;
#[allow(clippy::module_inception)]
#[path = "../window_close_selection.rs"]
mod window_close_selection;
#[path = "../window_close_selection_press.rs"]
mod window_close_selection_press;
#[path = "../window_close_selection_root.rs"]
mod window_close_selection_root;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "agent_cursor_visibility.rs",
        "close_selection.rs",
        "restored_pane.rs",
        "stand_in_address_bar.rs",
        "state_rules.rs",
        "successor_columns.rs",
        "window_close_selection.rs",
        "window_close_selection_press.rs",
        "window_close_selection_root.rs",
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
