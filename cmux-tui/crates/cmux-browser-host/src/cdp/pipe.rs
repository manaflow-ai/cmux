//! Headless Chromium over `--remote-debugging-pipe`.
//!
//! No TCP port is opened (spec: no unauthenticated debugging endpoint).
//! Chromium reads CDP messages from fd 3 and writes them to fd 4, each one
//! terminated by a NUL byte.

use super::connection::{CdpConnection, CdpWire};
use std::fs::File;
use std::io::{self, BufRead, BufReader, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStringExt;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex, PoisonError};

#[derive(Debug, Clone)]
pub struct HeadlessOptions {
    /// Chrome, Chromium, Chrome for Testing or chrome-headless-shell.
    pub binary: PathBuf,
    /// Profile directory; `None` makes a throwaway one that is removed on drop.
    pub user_data_dir: Option<PathBuf>,
    /// Extra switches, appended after the defaults.
    pub extra_args: Vec<String>,
    /// `--headless`; false runs a headful browser (Cloud user tabs with a
    /// remote presentation).
    pub headless: bool,
    /// Background tabs keep timers and rendering at full rate (the three
    /// background-throttling switches); false lets Chromium throttle them,
    /// which saves idle CPU.
    pub full_rate_background: bool,
    /// The isolated host's egress listener (crate::egress_scope), which
    /// `extra_args` route the browser through: a session's policy listener
    /// (crate::policy_proxy) passes its connections on through it.
    pub egress_listener: Option<std::net::SocketAddr>,
    /// Explicitly pass `--disable-component-update`. Defaults to `false` so
    /// Chromium's Component Updater stays enabled for CRLSet, PKI Metadata,
    /// and CT log list updates (CMUX-2538; note `--disable-background-networking`
    /// remains on in headless browser-host runs and can be bypassed only by a
    /// persistent profile/headful browser).
    pub disable_component_update: bool,
}

impl HeadlessOptions {
    pub fn new(binary: PathBuf) -> HeadlessOptions {
        HeadlessOptions {
            binary,
            user_data_dir: None,
            extra_args: Vec::new(),
            headless: true,
            full_rate_background: true,
            egress_listener: None,
            disable_component_update: false,
        }
    }
}

/// Validates `extra_args` against the host's security switch and guarded-feature rules.
fn validate_extra_args(extra_args: &[String]) -> io::Result<()> {
    if let Some(switch) = extra_args.iter().find(|arg| refused_switch(arg)) {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!(
                "{switch}: the browser host refuses switches that weaken Chromium's sandbox or security boundary"
            ),
        ));
    }
    if let Some(feature) = refused_disabled_feature(extra_args) {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!(
                "--disable-features={feature}: the browser host refuses disabling guarded security feature {feature}"
            ),
        ));
    }
    Ok(())
}

/// The switches a launch passes, or an error for a switch or disabled feature
/// the host never allows (sandbox/isolation/TLS/Variations weakening).
pub fn launch_args(
    options: &HeadlessOptions,
    profile_dir: &std::path::Path,
) -> io::Result<Vec<String>> {
    validate_extra_args(&options.extra_args)?;
    let mut args: Vec<String> = default_args(profile_dir)
        .into_iter()
        .filter(|arg| options.headless || arg != "--headless")
        .filter(|arg| options.full_rate_background || !BACKGROUND_FULL_RATE.contains(&arg.as_str()))
        .collect();
    // The page URL stays the last argument, appended after merging switches so
    // a trailing valueless switch cannot absorb it.
    let url = args.pop();
    if options.disable_component_update {
        args.push("--disable-component-update".into());
    }
    args.extend(options.extra_args.iter().cloned());
    let mut merged = merge_disabled_features(args);
    merged.extend(url);
    Ok(merged)
}

/// The switches that keep background tabs at full rate.
const BACKGROUND_FULL_RATE: &[&str] = &[
    "--disable-background-timer-throttling",
    "--disable-renderer-backgrounding",
    "--disable-backgrounding-occluded-windows",
];

