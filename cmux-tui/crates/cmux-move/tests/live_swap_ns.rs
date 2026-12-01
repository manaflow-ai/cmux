//! The live swap, for real, in a private mount namespace: a volume with N live mounts on it (tmpfs
//! stands in for the FUSE checkouts), one nested mount, a process with its cwd in one of them, an
//! open file in another, and a directory fd in a third. The volume is pre-copied onto a staged
//! filesystem and swapped; every one of them must keep working and the new filesystem must be the
//! volume. Prints the receipt (the PR's duress number: `CMUX_MOVE_NS_MOUNTS=150`, the default).
//!
//! It needs a mount namespace: root (`unshare(CLONE_NEWNS)`) or an unprivileged user namespace.
//! Where neither is allowed (Ubuntu's `apparmor_restrict_unprivileged_userns`) it says so and passes.
//! `harness = false`: unshare(CLONE_NEWUSER) needs a single-threaded process, and libtest's is not.

#[cfg(not(target_os = "linux"))]
fn main() {
    println!("live_swap_ns: skipped (Linux only)");
}

#[cfg(target_os = "linux")]
fn main() {
    linux::main();
}

#[cfg(target_os = "linux")]
mod linux {
    use std::ffi::CString;
    use std::fs;
    use std::io::Write;
    use std::os::fd::AsRawFd;
    use std::os::unix::ffi::OsStrExt;
    use std::path::{Path, PathBuf};
    use std::time::Instant;

    use cmux_move::copy::sync_tree;
    use cmux_move::mountinfo::read_self;
    use cmux_move::plan::{SwapRequest, plan};
    use cmux_move::receipt::Receipt;
    use cmux_move::swap::{Linux, apply};

    fn c(p: &Path) -> CString {
        CString::new(p.as_os_str().as_bytes()).expect("path")
    }

    fn mount(src: &str, tgt: &Path, fstype: Option<&str>, flags: libc::c_ulong) {
        let s = CString::new(src).expect("src");
        let f = fstype.map(|f| CString::new(f).expect("fstype"));
        // SAFETY: NUL-terminated strings that outlive the call, or null.
        let r = unsafe {
            libc::mount(
                s.as_ptr(),
                c(tgt).as_ptr(),
                f.as_ref().map_or(std::ptr::null(), |f| f.as_ptr()),
                flags,
                std::ptr::null(),
            )
        };
        assert_eq!(r, 0, "mount {src} at {}: {}", tgt.display(), std::io::Error::last_os_error());
    }

    fn tmpfs(name: &str, at: &Path) {
        fs::create_dir_all(at).expect("mkdir");
        mount(name, at, Some("tmpfs"), 0);
    }

    fn enter_namespace() -> Result<(), String> {
        // SAFETY: plain syscalls on a single-threaded process.
        unsafe {
            if libc::geteuid() == 0 {
                if libc::unshare(libc::CLONE_NEWNS) != 0 {
                    return Err(format!("unshare(NEWNS): {}", std::io::Error::last_os_error()));
                }
                return Ok(());
            }
            let (uid, gid) = (libc::geteuid(), libc::getegid());
            if libc::unshare(libc::CLONE_NEWUSER | libc::CLONE_NEWNS) != 0 {
                return Err(format!("unshare(NEWUSER|NEWNS): {}", std::io::Error::last_os_error()));
            }
            let w = |p: &str, s: String| fs::write(p, s).map_err(|e| format!("{p}: {e}"));
            w("/proc/self/setgroups", "deny".into())?;
            w("/proc/self/uid_map", format!("0 {uid} 1"))?;
            w("/proc/self/gid_map", format!("0 {gid} 1"))?;
        }
        Ok(())
    }

