//! macOS side of an agent's own app copy ([`crate::app_copy`]).
//!
//! A copy of `/Applications/X.app` is made once per app version as a
//! template: a copy-on-write clone (`clonefile`, no data copied on APFS),
//! its own app id, signed again ad hoc (the clone's changed Info.plist
//! no longer matches the original signature). Each agent's copy clones the
//! template, takes an id of its own (`<app id>.agentcopy<n>`) and re-signs
//! the outer bundle only, which takes a moment, not the seconds a full
//! signing of a large app does.
//!
//! The copy starts from its executable with a home folder of its own
//! (`HOME`, `CFFIXED_USER_HOME`, `TMPDIR`), so its settings, caches and
//! saved state are its own and the person's are never read or written. It
//! runs in a process group that is killed when this worker ends, however it
//! ends ([`cmux_process::Command::spawn_owned`]).
//!
//! A pause sends SIGSTOP to the copy's process and every descendant (the
//! app's helpers), not to the group: the group's watchdog keeps running, so
//! a worker that dies while a copy is paused still takes the copy with it.
//!
//! Everything lives under one folder (the worker's state folder,
//! `app-copies/`); a copy's folder is removed when it ends, and on start the
//! folders an earlier worker left are removed (their processes were
//! killed with that worker's group).

use std::collections::{HashMap, HashSet};
use std::ffi::CString;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{Duration, Instant};

use crate::app_copy::{CopyHost, CopyProc};
use crate::desktop::{App, DResult, DesktopError};

use super::workspace;

/// How long a copy has to register with the window server after it starts.
const START_WAIT: Duration = Duration::from_secs(20);
/// How long a quitting copy has before it is killed.
const QUIT_GRACE: Duration = Duration::from_secs(2);
/// Bound on each helper command (clone, Info.plist edit, signing).
const TOOL_TIMEOUT: Duration = Duration::from_secs(120);
/// The app id suffix of a copy (letters and digits only: app ids allow
/// letters, digits, `-` and `.`).
const ID_SUFFIX: &str = "agentcopy";

unsafe extern "C" {
    fn clonefile(src: *const libc::c_char, dst: *const libc::c_char, flags: u32) -> libc::c_int;
    fn proc_listchildpids(
        ppid: libc::pid_t,
        buffer: *mut libc::c_void,
        size: libc::c_int,
    ) -> libc::c_int;
    fn proc_pidpath(pid: libc::c_int, buffer: *mut libc::c_void, size: u32) -> libc::c_int;
}

struct Running {
    child: cmux_process::OwnedChild,
    dir: PathBuf,
}

pub struct MacCopyHost {
    root: PathBuf,
    next: AtomicU32,
    /// Making a template is one at a time (two agents asking for the same app
    /// at once make it once).
    templates: Mutex<()>,
    running: Mutex<HashMap<u32, Running>>,
}

impl MacCopyHost {
    /// `state_dir`: the worker's state folder (the copies live in
    /// `app-copies/` under it); `None`: a folder of this user's in the
    /// temporary folder.
    pub fn new(state_dir: Option<&Path>) -> Self {
        let root = match state_dir {
            Some(dir) => dir.join("app-copies"),
            // SAFETY: plain syscall.
            None => std::env::temp_dir()
                .join(format!("cmux-cu-app-copies-{}", unsafe { libc::getuid() })),
        };
        let host = Self {
            root,
            next: AtomicU32::new(1),
            templates: Mutex::new(()),
            running: Mutex::new(HashMap::new()),
        };
        host.reclaim();
        host
    }

    fn copies_dir(&self) -> PathBuf {
        self.root.join("copies")
    }

