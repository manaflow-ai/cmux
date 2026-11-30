//! Per-machine cgroup v2 `io.max` (security review S8), beside the root drive's Firecracker
//! `rate_limiter` ([`crate::host`]'s `disk_limit`): the kernel caps the jailed machine's whole
//! cgroup on the block device that holds its disk, so IO the VMM does outside the drive's token
//! bucket (a snapshot's memory file, its own logs) is held to the same `--disk-mbps` and
//! `--disk-iops`. Only with the jailer on and a limit set; anything missing (no io controller,
//! a disk on a filesystem with no block device, such as tmpfs or btrfs) is logged and skipped.

use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use super::{CGROUP_ROOT, Jail};

/// The `io.max` line for device `dev` (`MAJ:MIN`), or None when neither limit is set. A key
/// left out stays `max`.
pub fn line(dev: &str, disk_mbps: u32, disk_iops: u32) -> Option<String> {
    let mut l = dev.to_string();
    if disk_mbps > 0 {
        let bps = u64::from(disk_mbps).saturating_mul(1_000_000);
        l.push_str(&format!(" rbps={bps} wbps={bps}"));
    }
    if disk_iops > 0 {
        l.push_str(&format!(" riops={disk_iops} wiops={disk_iops}"));
    }
    (l.len() > dev.len()).then_some(l)
}

/// `st_dev`'s major and minor, as `MAJ:MIN`.
fn dev_name(dev: u64) -> String {
    // dev_t as glibc's gnu_dev_major and gnu_dev_minor encode it; dev_t is u64 on Linux.
    let major = libc::major(dev);
    let minor = libc::minor(dev);
    format!("{major}:{minor}")
}

/// The whole disk behind block device `dev` (`MAJ:MIN`), read from `sys` (`/sys` on a host):
/// a partition's `/sys/dev/block/MAJ:MIN` has a `partition` file and sits inside its disk's
/// directory, whose `dev` names the disk. io.max takes only a whole disk. None when `dev` is no
/// block device sysfs knows (an anonymous device: tmpfs, overlayfs, btrfs).
pub fn whole_disk(sys: &Path, dev: &str) -> Option<String> {
    let node = std::fs::canonicalize(sys.join("dev/block").join(dev)).ok()?;
    let disk = if node.join("partition").exists() { node.parent()?.to_path_buf() } else { node };
    let name = std::fs::read_to_string(disk.join("dev")).ok()?;
    let name = name.trim();
    (!name.is_empty()).then(|| name.to_string())
}

/// The cgroups from just below `root` down to `leaf`, outermost first.
fn ancestors(root: &Path, leaf: &Path) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> =
        leaf.ancestors().take_while(|p| p.starts_with(root)).map(Path::to_path_buf).collect();
    v.reverse();
    v
}

/// Turn the io controller on in `cgroup`'s `cgroup.subtree_control` (and its ancestors', as v2
/// needs), so its children get an `io.max`.
fn enable_io(root: &Path, cgroup: &Path) -> Result<(), String> {
    for c in ancestors(root, cgroup) {
        let ctl = c.join("cgroup.subtree_control");
        let on = std::fs::read_to_string(&ctl).map_err(|e| format!("{}: {e}", ctl.display()))?;
        if on.split_whitespace().any(|x| x == "io") {
            continue;
        }
        std::fs::write(&ctl, b"+io").map_err(|e| format!("+io in {}: {e}", ctl.display()))?;
    }
    Ok(())
}

