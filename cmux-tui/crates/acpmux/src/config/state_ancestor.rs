//! Who may own a directory above acpmux's state directory. An agent harness
//! sandbox runs this user in a user namespace that maps only this uid, so host
//! root (owner of `/` and `/home`) reads as the kernel's overflow uid. That
//! owner is still root outside; anyone else may not own an ancestor.

#![cfg_attr(not(unix), allow(dead_code))]

use std::sync::OnceLock;

/// This process's user namespace, as far as ancestor ownership needs it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct UserNs {
    /// `/proc/sys/kernel/overflowuid`: the owner an unmapped uid reads as.
    pub(crate) overflow_uid: Option<u32>,
    /// Whether `/proc/self/uid_map` maps uid 0. In the initial namespace it does,
    /// and an overflow-uid owner is then a real account, not an unmapped root.
    pub(crate) root_mapped: bool,
}

impl UserNs {
    fn read() -> Self {
        let overflow_uid = std::fs::read_to_string("/proc/sys/kernel/overflowuid")
            .ok()
            .and_then(|text| text.trim().parse().ok());
        // An unreadable map counts as mapping root, so the overflow owner stays refused.
        let root_mapped = std::fs::read_to_string("/proc/self/uid_map")
            .map_or(true, |map| uid_map_maps_root(&map));
        Self { overflow_uid, root_mapped }
    }
}

/// Whether a `uid_map` (`inside outside count` lines) maps uid 0 of this namespace.
pub(crate) fn uid_map_maps_root(map: &str) -> bool {
    map.lines().any(|line| {
        let mut fields = line.split_whitespace().map(str::parse::<u64>);
        matches!((fields.next(), fields.nth(1)), (Some(Ok(0)), Some(Ok(count))) if count > 0)
    })
}

/// Whether `owner` may own a state path ancestor whose mode is `mode`, for this process.
pub(crate) fn owner_trusted(uid: u32, owner: u32, mode: u32) -> bool {
    static NS: OnceLock<UserNs> = OnceLock::new();
    owner_trusted_in(uid, owner, mode, *NS.get_or_init(UserNs::read))
}

/// This user and root are trusted. The overflow uid is trusted only in a namespace that
/// does not map root (so it stands for an unmapped owner such as host root) and only
/// when group and other may not write the entry, sticky or not.
pub(crate) fn owner_trusted_in(uid: u32, owner: u32, mode: u32, ns: UserNs) -> bool {
    owner == uid
        || owner == 0
        || (Some(owner) == ns.overflow_uid && !ns.root_mapped && mode & 0o022 == 0)
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::{UserNs, owner_trusted_in, uid_map_maps_root};

    const ME: u32 = 1004;

    fn ns(uid_map: &str, overflowuid: &str) -> UserNs {
        UserNs {
            overflow_uid: overflowuid.trim().parse().ok(),
            root_mapped: uid_map_maps_root(uid_map),
        }
    }

    #[test]
    fn a_sandbox_that_maps_only_this_user_trusts_an_unmapped_root_ancestor_not_shared_writable() {
        // bwrap's user namespace: only this uid is mapped; `/home` (host root, 755) reads as 65534.
        let sandbox = ns("      1004       1004          1\n", "65534\n");
        assert!(owner_trusted_in(ME, 65534, 0o040755, sandbox));
        assert!(owner_trusted_in(ME, ME, 0o040700, sandbox));
        // Group or other may write it: refused, sticky or not.
        assert!(!owner_trusted_in(ME, 65534, 0o040775, sandbox));
        assert!(!owner_trusted_in(ME, 65534, 0o041777, sandbox));
        // Another mapped account is never trusted.
        assert!(!owner_trusted_in(ME, 1002, 0o040755, sandbox));
    }

    #[test]
    fn a_namespace_that_maps_root_refuses_an_overflow_uid_ancestor() {
        // The initial namespace: 65534 there is a real account (`nobody`), not an unmapped root.
        let host = ns("         0          0 4294967295\n", "65534\n");
        assert!(!owner_trusted_in(ME, 65534, 0o040755, host));
        assert!(owner_trusted_in(ME, 0, 0o040755, host));
        // A container namespace mapping root to a subordinate range maps root too.
        assert!(uid_map_maps_root("0 100000 65536\n"));
        // No overflowuid read: the overflow owner is refused.
        assert!(!owner_trusted_in(ME, 65534, 0o040755, ns("1004 1004 1\n", "")));
        // An empty or malformed map maps nothing.
        assert!(!uid_map_maps_root(""));
        assert!(!uid_map_maps_root("0 0 0\n"));
    }
}