    /// Removes the copies an earlier worker left (its group took their
    /// processes; a copy still running from one is ended first).
    fn reclaim(&self) {
        let Ok(entries) = std::fs::read_dir(self.copies_dir()) else { return };
        for entry in entries.flatten() {
            let dir = entry.path();
            if let Some(pid) = std::fs::read_to_string(dir.join("pid"))
                .ok()
                .and_then(|s| s.trim().parse::<i32>().ok())
                && pid_runs_from(pid, &dir)
            {
                let pids = tree(pid);
                signal_all(&pids, libc::SIGCONT);
                signal_all(&pids, libc::SIGKILL);
            }
            unregister(&dir);
            remove_copy_dir(&dir);
        }
        let _ = std::fs::remove_dir_all(self.root.join("templates.tmp"));
    }

    /// The template of the app at `source`: made once per app version.
    fn template(&self, app_id: &str, source: &Path) -> DResult<PathBuf> {
        let _one = self.templates.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let stamp = std::fs::metadata(source.join("Contents/Info.plist"))
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let key = format!("{:016x}", fnv(&format!("{}\0{stamp}", source.display())));
        let name = source.file_name().map(|n| n.to_os_string()).unwrap_or_else(|| "App.app".into());
        let done = self.root.join("templates").join(&key).join(&name);
        if done.join("Contents/Info.plist").exists() {
            return Ok(done);
        }
        let scratch = self.root.join("templates.tmp").join(&key);
        let _ = std::fs::remove_dir_all(&scratch);
        create_dir(&scratch)?;
        let bundle = scratch.join(&name);
        clone_tree(source, &bundle)?;
        set_bundle_id(&bundle, &format!("{app_id}.{ID_SUFFIX}"))?;
        run_tool("/usr/bin/codesign", &["--force", "--deep", "--sign", "-"], &bundle)?;
        let parent = done.parent().map(Path::to_path_buf).unwrap_or_default();
        let _ = std::fs::remove_dir_all(&parent);
        create_dir(parent.parent().unwrap_or(&self.root))?;
        std::fs::rename(&scratch, &parent)
            .map_err(|e| DesktopError::Failed(format!("could not keep the app's template: {e}")))?;
        Ok(done)
    }
}

impl CopyHost for MacCopyHost {
    fn start(&self, app_id: &str) -> DResult<CopyProc> {
        super::refuse_if_locked("starting an app copy")?;
        let source = workspace::bundle_path(app_id).ok_or_else(|| {
            DesktopError::TargetNotFound(format!("no installed app has the bundle id {app_id}"))
        })?;
        let template = self.template(app_id, &source)?;
        let n = format!("{}x{}", std::process::id(), self.next.fetch_add(1, Ordering::SeqCst));
        let dir = self.copies_dir().join(&n);
        let made = (|| {
            create_dir(&dir)?;
            let bundle = dir.join(template.file_name().unwrap_or_default());
            clone_tree(&template, &bundle)?;
            let copy_id = format!("{app_id}.{ID_SUFFIX}{n}");
            set_bundle_id(&bundle, &copy_id)?;
            run_tool("/usr/bin/codesign", &["--force", "--sign", "-"], &bundle)?;
            let home = dir.join("home");
            create_dir(&home.join("tmp"))?;
            let exe = executable_of(&bundle)?;
            let child = cmux_process::Command::new(&exe)
                .env("HOME", &home)
                .env("CFFIXED_USER_HOME", &home)
                .env("TMPDIR", home.join("tmp"))
                .stdin(cmux_process::Stdio::null())
                .stdout(cmux_process::Stdio::null())
                .stderr(cmux_process::Stdio::null())
                .disclaim_responsibility()
                .spawn_owned()
                .map_err(|e| {
                    DesktopError::Failed(format!("could not start {app_id}'s copy: {e}"))
                })?;
            let pid = child.id();
            let _ = std::fs::write(dir.join("pid"), pid.to_string());
            Ok::<_, DesktopError>((child, pid, copy_id))
        })();
        let (mut child, pid, copy_id) = match made {
            Ok(m) => m,
            Err(e) => {
                remove_copy_dir(&dir);
                return Err(e);
            }
        };
        // Started once the window server knows it (its windows can be listed).
        let end = Instant::now() + START_WAIT;
        let running = loop {
            if let Some(app) = workspace::app_for_pid(pid as i32) {
                break Some(app);
            }
            if !matches!(child.try_wait(), Ok(None)) || Instant::now() >= end {
                break None;
            }
            std::thread::sleep(Duration::from_millis(50));
        };
        let Some(running) = running else {
            child.shutdown(QUIT_GRACE);
            drop(child);
            remove_copy_dir(&dir);
            return Err(DesktopError::Failed(format!(
                "{app_id}'s copy did not start within {} s",
                START_WAIT.as_secs()
            )));
        };
        let app = App {
            id: copy_id,
            name: running.name.clone(),
            pid,
            frontmost: running.active,
            hidden: running.hidden,
        };
        let key = n.clone();
        self.running
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert(pid, Running { child, dir });
        Ok(CopyProc { app, original: app_id.to_string(), key })
    }

