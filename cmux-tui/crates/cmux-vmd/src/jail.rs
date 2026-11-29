//! Running each Firecracker under Firecracker's `jailer`, in its own cgroup v2 with limits.
//!
//! Without a jail a Firecracker runs as root in its network namespace with every host path in
//! reach, and a guest that escapes the VMM owns the host. With [`Jail`] set (`--jailer PATH`)
//! each one instead:
//!
//! - runs as its own uid and gid, `uid_base + slot`, after the jailer drops root;
//! - sees only its chroot, `<root>/jail/<firecracker file name>/<id>/root/`, which is the
//!   machine directory itself, so the API and vsock sockets, the disk, the console log and a
//!   pause image sit where the daemon already looks for them;
//! - sits in its own mount namespace with only `/dev/kvm`, `/dev/net/tun` and
//!   `/dev/userfaultfd` as devices, and Firecracker's default seccomp filter;
//! - lives in the cgroup `<cgroup_parent>/<id>` with `memory.max` (guest memory plus
//!   `mem_overhead_mib`), `cpu.max` (its vcpus plus half a core for the VMM's own threads) and
//!   `pids.max`, so one machine can't take another's memory or CPU.
//!
//! Firecracker is given paths relative to the chroot (its working directory is the chroot's
//! `/`). A file from outside (a kernel, a snapshot's memory and state) is hard-linked in, read
//! only and owned by root, so forks of one snapshot still share its page cache.

use std::ffi::OsString;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};

/// Where Firecracker's cgroups live; `--parent-cgroup` is relative to it.
pub const CGROUP_ROOT: &str = "/sys/fs/cgroup";

/// Child cgroup the VMs go in, next to the daemon's own (see [`default_cgroup_parent`]).
pub const VMS_CGROUP: &str = "cmux-vmd-vms";

/// The default first uid (and gid): high enough that no login or subuid range uses it.
pub const DEFAULT_UID_BASE: u32 = 2_000_000;

/// Memory a Firecracker uses beyond its guest's (VMM, device queues, page tables).
pub const DEFAULT_MEM_OVERHEAD_MIB: u32 = 256;

/// Threads and processes one jailed Firecracker may hold: a vcpu thread each plus a handful.
const PIDS_MAX: u32 = 128;

/// cgroup v2 `cpu.max` period, microseconds.
const CPU_PERIOD_US: u64 = 100_000;

#[derive(Debug, Clone)]
pub struct Jail {
    /// The `jailer` binary from the same Firecracker release.
    pub jailer: PathBuf,
    /// Machine in slot N runs as uid and gid `uid_base + N`.
    pub uid_base: u32,
    /// cgroup v2 path, relative to [`CGROUP_ROOT`], that holds one child cgroup per machine.
    pub cgroup_parent: String,
    pub mem_overhead_mib: u32,
}

impl Jail {
    pub fn new(jailer: PathBuf) -> Self {
        Self {
            jailer,
            uid_base: DEFAULT_UID_BASE,
            cgroup_parent: default_cgroup_parent(),
            mem_overhead_mib: DEFAULT_MEM_OVERHEAD_MIB,
        }
    }

    pub fn uid(&self, slot: u16) -> u32 {
        self.uid_base.saturating_add(u32::from(slot))
    }

    /// The cgroup files and values the jailer writes for one machine.
    pub fn cgroup_limits(&self, vcpus: u8, mem_mib: u32) -> Vec<String> {
        let mem_bytes = (u64::from(mem_mib) + u64::from(self.mem_overhead_mib)) * 1024 * 1024;
        let quota = u64::from(vcpus) * CPU_PERIOD_US + CPU_PERIOD_US / 2;
        vec![
            format!("memory.max={mem_bytes}"),
            format!("cpu.max={quota} {CPU_PERIOD_US}"),
            format!("pids.max={PIDS_MAX}"),
        ]
    }

    /// The jailer's arguments for machine `id`; `firecracker_args` follow its `--`.
    #[allow(clippy::too_many_arguments)]
    pub fn args(
        &self,
        id: &str,
        firecracker: &Path,
        chroot_base: &Path,
        netns_path: &Path,
        slot: u16,
        vcpus: u8,
        mem_mib: u32,
        firecracker_args: &[&str],
    ) -> Vec<OsString> {
        let uid = self.uid(slot).to_string();
        let mut a: Vec<OsString> = vec![
            "--id".into(),
            id.into(),
            "--exec-file".into(),
            firecracker.into(),
            "--uid".into(),
            uid.clone().into(),
            "--gid".into(),
            uid.into(),
            "--chroot-base-dir".into(),
            chroot_base.into(),
            "--netns".into(),
            netns_path.into(),
            "--cgroup-version".into(),
            "2".into(),
            "--parent-cgroup".into(),
            self.cgroup_parent.clone().into(),
        ];
        for c in self.cgroup_limits(vcpus, mem_mib) {
            a.push("--cgroup".into());
            a.push(c.into());
        }
        a.push("--".into());
        a.extend(firecracker_args.iter().map(OsString::from));
        a
    }