fn normalize_switch_name(arg: &str) -> Option<String> {
    let rest = arg.strip_prefix("--").or_else(|| arg.strip_prefix('-'))?;
    let name = rest.split('=').next().unwrap_or(rest);
    (!name.is_empty()).then(|| name.to_ascii_lowercase())
}

/// Switches that turn off or weaken Chromium's sandbox, isolation, TLS checks,
/// or Variations seed trust (any case, single or double dash, with or without value).
fn refused_switch(arg: &str) -> bool {
    let Some(name) = normalize_switch_name(arg) else {
        return false;
    };
    matches!(
        name.as_str(),
        "no-sandbox"
            | "disable-setuid-sandbox"
            | "disable-gpu-sandbox"
            | "disable-renderer-sandbox"
            | "disable-seccomp-filter-sandbox"
            | "disable-namespace-sandbox"
            | "no-zygote-sandbox"
            | "no-zygote"
            | "single-process"
            | "in-process-gpu"
            | "disable-web-security"
            | "disable-site-isolation-trials"
            | "disable-site-isolation-for-policy"
            | "allow-running-insecure-content"
            | "allow-file-access-from-files"
            | "ignore-certificate-errors"
            | "ignore-certificate-errors-spki-list"
            | "reduce-security-for-testing"
            | "gpu-launcher"
            | "renderer-cmd-prefix"
            | "utility-cmd-prefix"
            | "ppapi-plugin-launcher"
            | "zygote-cmd-prefix"
            | "browser-subprocess-path"
            | "variations-server-url"
            | "variations-insecure-server-url"
            | "accept-empty-variations-seed-signature"
    )
}

/// Security features that `extra_args` must never disable (parity with
/// `CEFShim/src/command_line_switches.h`).
fn is_guarded_feature(entry: &str) -> bool {
    let base = entry.split(['<', ':']).next().unwrap_or(entry).trim().trim_start_matches('*');
    matches!(
        base,
        "MacDisclaimGpuTccResponsibility"
            | "SitePerProcess"
            | "IsolateOrigins"
            | "StrictOriginIsolation"
            | "OriginKeyedProcessesByDefault"
            | "DocumentIsolationPolicy"
            | "NetworkServiceSandbox"
            | "ThirdPartyStoragePartitioning"
            | "PartitionedCookies"
            | "HttpsUpgrades"
            | "HttpsFirstBalancedMode"
            | "HttpsFirstBalancedModeAutoEnable"
            | "HttpsFirstModeV2ForEngagedSites"
            | "BoundSessionCredentials"
            | "StandardBoundSessionCredentials"
            | "LocalNetworkAccessChecks"
    )
}

/// First guarded feature disabled by `extra_args` (supporting `--disable-features=...`,
/// `-disable-features=...`, any ASCII case, and split `["--disable-features", "..."]`).
fn refused_disabled_feature(extra_args: &[String]) -> Option<String> {
    for (i, arg) in extra_args.iter().enumerate() {
        let value = if let Some((name, val)) = arg.split_once('=') {
            if normalize_switch_name(name).as_deref() == Some("disable-features") {
                Some(val)
            } else {
                None
            }
        } else if normalize_switch_name(arg).as_deref() == Some("disable-features") {
            extra_args.get(i + 1).filter(|next| !next.starts_with('-')).map(String::as_str)
        } else {
            None
        };
        if let Some(list) = value {
            for entry in list.split(',') {
                if is_guarded_feature(entry) {
                    return Some(entry.trim().to_owned());
                }
            }
        }
    }
    None
}

/// A running headless Chromium and its CDP connection.
pub struct HeadlessChromium {
    child: Mutex<Option<Child>>,
    connection: Arc<CdpConnection>,
    profile_dir: PathBuf,
    /// The profile is removed with the browser (a throwaway one), until a
    /// relaunch takes it over (`relaunch`).
    profile_ephemeral: std::sync::atomic::AtomicBool,
    /// Where the driver saves downloads (`CdpDriver::save_downloads_in`):
    /// private (0700) and removed with the browser.
    downloads_dir: PathBuf,
}

