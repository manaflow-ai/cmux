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

/// Put read-only `src` into a chroot at `dst`: a hard link (shared pages, no copy) when `src`
/// is already world readable, else a copy. Root keeps it; the jailed uid reads it (`o+r`). A hard
/// link shares its inode with `src`, so a link is never chmodded: that would change the image's
/// own file.
pub fn link_in(src: &Path, dst: &Path) -> Result<()> {
    use std::os::unix::fs::PermissionsExt as _;
    let _ = std::fs::remove_file(dst);
    let readable = std::fs::metadata(src)
        .with_context(|| format!("stat {}", src.display()))?
        .permissions()
        .mode()
        & 0o004
        != 0;
    if readable && std::fs::hard_link(src, dst).is_ok() {
        return Ok(());
    }
    std::fs::copy(src, dst)
        .with_context(|| format!("copy {} -> {}", src.display(), dst.display()))?;
    let mode = std::fs::metadata(dst)?.permissions().mode();
    std::fs::set_permissions(dst, std::fs::Permissions::from_mode((mode | 0o444) & 0o7555))?;
    Ok(())
}

/// Copy a file a jailed Firecracker wrote (`src`, in its chroot) to a new root-owned file `dst`,
/// read only. The source must be a plain file with one link, opened without following a symlink,
/// so a jail can't make root copy a host file. The copy is a new inode the VMM has no fd to, so a
/// VMM still alive (a live snapshot) can't change it after this returns. A reflink when the
/// filesystem has them (no data copied), else a sparse copy; either works across filesystems.
pub fn copy_out(src: &Path, dst: &Path) -> Result<()> {
    use std::os::unix::fs::{MetadataExt as _, OpenOptionsExt as _, PermissionsExt as _};
    let from = open_nofollow(src).with_context(|| format!("open {}", src.display()))?;
    let st = from.metadata()?;
    anyhow::ensure!(st.file_type().is_file(), "{} is not a plain file", src.display());
    anyhow::ensure!(st.nlink() == 1, "{} has {} links; refused", src.display(), st.nlink());
    let _ = std::fs::remove_file(dst);
    let to = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_CLOEXEC)
        .open(dst)
        .with_context(|| format!("create {}", dst.display()))?;
    let copied = clone_or_copy(&from, &to, st.len());
    if let Err(e) = copied {
        let _ = std::fs::remove_file(dst);
        return Err(e.context(format!("copy {} -> {}", src.display(), dst.display())));
    }
    to.set_permissions(std::fs::Permissions::from_mode(0o444))?;
    Ok(())
}

#[cfg(target_os = "linux")]
fn clone_or_copy(from: &std::fs::File, to: &std::fs::File, len: u64) -> Result<()> {
    use std::os::fd::AsRawFd as _;
    // SAFETY: FICLONE takes the source fd as its argument; both fds are open for this call.
    if unsafe { libc::ioctl(to.as_raw_fd(), libc::FICLONE as _, from.as_raw_fd()) } == 0 {
        return Ok(());
    }
    to.set_len(len)?;
    let mut off: i64 = 0;
    let end = i64::try_from(len)?;
    while off < end {
        // SAFETY: plain lseek on an open fd.
        let data = unsafe { libc::lseek(from.as_raw_fd(), off, libc::SEEK_DATA) };
        if data < 0 {
            break; // ENXIO: only a hole is left, already there from set_len.
        }
        // SAFETY: as above.
        let hole = unsafe { libc::lseek(from.as_raw_fd(), data, libc::SEEK_HOLE) }.min(end);
        let (mut i, mut o) = (data, data);
        while i < hole {
            let want = usize::try_from(hole - i)?;
            // SAFETY: copy_file_range between two open fds with offsets we own.
            let n = unsafe {
                libc::copy_file_range(from.as_raw_fd(), &mut i, to.as_raw_fd(), &mut o, want, 0)
            };
            anyhow::ensure!(n > 0, "copy_file_range: {}", std::io::Error::last_os_error());
        }
        off = hole;
    }
    Ok(())
}

/// FICLONE and copy_file_range are Linux's; a host build elsewhere (a Mac's clippy) copies.
#[cfg(not(target_os = "linux"))]
fn clone_or_copy(from: &std::fs::File, to: &std::fs::File, len: u64) -> Result<()> {
    to.set_len(0)?;
    let copied = std::io::copy(&mut &*from, &mut &*to)?;
    anyhow::ensure!(copied == len, "copied {copied} of {len} bytes");
    Ok(())
}

