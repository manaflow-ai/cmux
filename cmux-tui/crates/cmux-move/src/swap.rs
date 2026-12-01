//! The live mount swap: carry every mount on the volume onto the new filesystem, detach the old one
//! lazily, move the new one into place. Raw mount(2) calls, not util-linux: `mount --move`
//! canonicalizes its paths, and root cannot stat a FUSE mount made without `allow_other`.
//!
//! The pause is the window from making the volume private to restoring its propagation. Nothing is
//! frozen in it: processes keep their open files and working directories in the carried mounts
//! throughout (they are the same mounts, at a new place). A path lookup through the volume's root
//! during the window can miss.

use std::io;
use std::path::Path;
use std::time::Instant;

use crate::plan::Plan;

/// The mount calls a swap makes. The real one is [`Linux`]; tests fake it.
pub trait MountSys {
    fn make_private(&mut self, at: &Path) -> io::Result<()>;
    fn make_shared(&mut self, at: &Path) -> io::Result<()>;
    fn move_mount(&mut self, from: &Path, to: &Path) -> io::Result<()>;
    fn detach(&mut self, at: &Path) -> io::Result<()>;
    fn mkdir_all(&mut self, at: &Path) -> io::Result<()>;
}

#[derive(Clone, Debug, Default, PartialEq, serde::Serialize)]
pub struct Outcome {
    pub carried: usize,
    pub pause_ms: f64,
    pub rolled_back: bool,
    /// Set when the swap failed; what happened and how to recover.
    pub error: Option<String>,
}

/// Run a plan. A failure before the old volume is detached is rolled back: every carried mount goes
/// back to its old place. A failure after (the final move) cannot be: the old volume is gone, the
/// new one and every carried mount are intact at `plan.new`, and the error names the one call that
/// finishes it.
pub fn apply(plan: &Plan, sys: &mut dyn MountSys) -> Outcome {
    let mut out = Outcome::default();
    if !plan.ok() {
        out.error = Some(format!("refused: {}", plan.refusals.join("; ")));
        return out;
    }
    for p in &plan.missing {
        if let Err(e) = sys.mkdir_all(p) {
            out.error = Some(format!("mkdir {}: {e}", p.display()));
            return out;
        }
    }
    let t0 = Instant::now();
    // A mount under a shared parent cannot move.
    if let Err(e) = sys.make_private(&plan.mount) {
        out.error = Some(format!("make-private {}: {e}", plan.mount.display()));
        return out;
    }
    let restore = |sys: &mut dyn MountSys, out: &mut Outcome| {
        if plan.restore_shared {
            if let Err(e) = sys.make_shared(&plan.mount) {
                let prev = out.error.take().unwrap_or_default();
                out.error = Some(format!("{prev}; make-shared {}: {e}", plan.mount.display()));
            }
        }
    };
    let mut failed = None;
    for c in &plan.carry {
        if let Err(e) = sys.move_mount(&c.from, &c.to) {
            failed = Some(format!("move {} -> {}: {e}", c.from.display(), c.to.display()));
            break;
        }
        out.carried += 1;
    }
    if failed.is_none() {
        if let Err(e) = sys.detach(&plan.mount) {
            failed = Some(format!("detach {}: {e}", plan.mount.display()));
        }
    }
    if let Some(why) = failed {
        let mut lost = Vec::new();
        for c in plan.carry.iter().take(out.carried) {
            if let Err(e) = sys.move_mount(&c.to, &c.from) {
                lost.push(format!("{}: {e}", c.from.display()));
            }
        }
        out.rolled_back = true;
        out.error = Some(if lost.is_empty() {
            format!(
                "failed after {} of {} moves, rolled back: {why}",
                out.carried,
                plan.carry.len()
            )
        } else {
            format!(
                "failed after {} of {} moves: {why}; ROLLBACK FAILED for {} (still at their new place under {}): {}",
                out.carried,
                plan.carry.len(),
                lost.len(),
                plan.new.display(),
                lost.join(", ")
            )
        });
        restore(sys, &mut out);
        out.pause_ms = t0.elapsed().as_secs_f64() * 1e3;
        return out;
    }
    if let Err(e) = sys.move_mount(&plan.new, &plan.mount) {
        out.error = Some(format!(
            "the old volume is detached but the new one did not move into place: move {} -> {}: {e}; every carried mount is live under {}; finish with `mount --move {} {}`",
            plan.new.display(),
            plan.mount.display(),
            plan.new.display(),
            plan.new.display(),
            plan.mount.display()
        ));
        out.pause_ms = t0.elapsed().as_secs_f64() * 1e3;
        return out;
    }
    restore(sys, &mut out);
    out.pause_ms = t0.elapsed().as_secs_f64() * 1e3;
    out
}

/// mount(2) and umount2(2).
#[cfg(target_os = "linux")]
pub struct Linux;

#[cfg(target_os = "linux")]
impl Linux {
    fn mount(src: Option<&Path>, tgt: &Path, flags: libc::c_ulong) -> io::Result<()> {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        let c = |p: &Path| {
            CString::new(p.as_os_str().as_bytes())
                .map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))
        };
        let src = src.map(c).transpose()?;
        let tgt = c(tgt)?;
        // SAFETY: every pointer is a NUL-terminated string that outlives the call, or null.
        let r = unsafe {
            libc::mount(
                src.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
                tgt.as_ptr(),
                std::ptr::null(),
                flags,
                std::ptr::null(),
            )
        };
        if r == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
    }
}

#[cfg(target_os = "linux")]
impl MountSys for Linux {
    fn make_private(&mut self, at: &Path) -> io::Result<()> {
        Self::mount(None, at, libc::MS_PRIVATE)
    }
    fn make_shared(&mut self, at: &Path) -> io::Result<()> {
        Self::mount(None, at, libc::MS_SHARED)
    }
    fn move_mount(&mut self, from: &Path, to: &Path) -> io::Result<()> {
        Self::mount(Some(from), to, libc::MS_MOVE)
    }
    fn detach(&mut self, at: &Path) -> io::Result<()> {
        use std::os::unix::ffi::OsStrExt;
        let c = std::ffi::CString::new(at.as_os_str().as_bytes())
            .map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
        // SAFETY: a NUL-terminated string that outlives the call.
        let r = unsafe { libc::umount2(c.as_ptr(), libc::MNT_DETACH) };
        if r == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
    }
    fn mkdir_all(&mut self, at: &Path) -> io::Result<()> {
        std::fs::create_dir_all(at)
    }
}

#[cfg(test)]
#[path = "swap_tests.rs"]
mod tests;