/// Cap the jailed machine in `dir` (its chroot, `<chroot base>/<id>/root`) at `--disk-mbps` and
/// `--disk-iops` on the disk holding `dir`, once the jailer has made its cgroup. False, with a
/// log line, when it was skipped; true when nothing was asked or the line is in.
pub fn apply(jail: &Jail, dir: &Path, disk_mbps: u32, disk_iops: u32) -> bool {
    if disk_mbps == 0 && disk_iops == 0 {
        return true;
    }
    let id =
        dir.parent().and_then(Path::file_name).map(|n| n.to_string_lossy()).unwrap_or_default();
    let skip = |why: String| {
        eprintln!("cmux-vmd: no io.max for {id}: {why}; its drive rate_limiter still applies");
        false
    };
    let dev = match std::fs::metadata(dir) {
        Ok(m) => dev_name(m.dev()),
        Err(e) => return skip(format!("stat {}: {e}", dir.display())),
    };
    let Some(disk) = whole_disk(Path::new("/sys"), &dev) else {
        return skip(format!("{} is on {dev}, no block device", dir.display()));
    };
    let Some(l) = line(&disk, disk_mbps, disk_iops) else {
        return true;
    };
    let cgroup = jail.cgroup_dir(&id);
    let Some(parent) = cgroup.parent() else {
        return skip(format!("{} has no parent", cgroup.display()));
    };
    if let Err(e) = enable_io(Path::new(CGROUP_ROOT), parent) {
        return skip(e);
    }
    match std::fs::write(cgroup.join("io.max"), l.as_bytes()) {
        Ok(()) => true,
        Err(e) => skip(format!("writing {l:?} to {}: {e}", cgroup.join("io.max").display())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("cmux-vmd-io-max-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn the_line_names_the_disk_and_only_the_limits_set() {
        assert_eq!(line("8:0", 0, 0), None);
        assert_eq!(
            line("8:0", 200, 5000).as_deref(),
            Some("8:0 rbps=200000000 wbps=200000000 riops=5000 wiops=5000")
        );
        assert_eq!(line("259:0", 50, 0).as_deref(), Some("259:0 rbps=50000000 wbps=50000000"));
        assert_eq!(line("253:1", 0, 100).as_deref(), Some("253:1 riops=100 wiops=100"));
        let huge = u64::from(u32::MAX) * 1_000_000;
        assert_eq!(line("8:0", u32::MAX, 0), Some(format!("8:0 rbps={huge} wbps={huge}")));
    }

    #[test]
    fn st_dev_splits_into_major_and_minor() {
        assert_eq!(dev_name(libc::makedev(8, 1)), "8:1");
        assert_eq!(dev_name(libc::makedev(259, 3)), "259:3");
        assert_eq!(dev_name(libc::makedev(4095, 1_048_575)), "4095:1048575");
    }

    /// A sysfs with sda (8:0) holding sda1 (8:1), and a dm device (253:0) with no partitions.
    fn fake_sys(name: &str) -> PathBuf {
        let sys = scratch(name);
        let sda = sys.join("devices/pci0/block/sda");
        std::fs::create_dir_all(sda.join("sda1")).unwrap();
        std::fs::write(sda.join("dev"), "8:0\n").unwrap();
        std::fs::write(sda.join("sda1/dev"), "8:1\n").unwrap();
        std::fs::write(sda.join("sda1/partition"), "1\n").unwrap();
        let dm = sys.join("devices/virtual/block/dm-0");
        std::fs::create_dir_all(&dm).unwrap();
        std::fs::write(dm.join("dev"), "253:0\n").unwrap();
        std::fs::create_dir_all(sys.join("dev/block")).unwrap();
        for (dev, to) in [("8:0", sda.clone()), ("8:1", sda.join("sda1")), ("253:0", dm)] {
            std::os::unix::fs::symlink(to, sys.join("dev/block").join(dev)).unwrap();
        }
        sys
    }

    #[test]
    fn a_partition_resolves_to_its_whole_disk() {
        let sys = fake_sys("resolve");
        assert_eq!(whole_disk(&sys, "8:1").as_deref(), Some("8:0"));
        assert_eq!(whole_disk(&sys, "8:0").as_deref(), Some("8:0"));
        assert_eq!(whole_disk(&sys, "253:0").as_deref(), Some("253:0"));
        // tmpfs, overlayfs, btrfs: an anonymous device sysfs has no node for.
        assert_eq!(whole_disk(&sys, "0:42"), None);
        let _ = std::fs::remove_dir_all(&sys);
    }

    #[test]
    fn io_is_enabled_from_the_top_down_and_only_where_missing() {
        let root = scratch("enable");
        let parent = root.join("a/cmux-vmd-vms");
        std::fs::create_dir_all(&parent).unwrap();
        std::fs::write(root.join("cgroup.subtree_control"), "cpu io memory\n").unwrap();
        std::fs::write(root.join("a/cgroup.subtree_control"), "cpu memory\n").unwrap();
        std::fs::write(parent.join("cgroup.subtree_control"), "").unwrap();
        assert_eq!(ancestors(&root, &parent), vec![root.clone(), root.join("a"), parent.clone()]);
        enable_io(&root, &parent).unwrap();
        // The real file reads back the set; this one keeps what was written.
        assert_eq!(
            std::fs::read_to_string(root.join("cgroup.subtree_control")).unwrap(),
            "cpu io memory\n"
        );
        assert_eq!(std::fs::read_to_string(root.join("a/cgroup.subtree_control")).unwrap(), "+io");
        assert_eq!(std::fs::read_to_string(parent.join("cgroup.subtree_control")).unwrap(), "+io");
        // A level it can't read stops it, with the path in the reason.
        let missing = root.join("b/c");
        std::fs::create_dir_all(&missing).unwrap();
        let e = enable_io(&root, &missing).unwrap_err();
        assert!(e.contains("b/cgroup.subtree_control"), "{e}");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn no_limit_asks_nothing() {
        let j = Jail {
            jailer: "/nonexistent/jailer".into(),
            uid_base: 2_000_000,
            cgroup_parent: "nonexistent-cmux-vmd-vms".into(),
            mem_overhead_mib: 256,
        };
        let dir = Path::new("/nonexistent/vm-1/root");
        assert!(apply(&j, dir, 0, 0));
        // Asked, but the directory is gone: skipped, never a panic.
        assert!(!apply(&j, dir, 10, 0));
    }
}