    pub fn main() {
        let n: usize =
            std::env::var("CMUX_MOVE_NS_MOUNTS").ok().and_then(|v| v.parse().ok()).unwrap_or(150);
        let host_tmp = std::env::temp_dir().join(format!("cmux-move-ns-{}", std::process::id()));
        fs::create_dir_all(&host_tmp).expect("tmp");
        if let Err(why) = enter_namespace() {
            println!("live_swap_ns: skipped (no mount namespace here: {why})");
            let _ = fs::remove_dir(&host_tmp);
            return;
        }
        // Nothing below leaks out: everything is in this namespace's private tree.
        mount("none", Path::new("/"), None, libc::MS_REC | libc::MS_PRIVATE);
        let base = host_tmp.clone();
        tmpfs("base", &base);
        let vol = base.join("lane-data");
        let stage = base.join("stage");
        let new = stage.join("new");
        tmpfs("old-volume", &vol);
        mount("none", &vol, None, libc::MS_SHARED);
        tmpfs("stage", &stage);
        tmpfs("new-volume", &new);
        fs::write(vol.join("on-the-volume"), "old").expect("write");
        for i in 0..n {
            let at = vol.join(format!("checkouts/lane {i}"));
            tmpfs(&format!("checkout-{i}"), &at);
            fs::write(at.join("README"), format!("lane {i}")).expect("write");
        }
        let lane = |i: usize| vol.join(format!("checkouts/lane {i}"));
        tmpfs("nested", &lane(0).join("inner"));
        fs::write(lane(0).join("inner/x"), "nested").expect("write");

        // A wt-overlay checkout whose upper and work dirs are on the volume itself (ovh-3's 104): it
        // is carried pinned, and keeps working on the detached old volume.
        let ov = vol.join("checkouts/overlay lane");
        let (lower, upper, work) =
            (base.join("lower"), vol.join(".wt-overlay/o/u"), vol.join(".wt-overlay/o/w"));
        for d in [&ov, &lower, &upper, &work] {
            fs::create_dir_all(d).expect("mkdir");
        }
        fs::write(lower.join("tracked"), "from lower").expect("write");
        let opts = CString::new(format!(
            "lowerdir={},upperdir={},workdir={}",
            lower.display(),
            upper.display(),
            work.display()
        ))
        .expect("opts");
        let ovl = CString::new("overlay").expect("overlay");
        // SAFETY: NUL-terminated strings that outlive the call.
        let r = unsafe {
            libc::mount(ovl.as_ptr(), c(&ov).as_ptr(), ovl.as_ptr(), 0, opts.as_ptr().cast())
        };
        let overlay = r == 0;
        if overlay {
            fs::write(ov.join("edit"), "before").expect("overlay write");
        } else {
            println!(
                "live_swap_ns: no overlay here ({}); that case is skipped",
                std::io::Error::last_os_error()
            );
        }

        // Live use: a directory fd, an open file, a process's cwd.
        let dir = fs::File::open(lane(1)).expect("dir fd");
        let mut log = fs::File::create(lane(2).join("log")).expect("log");
        log.write_all(b"before\n").expect("log");
        let child = std::process::Command::new("sh")
            .arg("-c")
            .arg("sleep 0.5; echo alive > during")
            .current_dir(lane(3))
            .spawn()
            .expect("sh");

        let t0 = Instant::now();
        let req = SwapRequest {
            mount: vol.clone(),
            new: new.clone(),
            expect_source: Some("old-volume".into()),
            allow_fstypes: vec!["tmpfs".into(), "overlay".into()],
            create_mountpoints: true,
            refuse_pinned: false,
        };
        let pre = plan(&read_self().expect("mountinfo"), &req, &|p| p.is_dir());
        assert!(pre.ok(), "{:?}", pre.refusals);
        let copy = sync_tree(&vol, &new, &pre.copy_skip).expect("pre-copy");
        fs::write(vol.join("written-after-pass-1"), "late").expect("write");
        let delta = sync_tree(&vol, &new, &pre.copy_skip).expect("delta");
        let p = plan(&read_self().expect("mountinfo"), &req, &|p| p.is_dir());
        let outcome = apply(&p, &mut Linux);
        let receipt = Receipt::new(&p, false, copy, delta, &outcome, t0.elapsed().as_secs_f64());
        println!("{}", serde_json::to_string(&receipt).expect("json"));
        assert!(receipt.ok, "{receipt:?}");
        assert_eq!(receipt.mounts_carried, n + usize::from(overlay));
        assert_eq!(receipt.pinned_old_fs_mounts, usize::from(overlay));
        assert_eq!(receipt.mounts_riding, 1);
        assert_eq!(delta.files, 1, "the delta copies only what changed: {delta:?}");

        // The new filesystem is the volume, shared again, and holds what the old one held.
        let after = read_self().expect("mountinfo");
        let top = after.iter().rev().find(|m| m.mount_point == vol).expect("volume");
        assert_eq!(top.source, "new-volume");
        assert_eq!(top.propagation, cmux_move::Propagation::Shared);
        assert_eq!(fs::read_to_string(vol.join("on-the-volume")).expect("read"), "old");
        assert_eq!(fs::read_to_string(vol.join("written-after-pass-1")).expect("read"), "late");
        // Every live mount came along, at the same path.
        for i in 0..n {
            assert_eq!(
                fs::read_to_string(lane(i).join("README")).expect("readme"),
                format!("lane {i}")
            );
        }
        assert_eq!(fs::read_to_string(lane(0).join("inner/x")).expect("nested"), "nested");
        if overlay {
            assert_eq!(fs::read_to_string(ov.join("tracked")).expect("lower"), "from lower");
            assert_eq!(fs::read_to_string(ov.join("edit")).expect("edit"), "before");
            fs::write(ov.join("edit"), "after").expect("overlay write after the swap");
            assert_eq!(fs::read_to_string(ov.join("edit")).expect("edit"), "after");
        }
        // The live users never noticed.
        let name = CString::new("via-dir-fd").expect("name");
        // SAFETY: a valid directory fd and a NUL-terminated name.
        let fd = unsafe {
            libc::openat(dir.as_raw_fd(), name.as_ptr(), libc::O_CREAT | libc::O_WRONLY, 0o644)
        };
        assert!(fd >= 0, "openat: {}", std::io::Error::last_os_error());
        // SAFETY: fd was just opened above.
        unsafe { libc::close(fd) };
        assert!(lane(1).join("via-dir-fd").exists());
        log.write_all(b"after\n").expect("log");
        drop(log);
        assert_eq!(fs::read_to_string(lane(2).join("log")).expect("log"), "before\nafter\n");
        let st = child.wait_with_output().expect("wait");
        assert!(st.status.success());
        assert_eq!(fs::read_to_string(lane(3).join("during")).expect("during"), "alive\n");
        println!(
            "live_swap_ns: ok: {n} mounts carried, pause {:.2} ms, copy {:.1} ms, delta {:.1} ms",
            receipt.pause_ms, copy.ms, delta.ms
        );
        drop(dir);
        // SAFETY: a NUL-terminated path.
        unsafe { libc::umount2(c(&base).as_ptr(), libc::MNT_DETACH) };
        let _ = fs::remove_dir(PathBuf::from(&host_tmp));
    }
}