/// What the jailer creates in a chroot on every start, refusing to start (EEXIST) when one is
/// already there: its device nodes (`/dev/kvm`, `/dev/net/tun`, `/dev/userfaultfd`, `/dev/urandom`)
/// and `/firecracker.pid`. The second start in a chroot, a resume from disk, needs them gone.
const JAILER_LEFTOVERS: [&str; 2] = ["dev", "firecracker.pid"];

/// Drop the jailer's per-start leftovers in chroot `dir` ([`JAILER_LEFTOVERS`]). Neither
/// `remove_dir_all` nor `remove_file` follows a symlink, so one planted there removes only itself.
pub fn clear_jailer_leftovers(dir: &Path) -> std::io::Result<()> {
    for name in JAILER_LEFTOVERS {
        let p = dir.join(name);
        let r = match std::fs::symlink_metadata(&p) {
            Ok(m) if m.is_dir() => std::fs::remove_dir_all(&p),
            Ok(_) => std::fs::remove_file(&p),
            Err(e) => Err(e),
        };
        match r {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
            _ => {}
        }
    }
    Ok(())
}

/// A host path in a machine's chroot `dir` as its jailed Firecracker names it (relative to its
/// `/`). A path outside the chroot comes back as it is.
pub fn fc_path(dir: &Path, host_path: &Path) -> PathBuf {
    host_path.strip_prefix(dir).map(Path::to_path_buf).unwrap_or_else(|_| host_path.to_path_buf())
}

/// `<root>/jail-meta/<id>.held`: the slot of a deleted machine whose cgroup outlived it. Its uid
/// stays off other machines until the cgroup is gone, across a daemon restart too.
fn hold_path(root: &Path, id: &str) -> PathBuf {
    meta_dir(root).join(format!("{id}.held"))
}

pub fn write_hold(root: &Path, id: &str, slot: u16) {
    let _ = std::fs::create_dir_all(meta_dir(root));
    if let Err(e) = std::fs::write(hold_path(root, id), slot.to_string()) {
        eprintln!("cmux-vmd: recording held slot {slot} of {id}: {e}");
    }
}

pub fn clear_hold(root: &Path, id: &str) {
    let _ = std::fs::remove_file(hold_path(root, id));
}