struct PipeWire(Mutex<File>);

impl CdpWire for PipeWire {
    fn send(&self, message: &str) -> io::Result<()> {
        let mut file = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        file.write_all(message.as_bytes())?;
        file.write_all(&[0])?;
        file.flush()
    }
}

impl HeadlessChromium {
    pub fn launch(options: &HeadlessOptions) -> io::Result<Self> {
        validate_extra_args(&options.extra_args)?;
        let (profile_dir, profile_ephemeral) = match &options.user_data_dir {
            Some(dir) => (dir.clone(), false),
            None => (private_temp_dir("")?, true),
        };
        if !profile_ephemeral {
            std::fs::create_dir_all(&profile_dir)?;
        }
        let downloads_dir = match private_temp_dir("downloads-") {
            Ok(dir) => dir,
            Err(error) => {
                if profile_ephemeral {
                    let _ = std::fs::remove_dir_all(&profile_dir);
                }
                return Err(error);
            }
        };

        // to_browser: host writes, Chromium reads (its fd 3).
        // from_browser: Chromium writes (its fd 4), host reads.
        let (to_browser_read, to_browser_write) = pipe()?;
        let (from_browser_read, from_browser_write) = pipe()?;
        let child_read = to_browser_read.as_raw_fd();
        let child_write = from_browser_write.as_raw_fd();

        let mut command = Command::new(&options.binary);
        command.args(launch_args(options, &profile_dir)?);
        command.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        // Its own process group, so stopping it also stops renderers and the GPU process.
        command.process_group(0);
        // SAFETY: the closure runs in the forked child before exec and only
        // calls async-signal-safe functions (fcntl, dup2) on fds it owns.
        unsafe {
            command.pre_exec(move || install_pipe_fds(child_read, child_write));
        }
        let spawned = command.spawn();
        drop(to_browser_read);
        drop(from_browser_write);
        let child = match spawned {
            Ok(child) => child,
            Err(error) => {
                if profile_ephemeral {
                    let _ = std::fs::remove_dir_all(&profile_dir);
                }
                let _ = std::fs::remove_dir_all(&downloads_dir);
                return Err(io::Error::new(
                    error.kind(),
                    format!("failed to launch Chromium at {}: {error}", options.binary.display()),
                ));
            }
        };

        let connection =
            CdpConnection::new(Box::new(PipeWire(Mutex::new(File::from(to_browser_write)))));
        let reader_connection = connection.clone();
        let reader = File::from(from_browser_read);
        let reader_thread = std::thread::Builder::new()
            .name("cmux-browser-host-cdp-pipe".into())
            .spawn(move || {
                let mut reader = BufReader::new(reader);
                let mut buffer = Vec::new();
                loop {
                    buffer.clear();
                    match reader.read_until(0, &mut buffer) {
                        Ok(0) | Err(_) => break,
                        Ok(_) => {
                            if buffer.last() == Some(&0) {
                                buffer.pop();
                            }
                            if let Ok(text) = std::str::from_utf8(&buffer) {
                                reader_connection.receive(text);
                            }
                        }
                    }
                }
                reader_connection.close("Chromium closed its CDP pipe");
            });
        let mut child = child;
        if let Err(error) = reader_thread {
            kill_group(&child);
            let _ = child.kill();
            let _ = child.wait();
            if profile_ephemeral {
                let _ = std::fs::remove_dir_all(&profile_dir);
            }
            let _ = std::fs::remove_dir_all(&downloads_dir);
            return Err(error);
        }

        Ok(HeadlessChromium {
            child: Mutex::new(Some(child)),
            connection,
            profile_dir,
            profile_ephemeral: std::sync::atomic::AtomicBool::new(profile_ephemeral),
            downloads_dir,
        })
    }

