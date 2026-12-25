//! Consolidated integration tests for `cmux-customize` as one test binary.
//!
//! Merging standalone `tests/*.rs` files into one binary avoids compiling and linking
//! dozens of separate test crates on every incremental edit and CI clippy pass.

#[path = "../brief_surfaces.rs"]
mod brief_surfaces;
#[path = "../code_layer.rs"]
mod code_layer;
#[path = "../community.rs"]
mod community;
#[path = "../community_art.rs"]
mod community_art;
#[path = "../community_fonts.rs"]
mod community_fonts;
#[path = "../divisive_setups.rs"]
mod divisive_setups;
#[path = "../doctor.rs"]
mod doctor;
#[path = "../doctor_surfaces.rs"]
mod doctor_surfaces;
#[path = "../example_looks.rs"]
mod example_looks;
#[path = "../expire.rs"]
mod expire;
#[path = "../file_refs.rs"]
mod file_refs;
#[path = "../flow.rs"]
mod flow;
#[path = "../gallery.rs"]
mod gallery;
#[path = "../leo_theme.rs"]
mod leo_theme;
#[path = "../library.rs"]
mod library;
#[path = "../no_longer_applies.rs"]
mod no_longer_applies;
#[path = "../one_attach.rs"]
mod one_attach;
#[path = "../own_settings.rs"]
mod own_settings;
#[path = "../pr_archive.rs"]
mod pr_archive;
#[path = "../recovery.rs"]
mod recovery;
#[path = "../schema.rs"]
mod schema;
#[path = "../setup.rs"]
mod setup;
#[path = "../setup_fonts.rs"]
mod setup_fonts;
#[path = "../showcase.rs"]
mod showcase;
#[path = "../sidebar_sections.rs"]
mod sidebar_sections;
#[path = "../try_on.rs"]
mod try_on;

#[test]
fn every_test_file_in_tests_is_registered() {
    let manifest_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let tests_dir = manifest_dir.join("tests");
    let main_src = std::fs::read_to_string(tests_dir.join("it/main.rs")).unwrap_or_default();
    let cargo_toml = std::fs::read_to_string(manifest_dir.join("Cargo.toml")).unwrap_or_default();
    let mut missing = Vec::new();
    if let Ok(entries) = std::fs::read_dir(&tests_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("rs") {
                continue;
            }
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            let in_it = main_src.contains(&format!("../{name}"));
            let in_toml = cargo_toml.contains(&format!("tests/{name}"));
            if !in_it && !in_toml {
                missing.push(name.to_owned());
            }
        }
    }
    missing.sort();
    assert!(
        missing.is_empty(),
        "unregistered integration test file(s) in tests/ (add to tests/it/main.rs or [[test]] in Cargo.toml): {missing:?}"
    );
}
