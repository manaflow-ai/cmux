//! The user's single, capped worktree store.
//!
//! A sparse bundle is deliberately managed here instead of in the UI. Every
//! disk utility invocation is bounded and runs in its own process group, so a
//! hung attach cannot hold up worktree creation.

use std::ffi::OsStr;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};

/// The default sparse-bundle cap from RFD 0294.
pub const DEFAULT_CAP_GIB: u64 = 64;
/// Keep this much free on the host volume when choosing a cap.
pub const HOST_FREE_FLOOR_GIB: u64 = 40;
/// APFS images smaller than this are not useful for a checkout.
pub const MIN_CAP_GIB: u64 = 20;
const IMAGE_NAME: &str = "worktrees.sparsebundle";
const MOUNT_NAME: &str = "worktrees.volume";

/// A command and its already separated arguments. Keeping this type public
/// lets tests verify command construction without invoking `hdiutil`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommandSpec {
    pub program: String,
    pub args: Vec<String>,
}

impl CommandSpec {
    pub fn new<I, S>(program: impl Into<String>, args: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        Self { program: program.into(), args: args.into_iter().map(Into::into).collect() }
    }
}

/// The paths owned by the app for one user's store.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Paths {
    pub image: PathBuf,
    pub mount: PathBuf,
}

pub fn paths(home: &Path) -> Paths {
    let dir = cmux_git::worktree_root::worktree_root_path(home)
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_else(|| home.to_path_buf());
    Paths { image: dir.join(IMAGE_NAME), mount: dir.join(MOUNT_NAME) }
}

/// Chooses a cap in GiB from the container's total and free space.
/// `None` means the feature must stay off because the minimum cannot fit.
pub fn cap_gib(container_total_gib: u64, container_free_gib: u64) -> Option<u64> {
    let available = container_free_gib.saturating_sub(HOST_FREE_FLOOR_GIB);
    let cap = (container_total_gib / 4).min(available);
    (cap >= MIN_CAP_GIB).then_some(cap)
}

pub fn create_spec(home: &Path, cap_gib: u64) -> CommandSpec {
    let image = paths(home).image;
    CommandSpec::new(
        "hdiutil",
        [
            "create",
            "-type",
            "SPARSEBUNDLE",
            "-fs",
            "APFS",
            "-size",
            &format!("{cap_gib}g"),
            "-volname",
            "cmux-worktrees",
            image.to_string_lossy().as_ref(),
        ],
    )
}

pub fn attach_spec(home: &Path) -> CommandSpec {
    CommandSpec::new(
        "hdiutil",
        ["attach", "-nobrowse", paths(home).image.to_string_lossy().as_ref()],
    )
}

#[derive(Debug)]
pub enum Error {
    Io(io::Error),
    Failed { command: CommandSpec, status: Option<i32>, output: String },
    TimedOut(CommandSpec),
    Unsupported,
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Io(error) => write!(f, "disk utility: {error}"),
            Self::Failed { command, status, output } => {
                write!(f, "{} failed ({status:?}): {output}", command.program)
            }
            Self::TimedOut(command) => write!(f, "{} timed out", command.program),
            Self::Unsupported => f.write_str("worktree volumes are supported on macOS only"),
        }
    }
}

impl std::error::Error for Error {}
impl From<io::Error> for Error {
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

/// A mounted store, either the app's image or an already-mounted lane volume.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MountedVolume {
    pub mountpoint: PathBuf,
    pub image: Option<PathBuf>,
    pub cap_bytes: u64,
}

/// A bounded runner for `hdiutil` and `diskutil`.
#[derive(Debug, Clone, Copy)]
pub struct Runner {
    pub timeout: Duration,
}

impl Default for Runner {
    fn default() -> Self {
        Self { timeout: Duration::from_secs(20) }
    }
}

impl Runner {
    pub fn run(&self, spec: &CommandSpec) -> Result<Output, Error> {
        run_bounded(spec, self.timeout)
    }
}