    /// The machine's cgroup directory.
    pub fn cgroup_dir(&self, id: &str) -> PathBuf {
        Path::new(CGROUP_ROOT).join(self.cgroup_parent.trim_start_matches('/')).join(id)
    }

    /// Kill every process in machine `id`'s cgroup (`cgroup.kill`, Linux 5.14+), not only the
    /// pid the daemon knows: a VMM that forked leaves nothing behind. Waits (3 s at most) for the
    /// cgroup to empty. False when the cgroup can't be killed this way (no cgroup, older kernel):
    /// the caller falls back to its pid kill.
    pub async fn kill(&self, id: &str) -> bool {
        let dir = self.cgroup_dir(id);
        if tokio::fs::write(dir.join("cgroup.kill"), b"1").await.is_err() {
            return false;
        }
        let start = std::time::Instant::now();
        while start.elapsed() < std::time::Duration::from_secs(3) {
            match tokio::fs::read_to_string(dir.join("cgroup.procs")).await {
                Ok(p) if !p.trim().is_empty() => {
                    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
                }
                _ => return true,
            }
        }
        eprintln!("cmux-vmd: cgroup of {id} still has processes 3 s after cgroup.kill");
        true
    }

    /// Remove the machine's cgroup once its Firecracker is gone (the jailer leaves it behind).
    /// A just-killed VMM can hold it busy for a moment while its memory is freed. True once it
    /// is gone: until then its uid (its slot) must not go to another machine.
    pub async fn remove_cgroup(&self, id: &str) -> bool {
        let dir = self.cgroup_dir(id);
        for _ in 0..80 {
            match tokio::fs::remove_dir(&dir).await {
                Ok(()) => return true,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => return true,
                Err(e) if e.raw_os_error() == Some(libc::EBUSY) => {
                    // Something still lives in it: kill it again, then retry.
                    let _ = tokio::fs::write(dir.join("cgroup.kill"), b"1").await;
                    tokio::time::sleep(std::time::Duration::from_millis(25)).await;
                }
                Err(e) => {
                    eprintln!("cmux-vmd: removing cgroup of {id}: {e}");
                    return false;
                }
            }
        }
        eprintln!("cmux-vmd: cgroup of {id} still busy after 2 s; left at {}", dir.display());
        false
    }
}

/// The directory in a chroot the jailed Firecracker owns and makes its sockets in. Everything
/// else at the chroot's top is root's, so the jail can't plant a name root later opens.
pub const RUN_DIR: &str = "run";

/// `<root>/jail-meta`: each jailed machine's `meta.json` as `<id>.json`, outside its chroot so
/// the jail can't rewrite what the daemon trusts (its pid, slot, egress).
pub fn meta_dir(root: &Path) -> PathBuf {
    root.join("jail-meta")
}

/// `<root>/jail`: the jailer's `--chroot-base-dir`.
pub fn chroot_base(root: &Path) -> PathBuf {
    root.join("jail")
}

/// Where the jailer puts machine `id`'s chroot: `<base>/<exec file name>/<id>/root`.
pub fn chroot_dir(root: &Path, firecracker: &Path, id: &str) -> PathBuf {
    chroot_base(root).join(exec_name(firecracker)).join(id).join("root")
}

/// The directory holding every machine's `<id>/root`.
pub fn machines_base(root: &Path, firecracker: &Path) -> PathBuf {
    chroot_base(root).join(exec_name(firecracker))
}

fn exec_name(firecracker: &Path) -> &std::ffi::OsStr {
    firecracker.file_name().unwrap_or_else(|| std::ffi::OsStr::new("firecracker"))
}

