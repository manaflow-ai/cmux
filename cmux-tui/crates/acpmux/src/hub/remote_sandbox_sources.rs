//! Zstd-packed Linux sandbox source files hashed into `sandbox_identity()` (`cmux-embed`).

#[cfg(target_os = "linux")]
use cmux_embed::{PackedStr, packed_str};

#[cfg(target_os = "linux")]
static BWRAP_RS: PackedStr =
    packed_str!(include_str!("../../../acpmux-sandbox/src/linux_sandbox/bwrap.rs"));
#[cfg(target_os = "linux")]
static BWRAP_ALIASES_RS: PackedStr =
    packed_str!(include_str!("../../../acpmux-sandbox/src/linux_sandbox/bwrap/aliases.rs"));
#[cfg(target_os = "linux")]
static BWRAP_HOME_RS: PackedStr =
    packed_str!(include_str!("../../../acpmux-sandbox/src/linux_sandbox/bwrap/home.rs"));
#[cfg(target_os = "linux")]
static KEEPER_RS: PackedStr =
    packed_str!(include_str!("../../../acpmux-sandbox/src/linux_sandbox/keeper.rs"));
#[cfg(target_os = "linux")]
static INIT_RS: PackedStr =
    packed_str!(include_str!("../../../acpmux-sandbox/src/linux_sandbox/init.rs"));
#[cfg(target_os = "linux")]
static SECCOMP_RS: PackedStr =
    packed_str!(include_str!("../../../acpmux-sandbox/src/linux_sandbox/seccomp.rs"));
#[cfg(target_os = "linux")]
static PROXY_RS: PackedStr =
    packed_str!(include_str!("../../../acpmux-sandbox/src/linux_sandbox/proxy.rs"));
#[cfg(target_os = "linux")]
static SUPERVISOR_RS: PackedStr =
    packed_str!(include_str!("../../../acpmux-sandbox/src/linux_sandbox/supervisor.rs"));
#[cfg(target_os = "linux")]
static SUPERVISOR_MUTATIONS_RS: PackedStr =
    packed_str!(include_str!("../../../acpmux-sandbox/src/linux_sandbox/supervisor/mutations.rs"));
#[cfg(target_os = "linux")]
static SUPERVISOR_LOCKING_RS: PackedStr =
    packed_str!(include_str!("../../../acpmux-sandbox/src/linux_sandbox/supervisor/locking.rs"));
#[cfg(target_os = "linux")]
static LOOKUP_RS: PackedStr =
    packed_str!(include_str!("../../../acpmux-sandbox/src/linux_sandbox/lookup.rs"));
#[cfg(target_os = "linux")]
static RULES_RS: PackedStr =
    packed_str!(include_str!("../../../acpmux-sandbox/src/linux_sandbox/rules.rs"));

#[cfg(target_os = "linux")]
pub(super) fn linux_identity_sources() -> Vec<(&'static str, &'static PackedStr)> {
    vec![
        ("bwrap.rs", &BWRAP_RS),
        ("bwrap/aliases.rs", &BWRAP_ALIASES_RS),
        ("bwrap/home.rs", &BWRAP_HOME_RS),
        ("keeper.rs", &KEEPER_RS),
        ("init.rs", &INIT_RS),
        ("seccomp.rs", &SECCOMP_RS),
        ("proxy.rs", &PROXY_RS),
        ("supervisor.rs", &SUPERVISOR_RS),
        ("supervisor/mutations.rs", &SUPERVISOR_MUTATIONS_RS),
        ("supervisor/locking.rs", &SUPERVISOR_LOCKING_RS),
        ("lookup.rs", &LOOKUP_RS),
        ("rules.rs", &RULES_RS),
    ]
}

#[cfg(all(test, acpmux_tests_hub, target_os = "linux"))]
mod tests {
    use super::linux_identity_sources;

    #[test]
    fn packed_linux_identity_sources_save_bytes() {
        let sources = linux_identity_sources();
        let raw_total: usize = sources.iter().map(|(_, s)| s.len()).sum();
        let packed_total: usize = sources.iter().map(|(_, s)| s.packed_len()).sum();
        eprintln!(
            "remote_sandbox linux sources packed: {raw_total} -> {packed_total} B (save {} B)",
            raw_total - packed_total
        );
        assert!(packed_total * 2 < raw_total, "expected >50% compression");
        for (name, packed) in sources {
            assert!(!packed.inflate().is_empty(), "empty source {name}");
        }
    }
}