    fn pause(&self, copy: &CopyProc) -> bool {
        if !self.owns(copy) {
            return false;
        }
        signal_all(&tree(copy.app.pid as i32), libc::SIGSTOP)
    }

    fn resume(&self, copy: &CopyProc) -> bool {
        if !self.owns(copy) {
            return false;
        }
        signal_all(&tree(copy.app.pid as i32), libc::SIGCONT)
    }

    fn alive(&self, copy: &CopyProc) -> bool {
        let mut running = self.running.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        running.get_mut(&copy.app.pid).is_some_and(|r| matches!(r.child.try_wait(), Ok(None)))
    }

    fn end(&self, copy: &CopyProc) {
        let Some(mut run) = self
            .running
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(&copy.app.pid)
        else {
            return;
        };
        let pids = tree(copy.app.pid as i32);
        signal_all(&pids, libc::SIGCONT);
        run.child.shutdown(QUIT_GRACE);
        // A helper that left the group.
        signal_all(&pids, libc::SIGKILL);
        drop(run.child);
        unregister(&run.dir);
        remove_copy_dir(&run.dir);
    }
}

impl MacCopyHost {
    /// Signals only reach a copy this host started and has not reaped (its
    /// pid cannot name another process).
    fn owns(&self, copy: &CopyProc) -> bool {
        let mut running = self.running.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        running.get_mut(&copy.app.pid).is_some_and(|r| matches!(r.child.try_wait(), Ok(None)))
    }
}

/// `pid` and every descendant, parents first.
fn tree(pid: i32) -> Vec<i32> {
    let mut out = vec![pid];
    let mut seen: HashSet<i32> = HashSet::from([pid]);
    let mut i = 0;
    while i < out.len() && out.len() < 4096 {
        for child in children(out[i]) {
            if seen.insert(child) {
                out.push(child);
            }
        }
        i += 1;
    }
    out
}

fn children(pid: i32) -> Vec<i32> {
    let mut buf = vec![0i32; 256];
    // SAFETY: the buffer holds buf.len() pids; the call writes at most `size` bytes.
    let n = unsafe {
        proc_listchildpids(
            pid,
            buf.as_mut_ptr().cast(),
            (buf.len() * std::mem::size_of::<i32>()) as libc::c_int,
        )
    };
    if n <= 0 {
        return Vec::new();
    }
    // It answers a count of pids (not bytes) on current systems; bounded by the buffer either way.
    buf.truncate((n as usize).min(buf.len()));
    buf.retain(|p| *p > 0);
    buf
}

fn signal_all(pids: &[i32], signal: i32) -> bool {
    let mut all = true;
    for &pid in pids {
        // SAFETY: plain syscall; the pids are this copy's tree.
        all &= unsafe { libc::kill(pid, signal) } == 0;
    }
    all
}

/// Whether `pid`'s executable is inside `dir` (a leftover copy's own process,
/// never a process that reused its pid).
fn pid_runs_from(pid: i32, dir: &Path) -> bool {
    let mut buf = vec![0u8; 4096];
    // SAFETY: the buffer holds buf.len() bytes.
    let n = unsafe { proc_pidpath(pid, buf.as_mut_ptr().cast(), buf.len() as u32) };
    if n <= 0 {
        return false;
    }
    buf.truncate(n as usize);
    Path::new(std::ffi::OsStr::from_bytes(&buf)).starts_with(dir)
}