/// Every held slot: `(machine id, slot)`.
pub fn holds(root: &Path) -> Vec<(String, u16)> {
    let Ok(rd) = std::fs::read_dir(meta_dir(root)) else { return Vec::new() };
    rd.flatten()
        .filter_map(|e| {
            let name = e.file_name().into_string().ok()?;
            let id = name.strip_suffix(".held")?.to_owned();
            let slot = std::fs::read_to_string(e.path()).ok()?.trim().parse().ok()?;
            Some((id, slot))
        })
        .collect()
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
    fn clear_jailer_leftovers_drops_dev_and_pid_file_and_nothing_else() {
        let dir = std::env::temp_dir().join(format!("vmd-clear-dev-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("dev/net")).unwrap();
        std::fs::write(dir.join("dev/net/tun"), b"").unwrap();
        std::fs::write(dir.join("firecracker.pid"), b"1234").unwrap();
        std::fs::write(dir.join("rootfs.ext4"), b"disk").unwrap();
        std::fs::create_dir_all(dir.join("pause")).unwrap();
        std::fs::write(dir.join("pause/mem"), b"snap").unwrap();
        let outside = dir.with_extension("outside");
        std::fs::write(&outside, b"keep").unwrap();
        clear_jailer_leftovers(&dir).unwrap();
        assert!(!dir.join("dev").exists());
        assert!(!dir.join("firecracker.pid").exists());
        assert_eq!(std::fs::read(dir.join("rootfs.ext4")).unwrap(), b"disk");
        assert_eq!(std::fs::read(dir.join("pause/mem")).unwrap(), b"snap");
        // A planted symlink is removed itself; its target stays.
        std::os::unix::fs::symlink(&outside, dir.join("firecracker.pid")).unwrap();
        clear_jailer_leftovers(&dir).unwrap();
        assert_eq!(std::fs::read(&outside).unwrap(), b"keep");
        clear_jailer_leftovers(&dir).unwrap();
        std::fs::remove_file(&outside).unwrap();
        std::fs::remove_dir_all(&dir).unwrap();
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
    fn link_in_links_a_readable_file_and_copies_a_private_one() {
        use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
        let dir = scratch("link-in");
        let src = dir.join("vmlinux");
        std::fs::write(&src, b"kernel").unwrap();
        std::fs::set_permissions(&src, std::fs::Permissions::from_mode(0o644)).unwrap();
        let dst = dir.join("vmlinux-in-chroot");
        link_in(&src, &dst).unwrap();
        assert_eq!(std::fs::metadata(&src).unwrap().ino(), std::fs::metadata(&dst).unwrap().ino());
        let private = dir.join("private");
        std::fs::write(&private, b"k").unwrap();
        std::fs::set_permissions(&private, std::fs::Permissions::from_mode(0o600)).unwrap();
        let dst2 = dir.join("private-in-chroot");
        link_in(&private, &dst2).unwrap();
        let (s, d) = (std::fs::metadata(&private).unwrap(), std::fs::metadata(&dst2).unwrap());
        assert_eq!(s.mode() & 0o777, 0o600, "the image's own file keeps its mode");
        assert_ne!(s.ino(), d.ino(), "a private file is copied, never linked and chmodded");
        assert_ne!(d.mode() & 0o004, 0);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn copy_out_makes_a_new_read_only_inode_and_refuses_links() {
        use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
        let dir = scratch("copy-out");
        let src = dir.join("mem");
        let f = std::fs::File::create(&src).unwrap();
        f.set_len(8 << 20).unwrap();
        drop(f);
        std::fs::write(dir.join("head"), b"x").unwrap();
        let dst = dir.join("snap-mem");
        copy_out(&src, &dst).unwrap();
        let (s, d) = (std::fs::metadata(&src).unwrap(), std::fs::metadata(&dst).unwrap());
        assert_ne!(s.ino(), d.ino(), "the VMM's fd can't reach the copy");
        assert_eq!(d.len(), 8 << 20);
        assert_eq!(d.permissions().mode() & 0o777, 0o444);
        std::os::unix::fs::symlink(dir.join("head"), dir.join("link")).unwrap();
        assert!(copy_out(&dir.join("link"), &dir.join("out2")).is_err(), "symlink refused");
        std::fs::hard_link(dir.join("head"), dir.join("hard")).unwrap();
        assert!(copy_out(&dir.join("hard"), &dir.join("out3")).is_err(), "hard link refused");
        assert!(!dir.join("out3").exists());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn fc_path_is_chroot_relative_and_the_chroot_sits_in_machines_base() {
        let fc = Path::new("/usr/local/bin/firecracker");
        let dir = chroot_dir(Path::new("/r"), fc, "vm-1");
        assert_eq!(fc_path(&dir, &dir.join("pause.next/mem")), Path::new("pause.next/mem"));
        assert_eq!(fc_path(&dir, Path::new("/elsewhere/vmlinux")), Path::new("/elsewhere/vmlinux"));
        // Reattach walks machines_base and takes `<entry>/root` as each machine's directory.
        assert_eq!(machines_base(Path::new("/r"), fc).join("vm-1").join("root"), dir);
        assert_eq!(meta_dir(Path::new("/r")), Path::new("/r/jail-meta"));
    }

    #[test]
    fn a_held_slot_survives_until_cleared() {
        let root = scratch("holds");
        assert!(holds(&root).is_empty());
        write_hold(&root, "vm-1", 7);
        std::fs::write(meta_dir(&root).join("vm-2.json"), b"{}").unwrap();
        assert_eq!(holds(&root), vec![("vm-1".to_owned(), 7)]);
        clear_hold(&root, "vm-1");
        assert!(holds(&root).is_empty());
        std::fs::remove_dir_all(&root).unwrap();
    }

    /// Root only (the jail's chowns need it); a plain `cargo test` skips it.
    #[test]
    fn as_root_seal_gives_a_file_to_root_read_only() {
        use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
        if unsafe { libc::geteuid() } != 0 {
            return;
        }
        let dir = scratch("seal-root");
        let f = dir.join("vmstate");
        std::fs::write(&f, b"s").unwrap();
        own(&f, 2_000_001).unwrap();
        assert_eq!(std::fs::metadata(&f).unwrap().uid(), 2_000_001);
        seal(&f).unwrap();
        let m = std::fs::metadata(&f).unwrap();
        assert_eq!((m.uid(), m.gid(), m.permissions().mode() & 0o777), (0, 0, 0o444));
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
