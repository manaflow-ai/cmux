//! Consolidated integration test binary for `cmux-app-manifest`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.
//! Standalone `[[test]]` entries remain in `Cargo.toml` for files that
//! install a `#[global_allocator]`, mutate process-global state, declare
//! helper submodules, or are invoked directly by `--test <name>`.

#[path = "../customize_example.rs"]
mod customize_example;
#[path = "../fixtures.rs"]
mod fixtures;
#[path = "../host_capability_probe.rs"]
mod host_capability_probe;
#[path = "../keybindings.rs"]
mod keybindings;
#[path = "../menus.rs"]
mod menus;
#[path = "../module_store.rs"]
mod module_store;
#[path = "../recipes.rs"]
mod recipes;
#[path = "../samples.rs"]
mod samples;
#[path = "../web_pane.rs"]
mod web_pane;
#[path = "../whats_new.rs"]
mod whats_new;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "customize_example.rs",
        "fixtures.rs",
        "host_capability_probe.rs",
        "keybindings.rs",
        "memory.rs",
        "menus.rs",
        "module_store.rs",
        "recipes.rs",
        "samples.rs",
        "wallpaper_memory.rs",
        "web_pane.rs",
        "whats_new.rs",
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
