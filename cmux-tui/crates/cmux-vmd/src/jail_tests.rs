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
