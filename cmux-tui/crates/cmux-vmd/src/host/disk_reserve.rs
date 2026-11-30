//! Keep tenants' sparse disks from together outgrowing the host disk (security review S6):
//! with `disk_reserve_mib` set, a create or fork whose disk would let them is refused.

use std::path::Path;

use super::{Host, Result, VmdError, copy_disk, disk_free_bytes};

/// Bytes a sparse file may still claim from its filesystem: its length less what it holds now.
pub(super) fn sparse_owed_bytes(path: &Path) -> u64 {
    use std::os::unix::fs::MetadataExt as _;
    std::fs::metadata(path)
        .map(|m| m.len().saturating_sub(m.blocks().saturating_mul(512)))
        .unwrap_or(0)
}

/// Whether `free` bytes cover what `owed` sparse disks may still claim plus `reserve_mib` MiB.
pub(super) fn disk_fits(free: u64, owed: u64, reserve_mib: u64) -> std::result::Result<(), String> {
    let keep = reserve_mib.saturating_mul(1 << 20);
    if free >= owed.saturating_add(keep) {
        return Ok(());
    }
    Err(format!(
        "{} MiB free on disk, machines' disks may still grow by {} MiB, {reserve_mib} MiB kept free",
        free >> 20,
        owed >> 20
    ))
}

impl Host {
    /// Copy `src` to `dir/rootfs.ext4`, then refuse it with HostFull if it does not fit (S6).
    pub(super) async fn copy_checked(&self, src: &Path, dir: &Path) -> Result<()> {
        copy_disk(src, &dir.join("rootfs.ext4")).await?;
        self.check_disk(&dir.join("rootfs.ext4"))
    }

    /// What every machine's sparse disk may still claim from the host disk, plus `extra`'s.
    fn disk_owed_bytes(&self, extra: &Path) -> u64 {
        let ids: Vec<String> = self.lock_state().machines.keys().cloned().collect();
        ids.iter()
            .map(|id| sparse_owed_bytes(&self.machine_dir(id).join("rootfs.ext4")))
            .fold(sparse_owed_bytes(extra), u64::saturating_add)
    }

    /// With `disk_reserve_mib` set, refuse a new disk (already copied, sparse, to `disk`) that
    /// would let the machines' disks together outgrow the host disk (S6). Two creates racing
    /// can both pass; the reserve is the margin for that.
    fn check_disk(&self, disk: &Path) -> Result<()> {
        let reserve = self.cfg.disk_reserve_mib;
        if reserve == 0 {
            return Ok(());
        }
        let free = disk_free_bytes(&self.cfg.root)
            .ok_or_else(|| VmdError::HostFull("free disk space is unreadable".into()))?;
        disk_fits(free, self.disk_owed_bytes(disk), reserve).map_err(VmdError::HostFull)
    }
}

#[cfg(test)]
#[path = "disk_reserve_tests.rs"]
mod tests;