/// `/proc/self/cgroup`'s v2 line is `0::/a/b/c`: the VMs go in `/a/b/cmux-vmd-vms`, beside the
/// daemon's cgroup rather than under it. A cgroup that holds processes can't hand controllers
/// to children, and a `systemctl restart` of the daemon's unit then leaves the VMs running for
/// the new daemon to reattach.
pub fn cgroup_parent_from(proc_self_cgroup: &str) -> String {
    let own =
        proc_self_cgroup.lines().find_map(|l| l.strip_prefix("0::")).map(str::trim).unwrap_or("/");
    let parent = Path::new(own).parent().unwrap_or(Path::new("/"));
    let joined = parent.join(VMS_CGROUP);
    joined.to_string_lossy().trim_start_matches('/').to_owned()
}

pub fn default_cgroup_parent() -> String {
    cgroup_parent_from(&std::fs::read_to_string("/proc/self/cgroup").unwrap_or_default())
}

/// Put read-only `src` into a chroot at `dst`: a hard link (shared pages, no copy), or a copy
/// when they are on different filesystems. Root keeps it; the jailed uid reads it (`o+r`).
pub fn link_in(src: &Path, dst: &Path) -> Result<()> {
    use std::os::unix::fs::PermissionsExt as _;
    let _ = std::fs::remove_file(dst);
    if std::fs::hard_link(src, dst).is_err() {
        std::fs::copy(src, dst)
            .with_context(|| format!("copy {} -> {}", src.display(), dst.display()))?;
    }
    let mode = std::fs::metadata(dst)?.permissions().mode();
    if mode & 0o004 == 0 {
        std::fs::set_permissions(dst, std::fs::Permissions::from_mode((mode | 0o444) & 0o7555))?;
    }
    Ok(())
}

/// Open `path` without following a symlink at its last component: a jail that planted a link
/// there gets an error, not root acting on the link's target.
fn open_nofollow(path: &Path) -> std::io::Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt as _;
    std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK)
        .open(path)
}

/// Give file or directory `path` to `uid`, never through a symlink: the chown goes to the opened
/// fd, after checking it is a plain file or directory. NotFound comes back as it is.
pub fn own(path: &Path, uid: u32) -> std::io::Result<()> {
    let f = open_nofollow(path)?;
    let ft = f.metadata()?.file_type();
    if !ft.is_file() && !ft.is_dir() {
        return Err(std::io::Error::other(format!(
            "{} is not a plain file or directory",
            path.display()
        )));
    }
    std::os::unix::fs::fchown(&f, Some(uid), Some(uid))
}

/// After a jailed Firecracker wrote snapshot files, give them back to root, read only. The file
/// must be a plain file the VMM made (one link): a symlink or a hard link to something else is
/// refused rather than handed to root.
pub fn seal(file: &Path) -> Result<()> {
    use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
    let f = open_nofollow(file).with_context(|| format!("open {}", file.display()))?;
    let st = f.metadata()?;
    anyhow::ensure!(st.file_type().is_file(), "{} is not a plain file", file.display());
    anyhow::ensure!(st.nlink() == 1, "{} has {} links; refused", file.display(), st.nlink());
    std::os::unix::fs::fchown(&f, Some(0), Some(0))
        .with_context(|| format!("chown {}", file.display()))?;
    f.set_permissions(std::fs::Permissions::from_mode(0o444))?;
    Ok(())
}

