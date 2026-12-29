//! Consolidated integration test harness for `ghostty-vt`.

#[path = "../clipboard_read.rs"]
mod clipboard_read;
#[path = "../cloud_replay.rs"]
mod cloud_replay;
#[path = "../frame_build_bench.rs"]
mod frame_build_bench;
#[path = "../kitty_graphics.rs"]
mod kitty_graphics;
#[path = "../latest_input.rs"]
mod latest_input;
#[path = "../overlay_replay.rs"]
mod overlay_replay;
#[path = "../png_compat.rs"]
mod png_compat;
#[path = "../program_status.rs"]
mod program_status;
#[path = "../prompt_phase.rs"]
mod prompt_phase;
#[path = "../render_row_reuse.rs"]
mod render_row_reuse;
#[path = "../render_v7.rs"]
mod render_v7;
#[path = "../resize_reflow_bench.rs"]
mod resize_reflow_bench;
#[path = "../screen_digest.rs"]
mod screen_digest;
#[path = "../tmux_conformance.rs"]
mod tmux_conformance;
#[path = "../unicode_glyphs.rs"]
mod unicode_glyphs;
#[path = "../vt_clear_rows_wrap_edges.rs"]
mod vt_clear_rows_wrap_edges;
#[path = "../vt_replay_edge.rs"]
mod vt_replay_edge;
#[path = "../vt_replay_resize_continuation.rs"]
mod vt_replay_resize_continuation;

#[test]
fn every_test_file_in_tests_is_registered() {
    let manifest_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let cargo_toml = std::fs::read_to_string(manifest_dir.join("Cargo.toml")).unwrap();
    let main_rs = std::fs::read_to_string(manifest_dir.join("tests/it/main.rs")).unwrap();
    let mut missing = Vec::new();
    for entry in std::fs::read_dir(manifest_dir.join("tests")).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().and_then(|e| e.to_str()) != Some("rs") {
            continue;
        }
        let file = path.file_name().unwrap().to_str().unwrap();
        let stem = file.strip_suffix(".rs").unwrap();
        let in_it = main_rs.contains(&format!("../{file}"));
        let in_toml = cargo_toml.contains(&format!("tests/{file}"))
            || cargo_toml.contains(&format!("name = \"{stem}\""));
        if !in_it && !in_toml {
            missing.push(file.to_string());
        }
    }
    assert!(
        missing.is_empty(),
        "unregistered test file(s) in tests/ (autotests = false): {missing:?}"
    );
}