fn create_dir(dir: &Path) -> DResult<()> {
    use std::os::unix::fs::DirBuilderExt;
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)
        .map_err(|e| DesktopError::Failed(format!("could not make {}: {e}", dir.display())))
}

fn c_path(p: &Path) -> DResult<CString> {
    CString::new(p.as_os_str().as_bytes())
        .map_err(|_| DesktopError::Failed(format!("bad path {}", p.display())))
}

/// A copy-on-write clone of a folder tree (APFS); a plain copy where the
/// volume cannot clone.
fn clone_tree(src: &Path, dst: &Path) -> DResult<()> {
    let (s, d) = (c_path(src)?, c_path(dst)?);
    // SAFETY: two NUL-terminated paths; flags 0 follows no special rule.
    if unsafe { clonefile(s.as_ptr(), d.as_ptr(), 0) } == 0 {
        return Ok(());
    }
    let src_s = src.to_string_lossy().into_owned();
    let dst_s = dst.to_string_lossy().into_owned();
    run_cmd("/bin/cp", &["-R", &src_s, &dst_s])
}

fn set_bundle_id(bundle: &Path, id: &str) -> DResult<()> {
    let plist = bundle.join("Contents/Info.plist");
    let set = format!("Set :CFBundleIdentifier {id}");
    run_cmd("/usr/libexec/PlistBuddy", &["-c", &set, &plist.to_string_lossy()])
}

fn executable_of(bundle: &Path) -> DResult<PathBuf> {
    let plist = bundle.join("Contents/Info.plist");
    let out = cmux_process::Command::new("/usr/libexec/PlistBuddy")
        .args(["-c", "Print :CFBundleExecutable"])
        .arg(&plist)
        .stdin(cmux_process::Stdio::null())
        .output()
        .map_err(|e| DesktopError::Failed(format!("could not read {}: {e}", plist.display())))?;
    let name = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if !out.status.success() || name.is_empty() || name.contains('/') {
        return Err(DesktopError::Failed(format!("{} names no executable", plist.display())));
    }
    Ok(bundle.join("Contents/MacOS").join(name))
}

fn run_tool(program: &str, args: &[&str], bundle: &Path) -> DResult<()> {
    let path = bundle.to_string_lossy().into_owned();
    let mut all: Vec<&str> = args.to_vec();
    all.push(&path);
    run_cmd(program, &all)
}

/// Runs a helper command, bounded by [`TOOL_TIMEOUT`].
fn run_cmd(program: &str, args: &[&str]) -> DResult<()> {
    let mut child = cmux_process::Command::new(program)
        .args(args)
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        .spawn_owned()
        .map_err(|e| DesktopError::Failed(format!("could not run {program}: {e}")))?;
    match child.wait_timeout(TOOL_TIMEOUT) {
        Ok(Some(status)) if status.success() => Ok(()),
        Ok(Some(status)) => Err(DesktopError::Failed(format!("{program} failed ({status})"))),
        _ => Err(DesktopError::Failed(format!(
            "{program} did not finish in {} s",
            TOOL_TIMEOUT.as_secs()
        ))),
    }
}

/// LaunchServices forgets the copy's bundle (it registered when it ran).
fn unregister(dir: &Path) {
    const LSREGISTER: &str = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister";
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().is_some_and(|e| e == "app") {
            let _ = run_cmd(LSREGISTER, &["-u", &path.to_string_lossy()]);
        }
    }
}

/// Removes a copy's folder: only a folder under a `copies` folder this host
/// made.
fn remove_copy_dir(dir: &Path) {
    if dir.parent().and_then(Path::file_name).is_some_and(|n| n == "copies") {
        let _ = std::fs::remove_dir_all(dir);
    }
}

fn fnv(s: &str) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for b in s.bytes() {
        hash ^= b as u64;
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    hash
}