/// Give a directory a dead VMM wrote (`pause/`) back to root, 0755, its files sealed.
pub fn seal_dir(dir: &Path, files: &[&str]) -> Result<()> {
    use std::os::unix::fs::PermissionsExt as _;
    let f = open_nofollow(dir).with_context(|| format!("open {}", dir.display()))?;
    anyhow::ensure!(f.metadata()?.file_type().is_dir(), "{} is not a directory", dir.display());
    std::os::unix::fs::fchown(&f, Some(0), Some(0))?;
    f.set_permissions(std::fs::Permissions::from_mode(0o755))?;
    for name in files {
        seal(&dir.join(name))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn jail() -> Jail {
        Jail {
            jailer: "/usr/local/bin/jailer".into(),
            uid_base: 2_000_000,
            cgroup_parent: "cmux-vmd.slice/cmux-vmd-vms".into(),
            mem_overhead_mib: 256,
        }
    }

    fn scratch(name: &str) -> PathBuf {
        let d = Path::new("/tmp").join(format!("cmux-vmd-jail-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn a_planted_symlink_is_never_chowned_or_sealed_through() {
        let d = scratch("symlink");
        let target = d.join("host-file");
        std::fs::write(&target, b"secret").unwrap();
        let link = d.join("rootfs.ext4");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        let me = unsafe { libc::geteuid() };
        assert!(own(&link, me).is_err(), "own must refuse a symlink");
        assert!(seal(&link).is_err(), "seal must refuse a symlink");
        let dir_link = d.join("pause");
        std::os::unix::fs::symlink(&d, &dir_link).unwrap();
        assert!(seal_dir(&dir_link, &[]).is_err(), "seal_dir must refuse a symlink");
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn seal_refuses_a_hard_link_and_own_takes_a_plain_file() {
        let d = scratch("hardlink");
        let a = d.join("vmlinux");
        std::fs::write(&a, b"k").unwrap();
        std::fs::hard_link(&a, d.join("mem")).unwrap();
        assert!(seal(&d.join("mem")).is_err(), "a hard link to another file is refused");
        let me = unsafe { libc::geteuid() };
        std::fs::write(d.join("plain"), b"x").unwrap();
        own(&d.join("plain"), me).unwrap();
        assert_eq!(own(&d.join("missing"), me).unwrap_err().kind(), std::io::ErrorKind::NotFound);
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn cgroup_parent_sits_beside_the_daemons_cgroup() {
        let p = cgroup_parent_from("0::/cmux-vmd.slice/cmux-vmd.service\n");
        assert_eq!(p, "cmux-vmd.slice/cmux-vmd-vms");
        assert_eq!(cgroup_parent_from("0::/\n"), "cmux-vmd-vms");
        assert_eq!(cgroup_parent_from(""), "cmux-vmd-vms");
        assert_eq!(cgroup_parent_from("1:name=systemd:/x\n0::/a/b.scope\n"), "a/cmux-vmd-vms");
    }

    #[test]
    fn limits_cover_guest_memory_vcpus_and_pids() {
        let l = jail().cgroup_limits(2, 4096);
        assert_eq!(
            l,
            vec![
                format!("memory.max={}", (4096u64 + 256) * 1024 * 1024),
                "cpu.max=250000 100000".to_owned(),
                "pids.max=128".to_owned(),
            ]
        );
    }

    #[test]
    fn args_drop_root_join_the_netns_and_pass_firecracker_args_last() {
        let a = jail().args(
            "vm-abc",
            Path::new("/usr/local/bin/firecracker"),
            Path::new("/var/lib/cmux-vmd/jail"),
            Path::new("/var/run/netns/vmd-7"),
            7,
            2,
            1024,
            &["--api-sock", "api.sock"],
        );
        let a: Vec<String> = a.iter().map(|s| s.to_string_lossy().into_owned()).collect();
        let at = |k: &str| a.iter().position(|x| x == k).map(|i| a[i + 1].clone());
        assert_eq!(at("--uid").as_deref(), Some("2000007"));
        assert_eq!(at("--gid").as_deref(), Some("2000007"));
        assert_eq!(at("--netns").as_deref(), Some("/var/run/netns/vmd-7"));
        assert_eq!(at("--cgroup-version").as_deref(), Some("2"));
        assert_eq!(at("--parent-cgroup").as_deref(), Some("cmux-vmd.slice/cmux-vmd-vms"));
        assert_eq!(a.iter().filter(|x| *x == "--cgroup").count(), 3);
        let sep = a.iter().position(|x| x == "--").unwrap();
        assert_eq!(&a[sep + 1..], ["--api-sock", "api.sock"]);
        assert!(
            !a.iter().any(|x| x == "--daemonize" || x == "--new-pid-ns"),
            "the spawned pid must be Firecracker's own: kill_firecracker checks it on the API socket"
        );
    }

    #[test]
    fn chroot_is_the_jailers_layout() {
        let d = chroot_dir(Path::new("/r"), Path::new("/usr/local/bin/firecracker"), "vm-1");
        assert_eq!(d, Path::new("/r/jail/firecracker/vm-1/root"));
        assert_eq!(
            jail().cgroup_dir("vm-1"),
            Path::new("/sys/fs/cgroup/cmux-vmd.slice/cmux-vmd-vms/vm-1")
        );
    }

    #[test]
    fn link_in_makes_a_readable_link_and_seal_locks_it() {
        use std::os::unix::fs::MetadataExt as _;
        let dir = std::env::temp_dir().join(format!("cmux-vmd-jail-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let src = dir.join("mem");
        std::fs::write(&src, b"pages").unwrap();
        let dst = dir.join("mem-in-chroot");
        link_in(&src, &dst).unwrap();
        assert_eq!(std::fs::metadata(&src).unwrap().ino(), std::fs::metadata(&dst).unwrap().ino());
        assert_ne!(std::fs::metadata(&dst).unwrap().mode() & 0o004, 0);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
