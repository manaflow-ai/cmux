//! Consolidated integration test binary for `cmux-rd-core`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.
//! Standalone `[[test]]` entries remain in `Cargo.toml` for files that
//! mutate process-global state, declare helper submodules, or are invoked
//! directly by `--test <name>`.

#[path = "../bulk.rs"]
mod bulk;
#[path = "../clock.rs"]
mod clock;
#[path = "../control.rs"]
mod control;
#[path = "../dataplane_perf_oracle.rs"]
mod dataplane_perf_oracle;
#[path = "../fec_cover.rs"]
mod fec_cover;
#[path = "../fec_equivalence.rs"]
mod fec_equivalence;
#[path = "../flow.rs"]
mod flow;
#[path = "../jitter.rs"]
mod jitter;
#[path = "../keyframe_repairs.rs"]
mod keyframe_repairs;
#[path = "../ledger.rs"]
mod ledger;
#[path = "../media.rs"]
mod media;
#[path = "../outage.rs"]
mod outage;
#[path = "../paced_recovery.rs"]
mod paced_recovery;
#[path = "../pacer.rs"]
mod pacer;
#[path = "../policy.rs"]
mod policy;
#[path = "../probe.rs"]
mod probe;
#[path = "../rate_ramp.rs"]
mod rate_ramp;
#[path = "../screen_kit_header.rs"]
mod screen_kit_header;
#[path = "../service.rs"]
mod service;
#[path = "../session_report.rs"]
mod session_report;
#[path = "../ultra.rs"]
mod ultra;
#[path = "../upstream.rs"]
mod upstream;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "bulk.rs",
        "clock.rs",
        "control.rs",
        "dataplane_perf_oracle.rs",
        "fec_cover.rs",
        "fec_equivalence.rs",
        "flow.rs",
        "jitter.rs",
        "keyframe_repairs.rs",
        "ledger.rs",
        "media.rs",
        "outage.rs",
        "paced_recovery.rs",
        "pacer.rs",
        "policy.rs",
        "probe.rs",
        "rate_ramp.rs",
        "screen_kit_header.rs",
        "service.rs",
        "session_report.rs",
        "ultra.rs",
        "upstream.rs",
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
