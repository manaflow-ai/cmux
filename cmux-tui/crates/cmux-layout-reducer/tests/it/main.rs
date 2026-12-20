//! Consolidated integration test binary for `cmux-layout-reducer`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.
//! Standalone `[[test]]` entries remain in `Cargo.toml` for files that
//! install a `#[global_allocator]`, mutate process-global state, declare
//! helper submodules, or are invoked directly by `--test <name>`.

#[path = "../layout_geometry_vectors.rs"]
mod layout_geometry_vectors;
#[path = "../optimistic_vectors.rs"]
mod optimistic_vectors;
#[path = "../shown_resize_corpus.rs"]
mod shown_resize_corpus;
#[path = "../sidebar_dnd_matrix.rs"]
mod sidebar_dnd_matrix;
#[path = "../sidebar_layout_app.rs"]
mod sidebar_layout_app;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "layout_geometry_vectors.rs",
        "layout_tree_stress.rs",
        "optimistic_vectors.rs",
        "shown_resize_corpus.rs",
        "sidebar_dnd_matrix.rs",
        "sidebar_layout_app.rs",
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