    /// Launches Chromium again on the profile of this browser, which died:
    /// its process group is stopped first (the profile's lock goes with
    /// it), and the new browser takes the profile over, cookies and storage
    /// included (a throwaway profile is then removed with the new one).
    pub fn relaunch(&self, options: &HeadlessOptions) -> io::Result<HeadlessChromium> {
        self.kill();
        let mut options = options.clone();
        options.user_data_dir = Some(self.profile_dir.clone());
        let next = HeadlessChromium::launch(&options)?;
        let ephemeral = self.profile_ephemeral.swap(false, std::sync::atomic::Ordering::SeqCst);
        next.profile_ephemeral.store(ephemeral, std::sync::atomic::Ordering::SeqCst);
        Ok(next)
    }

    /// The browser's private downloads directory.
    pub fn downloads_dir(&self) -> &std::path::Path {
        &self.downloads_dir
    }

    pub fn connection(&self) -> &Arc<CdpConnection> {
        &self.connection
    }

    /// Process id of the browser process, while it runs.
    pub fn pid(&self) -> Option<u32> {
        self.child.lock().unwrap_or_else(PoisonError::into_inner).as_ref().map(Child::id)
    }

    /// Stops the browser and waits for it.
    pub fn kill(&self) {
        if let Some(mut child) = self.child.lock().unwrap_or_else(PoisonError::into_inner).take() {
            kill_group(&child);
            let _ = child.kill();
            let _ = child.wait();
        }
        self.connection.close("Chromium was stopped");
    }
}

impl Drop for HeadlessChromium {
    fn drop(&mut self) {
        self.kill();
        if self.profile_ephemeral.load(std::sync::atomic::Ordering::SeqCst) {
            let _ = std::fs::remove_dir_all(&self.profile_dir);
        }
        let _ = std::fs::remove_dir_all(&self.downloads_dir);
    }
}

fn default_args(profile_dir: &std::path::Path) -> Vec<String> {
    vec![
        "--headless".into(),
        "--remote-debugging-pipe".into(),
        format!("--user-data-dir={}", profile_dir.display()),
        "--no-first-run".into(),
        "--no-default-browser-check".into(),
        "--disable-background-networking".into(),
        "--disable-sync".into(),
        "--disable-background-timer-throttling".into(),
        "--disable-renderer-backgrounding".into(),
        "--disable-backgrounding-occluded-windows".into(),
        "--metrics-recording-only".into(),
        "--password-store=basic".into(),
        "--use-mock-keychain".into(),
        "--hide-scrollbars".into(),
        // The protocol's hidden-tab size (driver-protocol.md: 1280x800).
        "--window-size=1280,800".into(),
        "--mute-audio".into(),
        // Paint holding drops input until a navigated page's first frame;
        // a headful page on Xvfb can take long enough that an agent's
        // press is lost while its release lands (no click). Merged with
        // any other `--disable-features` (Chromium keeps only the last).
        format!("--disable-features={DISABLED_FEATURES}"),
        "about:blank".into(),
    ]
}

/// Features the host always turns off.
///
/// HappyEyeballsV3 (Chromium 143's HttpStreamPool, a connection-speed
/// experiment, not a security feature): about 1 in 5 cold browsers left a
/// navigation without a stream. The browser opened a preconnect socket to
/// the origin and never wrote the request on it; the network service then
/// sat idle until the 30 s navigation timeout. On a Testbox, 0 stalls in 46
/// suite rounds with it off against about 41 in 198 with it on (net-log and
/// strace evidence in the commit). Re-test at each Chromium upgrade and drop
/// it once the stall-count run is clean with it on.
const DISABLED_FEATURES: &str = "PaintHolding,HappyEyeballsV3";

