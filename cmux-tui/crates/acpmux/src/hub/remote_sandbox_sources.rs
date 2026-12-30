//! Solid zstd-packed Linux sandbox source files hashed into `sandbox_identity()` (`cmux-embed`).

#[cfg(target_os = "linux")]
pub(super) static LINUX_IDENTITY_SOURCES: cmux_embed::PackedFiles = cmux_embed::packed_files!([
    ("bwrap.rs", include_str!("../../../acpmux-sandbox/src/linux_sandbox/bwrap.rs")),
    (
        "bwrap/aliases.rs",
        include_str!("../../../acpmux-sandbox/src/linux_sandbox/bwrap/aliases.rs")
    ),
    ("bwrap/home.rs", include_str!("../../../acpmux-sandbox/src/linux_sandbox/bwrap/home.rs")),
    ("keeper.rs", include_str!("../../../acpmux-sandbox/src/linux_sandbox/keeper.rs")),
    ("init.rs", include_str!("../../../acpmux-sandbox/src/linux_sandbox/init.rs")),
    ("seccomp.rs", include_str!("../../../acpmux-sandbox/src/linux_sandbox/seccomp.rs")),
    ("proxy.rs", include_str!("../../../acpmux-sandbox/src/linux_sandbox/proxy.rs")),
    ("supervisor.rs", include_str!("../../../acpmux-sandbox/src/linux_sandbox/supervisor.rs")),
    (
        "supervisor/mutations.rs",
        include_str!("../../../acpmux-sandbox/src/linux_sandbox/supervisor/mutations.rs"),
    ),
    (
        "supervisor/locking.rs",
        include_str!("../../../acpmux-sandbox/src/linux_sandbox/supervisor/locking.rs"),
    ),
    ("lookup.rs", include_str!("../../../acpmux-sandbox/src/linux_sandbox/lookup.rs")),
    ("rules.rs", include_str!("../../../acpmux-sandbox/src/linux_sandbox/rules.rs")),
]);

#[cfg(target_os = "linux")]
pub(super) fn linux_identity_sources() -> Vec<(&'static str, String)> {
    LINUX_IDENTITY_SOURCES.inflate_all()
}

#[cfg(all(test, acpmux_tests_hub, target_os = "linux"))]
mod tests {
    use super::{LINUX_IDENTITY_SOURCES, linux_identity_sources};

    #[test]
    fn packed_linux_identity_sources_save_bytes() {
        let raw_total = LINUX_IDENTITY_SOURCES.raw_len();
        let packed_total = LINUX_IDENTITY_SOURCES.packed_len();
        eprintln!(
            "remote_sandbox linux sources solid-packed: {raw_total} -> {packed_total} B (save {} B)",
            raw_total - packed_total
        );
        assert!(packed_total * 2 < raw_total, "expected >50% compression");
        for (name, text) in linux_identity_sources() {
            assert!(!text.is_empty(), "empty source {name}");
        }
    }
}