#[cfg(unix)]
fn run_bounded(spec: &CommandSpec, timeout: Duration) -> Result<Output, Error> {
    use std::os::unix::process::CommandExt;
    let mut command = Command::new(OsStr::new(&spec.program));
    command.args(&spec.args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
    // SAFETY: setpgid only changes the child before exec and does not touch Rust state.
    unsafe {
        command.pre_exec(|| {
            if libc::setpgid(0, 0) == -1 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = command.spawn()?;
    let deadline = Instant::now() + timeout;
    loop {
        if let Some(status) = child.try_wait()? {
            let output = child.wait_with_output()?;
            return if status.success() {
                Ok(output)
            } else {
                Err(Error::Failed {
                    command: spec.clone(),
                    status: status.code(),
                    output: String::from_utf8_lossy(&output.stderr).trim().to_owned(),
                })
            };
        }
        if Instant::now() >= deadline {
            // The child is our process group leader. Killing the group also
            // takes down a disk utility helper it may have spawned.
            // SAFETY: the pid came from our child and the negative pid names its group.
            unsafe {
                libc::kill(-(child.id() as libc::pid_t), libc::SIGKILL);
            }
            let _ = child.wait();
            return Err(Error::TimedOut(spec.clone()));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[cfg(not(unix))]
fn run_bounded(spec: &CommandSpec, timeout: Duration) -> Result<Output, Error> {
    let _ = timeout;
    let output = Command::new(&spec.program).args(&spec.args).output()?;
    if output.status.success() {
        Ok(output)
    } else {
        Err(Error::Failed {
            command: spec.clone(),
            status: output.status.code(),
            output: String::from_utf8_lossy(&output.stderr).trim().to_owned(),
        })
    }
}

/// The mountpoint is considered usable only when it is an actual directory.
/// Attach is done at daemon start, never on the worktree-create path.
pub fn mounted(home: &Path) -> Option<MountedVolume> {
    let paths = paths(home);
    paths.mount.is_dir().then(|| MountedVolume {
        mountpoint: paths.mount,
        image: paths.image.is_file().then_some(paths.image),
        cap_bytes: 0,
    })
}

pub fn adopt(mountpoint: impl Into<PathBuf>, cap_bytes: u64) -> Option<MountedVolume> {
    let mountpoint = mountpoint.into();
    mountpoint.is_dir().then_some(MountedVolume { mountpoint, image: None, cap_bytes })
}

pub fn create_and_attach(
    home: &Path,
    cap_gib: u64,
    runner: Runner,
) -> Result<MountedVolume, Error> {
    if !cfg!(target_os = "macos") {
        return Err(Error::Unsupported);
    }
    let locations = paths(home);
    std::fs::create_dir_all(
        locations.mount.parent().ok_or_else(|| io::Error::other("missing .cmux"))?,
    )?;
    let create = create_spec(home, cap_gib);
    runner.run(&create)?;
    let attach = attach_spec(home);
    runner.run(&attach)?;
    Ok(MountedVolume {
        mountpoint: locations.mount,
        image: Some(locations.image),
        cap_bytes: cap_gib.saturating_mul(1024 * 1024 * 1024),
    })
}

pub fn resize(image: &Path, cap_gib: u64, runner: Runner) -> Result<(), Error> {
    if !cfg!(target_os = "macos") {
        return Err(Error::Unsupported);
    }
    runner.run(&CommandSpec::new(
        "hdiutil",
        ["resize", "-size", &format!("{cap_gib}g"), image.to_string_lossy().as_ref()],
    ))?;
    Ok(())
}

pub fn compact(image: &Path, runner: Runner) -> Result<(), Error> {
    if !cfg!(target_os = "macos") {
        return Err(Error::Unsupported);
    }
    runner.run(&CommandSpec::new("hdiutil", ["compact", image.to_string_lossy().as_ref()]))?;
    Ok(())
}

#[cfg(test)]
#[path = "volume_tests.rs"]
mod tests;