/// Folds every `disable-features` switch (any ASCII case, single or double dash,
/// `=value`, bare, or split two-token form before `--`) into the first canonical
/// `--disable-features=...` switch (Chromium reads only the last occurrence).
fn merge_disabled_features(args: Vec<String>) -> Vec<String> {
    const SWITCH: &str = "--disable-features=";
    let mut features: Vec<String> = Vec::new();
    let mut kept_indices: Vec<Option<String>> = Vec::with_capacity(args.len());
    let mut first_slot: Option<usize> = None;
    let mut i = 0;
    let mut after_terminator = false;
    while i < args.len() {
        let arg = &args[i];
        if !after_terminator && arg == "--" {
            after_terminator = true;
            kept_indices.push(Some(arg.clone()));
            i += 1;
            continue;
        }
        if !after_terminator && normalize_switch_name(arg).as_deref() == Some("disable-features") {
            let value = if let Some((_, val)) = arg.split_once('=') {
                i += 1;
                Some(val)
            } else if let Some(next) = args.get(i + 1).filter(|n| !n.starts_with('-')) {
                i += 2;
                Some(next.as_str())
            } else {
                i += 1;
                None
            };
            if let Some(val) = value {
                for feature in val.split(',').map(str::trim).filter(|f| !f.is_empty()) {
                    if !features.iter().any(|known| known == feature) {
                        features.push(feature.to_owned());
                    }
                }
            }
            if first_slot.is_none() {
                first_slot = Some(kept_indices.len());
                kept_indices.push(None);
            }
            continue;
        }
        kept_indices.push(Some(arg.clone()));
        i += 1;
    }
    if let Some(slot) = first_slot {
        kept_indices[slot] = Some(format!("{SWITCH}{}", features.join(",")));
    }
    kept_indices.into_iter().flatten().collect()
}

/// A new private temporary directory (mode 0700; fails if the name exists).
fn private_temp_dir(kind: &str) -> io::Result<PathBuf> {
    let template =
        std::env::temp_dir().join(format!("cmux-browser-host-{kind}{}-XXXXXX", std::process::id()));
    let mut bytes = template.into_os_string().into_vec();
    bytes.push(0);
    // SAFETY: `bytes` is a NUL-terminated, writable template ending in XXXXXX.
    let made = unsafe { libc::mkdtemp(bytes.as_mut_ptr().cast()) };
    if made.is_null() {
        return Err(io::Error::last_os_error());
    }
    bytes.pop();
    Ok(PathBuf::from(std::ffi::OsString::from_vec(bytes)))
}

/// SIGKILL to the browser's process group.
fn kill_group(child: &Child) {
    if let Ok(pid) = libc::pid_t::try_from(child.id()) {
        // SAFETY: kill(2) with a negative pid signals that process group only.
        unsafe {
            libc::kill(-pid, libc::SIGKILL);
        }
    }
}

/// A pipe whose ends are close-on-exec in this process.
fn pipe() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds: [RawFd; 2] = [-1, -1];
    // Linux sets close-on-exec atomically, so a concurrent spawn cannot inherit the ends.
    #[cfg(target_os = "linux")]
    // SAFETY: `fds` is a valid two-element array for pipe2(2) to fill.
    let made = unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) };
    #[cfg(not(target_os = "linux"))]
    // SAFETY: `fds` is a valid two-element array for pipe(2) to fill.
    let made = unsafe { libc::pipe(fds.as_mut_ptr()) };
    if made != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: the call succeeded, so both fds are open and owned by us.
    let (read, write) = unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) };
    #[cfg(not(target_os = "linux"))]
    for fd in [read.as_raw_fd(), write.as_raw_fd()] {
        // SAFETY: fd is open; F_SETFD with FD_CLOEXEC has no memory effects.
        if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } != 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok((read, write))
}

/// Child side: move the pipe ends to fds 3 and 4. Both are first copied above
/// fd 10 so that neither dup2 can overwrite the other's source.
fn install_pipe_fds(read: RawFd, write: RawFd) -> io::Result<()> {
    // SAFETY: async-signal-safe calls on fds inherited from the parent.
    unsafe {
        let high_read = libc::fcntl(read, libc::F_DUPFD, 10);
        let high_write = libc::fcntl(write, libc::F_DUPFD, 10);
        if high_read < 0 || high_write < 0 {
            return Err(io::Error::last_os_error());
        }
        if libc::dup2(high_read, 3) < 0 || libc::dup2(high_write, 4) < 0 {
            return Err(io::Error::last_os_error());
        }
        libc::close(high_read);
        libc::close(high_write);
    }
    Ok(())
}

#[cfg(test)]
#[path = "pipe_launch_args_tests.rs"]
mod launch_args_tests;
