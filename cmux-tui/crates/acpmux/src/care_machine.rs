//! `cmux care` on this machine, outside the daemon: the one place that builds a
//! [`cmux_worktree_care::care::Config`] (the daemon's care worker and the
//! headless `acpmux care tick` share it), the headless tick, and the
//! timer that runs the tick every five minutes where no daemon does (a lane
//! VM): a systemd --user timer on Linux, a LaunchAgent on macOS.

use cmux_scope::ThreadBuilderExt as _;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use cmux_worktree_care::Store;
use cmux_worktree_care::care::{self, Config};
use cmux_worktree_care::inventory::now_ms;
use cmux_worktree_care::policy::{Pressure, Session, Settings};
use cmux_worktree_care::schedule::Refused;

/// How often the timer (and the daemon's care worker) looks at the disk.
pub const TICK_SECS: u64 = 300;

/// The longest one timer tick may run before it ends itself. launchd starts no
/// tick while one runs and has no run limit of its own, so a tick that never
/// returns stops care on that machine for good: a CI Mac, 2026-11-28/29, kept
/// one `care tick` from its first load for over 27 h while its disk filled at
/// 11 GiB/h ("last pass 1649 min ago", spacing 360 min). The pass lock is a
/// flock, so ending the process frees it and the next tick runs. A real pass takes
/// seconds to minutes; this is well past that.
pub const TICK_DEADLINE_SECS: u64 = 30 * 60;

/// [`tick`] with a run limit: the pass runs on its own thread and, past [`TICK_DEADLINE_SECS`],
/// this returns an error instead of waiting on it. `care tick` then returns from `main`, which
/// ends the process and the stuck thread with it, and the kernel frees the pass flock. Only
/// `care tick` uses it: the daemon's worker runs passes on its own thread.
pub fn tick_within_deadline(force: bool) -> Result<Tick, String> {
    run_within(std::time::Duration::from_secs(TICK_DEADLINE_SECS), move || tick(force))
}

fn run_within<T: Send + 'static>(
    limit: std::time::Duration,
    work: impl FnOnce() -> Result<T, String> + Send + 'static,
) -> Result<T, String> {
    let (done, finished) = std::sync::mpsc::channel();
    std::thread::Builder::new()
        .name("care-tick".into())
        .spawn_erased(move || {
            let _ = done.send(work());
        })
        .map_err(|error| format!("could not start the care tick: {error}"))?;
    match finished.recv_timeout(limit) {
        Ok(result) => result,
        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => Err(format!(
            "care tick still running after {} s; ending it so the next tick can run",
            limit.as_secs()
        )),
        Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
            Err("the care tick ended without a result".into())
        }
    }
}

pub const SETTING_CLEAN_BUILD_CACHES: &str = "worktrees.cleanBuildCaches";
pub const SETTING_AUTO_CLEANUP: &str = "worktrees.autoCleanup";
/// Whether old Claude and Codex transcripts are archived and removed: off unless `true`.
pub const SETTING_CLEAN_OLD_TRANSCRIPTS: &str = "worktrees.cleanOldTranscripts";
/// Whether unused Tart and Lume machines are archived and removed: off unless `true`.
pub const SETTING_CLEAN_UNUSED_VMS: &str = "worktrees.cleanUnusedVMs";
pub const FAMILY_SETTING_PREFIX: &str = "care.families.";

/// Whether automatic passes are on: the setting, else on; an unreadable file turns them off.
pub fn auto_cleanup_enabled() -> bool {
    match crate::user_settings::read() {
        crate::user_settings::Settings::Missing => true,
        crate::user_settings::Settings::Unreadable(_) => false,
        crate::user_settings::Settings::Parsed(doc) => {
            crate::user_settings::value(&doc, SETTING_AUTO_CLEANUP)
                .and_then(|v| v.as_bool())
                .unwrap_or(true)
        }
    }
}

/// Whether regenerable caches may be removed: on unless the setting says false
/// (the default was off before `cmux care`); an unreadable file keeps them.
pub fn clean_build_caches_enabled() -> bool {
    match crate::user_settings::read() {
        crate::user_settings::Settings::Missing => true,
        crate::user_settings::Settings::Unreadable(_) => false,
        crate::user_settings::Settings::Parsed(doc) => {
            crate::user_settings::value(&doc, SETTING_CLEAN_BUILD_CACHES)
                .and_then(|v| v.as_bool())
                .unwrap_or(true)
        }
    }
}

/// The switch a family needs, for the families of a person's own data in other programs' folders.
fn opt_in(family: &str) -> Option<&'static str> {
    if cmux_worktree_care::transcripts::FAMILIES.contains(&family) {
        Some(SETTING_CLEAN_OLD_TRANSCRIPTS)
    } else if cmux_worktree_care::vm_images::MACHINES.contains(&family) {
        Some(SETTING_CLEAN_UNUSED_VMS)
    } else {
        None
    }
}

/// Families switched off: `care.families.<name>: false`, and the [`opt_in`] families unless the
/// person turned them on. Read raw: the settings schema does not list these keys yet.
pub fn families_off() -> Vec<String> {
    families_off_in(&crate::user_settings::read())
}

/// [`families_off`] for `settings`. Transcripts and virtual machines are the person's own data in
/// other programs' folders, so with no settings file, an unreadable one, or neither key set, they
/// are off:
/// - `care.families.<name>` set by hand decides for that family, as it always did (`true` still
///   does nothing where `worktrees.cleanBuildCaches` is off);
/// - else the family's own switch ([`opt_in`]) must be `true`.
pub(crate) fn families_off_in(settings: &crate::user_settings::Settings) -> Vec<String> {
    let flag = |key: &str| match settings {
        crate::user_settings::Settings::Parsed(doc) => {
            crate::user_settings::value(doc, key).and_then(|v| v.as_bool())
        }
        _ => None,
    };
    let caches = flag(SETTING_CLEAN_BUILD_CACHES) != Some(false);
    let mut names: Vec<&'static str> = vec![care::WORKTREES];
    names.extend(cmux_worktree_care::caches::family_names());
    names
        .into_iter()
        .filter(|name| {
            let own = flag(&format!("{FAMILY_SETTING_PREFIX}{name}"));
            let Some(switch) = opt_in(name) else { return own == Some(false) };
            let on = flag(switch) == Some(true);
            match own {
                Some(false) => true,
                Some(true) => !(caches || on),
                None => !on,
            }
        })
        .map(String::from)
        .collect()
}

/// The folders holding plain clones the lane-clones family reads.
pub fn clone_roots(home: &Path) -> Vec<PathBuf> {
    let mut roots = vec![home.join("src")];
    roots.retain(|r| r.is_dir());
    roots
}

/// The folders cmux makes worktrees in on this machine, as `subsession_worktree.rs` and the
/// app's `git.worktree.create` lay them out.
pub fn made_in(
    home: &Path,
    settings: &crate::user_settings::Settings,
) -> cmux_worktree_care::made::MadeIn {
    use cmux_config::worktree_names::{LOCATION_KEY, location};
    let location = match settings {
        crate::user_settings::Settings::Parsed(doc) => {
            location(crate::user_settings::value(doc, LOCATION_KEY).as_ref(), home)
        }
        _ => None,
    };
    cmux_worktree_care::made::MadeIn {
        own: cmux_git::worktree_root::worktree_root_path(home),
        location,
    }
}

pub struct Ask {
    /// Nobody asked for this pass (the daemon's worker, the timer): it acts only on worktrees
    /// cmux made (`cmux_worktree_care::made`).
    pub automatic: bool,
    pub apply: bool,
    pub only: Vec<PathBuf>,
    pub only_families: Vec<String>,
    pub roots: Vec<PathBuf>,
    pub pressure: Option<Pressure>,
}

/// The config of a run over this machine; `live` are sessions a daemon knows beyond those on disk.
pub fn config(
    home: &Path,
    store: Store,
    live: Vec<Session>,
    daemon_home: Option<&Path>,
    ask: Ask,
) -> Config {
    let mut sessions = live;
    sessions.extend(crate::worktree_sessions::on_disk(home, daemon_home));
    let configs = crate::worktree_sessions::state_configs(home);
    let roots = if ask.roots.is_empty() {
        crate::worktree_sessions::default_roots(home)
    } else {
        ask.roots
    };
    let pass = cmux_worktree_care::pass::Options {
        roots,
        sessions,
        uses: crate::worktree_sessions::uses(crate::worktree_sessions::claude_homes(
            home, &configs,
        )),
        open: Arc::new(cmux_worktree_care::procs::open_inside),
        guarded: Arc::new(crate::protected_folders::in_protected_location),
        // No daemon (a lane VM, the timer): liveness comes from activity age.
        settings: Settings { headless: daemon_home.is_none(), ..Settings::default() },
        apply: ask.apply,
        pressure: ask.pressure,
        only: ask.only,
        measure: true,
        made: ask.automatic.then(|| made_in(home, &crate::user_settings::read())),
    };
    Config {
        pass,
        home: home.to_path_buf(),
        store,
        apply: ask.apply,
        only_families: ask.only_families,
        off: families_off(),
        clean_caches: clean_build_caches_enabled(),
        clone_roots: clone_roots(home),
        pressure: ask.pressure,
    }
}

pub fn store() -> Result<Store, String> {
    Store::open(Store::default_dir().ok_or("no home folder")?)
}

/// What a tick did.
#[derive(Debug)]
pub enum Tick {
    Off,
    NotDue { used: f64, next_in_ms: u64 },
    Ran(Box<care::Report>),
}

/// One headless tick: sample the disk, and run a pass when one is due, under the machine's
/// claim and stamp (the daemon's worker takes the same).
pub fn tick(force: bool) -> Result<Tick, String> {
    let home = dirs::home_dir().ok_or("no home folder")?;
    let store = store()?;
    let settings = Settings::default();
    let look = care::look(&home, &store, &settings).ok_or("cannot read the disk's size")?;
    if !force && !auto_cleanup_enabled() {
        return Ok(Tick::Off);
    }
    let claim = match care::due(&store, &look) {
        Ok(claim) => claim,
        Err(Refused::Unavailable(error)) => return Err(error),
        Err(Refused::Busy | Refused::NotDue) => {
            return Ok(Tick::NotDue {
                used: look.usage.used_fraction(),
                next_in_ms: look.plan.spacing_ms,
            });
        }
    };
    let config = config(
        &home,
        store,
        Vec::new(),
        None,
        Ask {
            automatic: true,
            apply: true,
            only: Vec::new(),
            only_families: Vec::new(),
            roots: Vec::new(),
            pressure: None,
        },
    );
    let report = care::run(&config, Some(&look));
    let freed = report.as_ref().ok().map(|r| r.freed);
    if let Err(error) = claim.finish_freed(now_ms(), freed) {
        eprintln!("acpmux: could not record the care pass: {error}");
    }
    report.map(|r| Tick::Ran(Box::new(r)))
}

// ---- the timer ----

pub const UNIT: &str = "cmux-care";
pub const LABEL: &str = "com.cmux.care";

pub fn systemd_service(exe: &Path) -> String {
    format!(
        "[Unit]\nDescription=cmux care: keep this machine's disk under budget\n\n[Service]\nType=oneshot\nNice=10\nIOSchedulingClass=idle\nTimeoutStartSec={t}s\nExecStart={} care tick\n",
        systemd_quote(&exe.to_string_lossy()),
        t = TICK_DEADLINE_SECS + 60
    )
}

/// One `ExecStart=` word: double-quoted, `\` and `"` escaped, `%` doubled
/// (a specifier otherwise), `$` doubled (a variable otherwise), so a path
/// with spaces or those characters stays one program path.
fn systemd_quote(word: &str) -> String {
    let mut out = String::with_capacity(word.len() + 2);
    out.push('"');
    for c in word.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '%' => out.push_str("%%"),
            '$' => out.push_str("$$"),
            _ => out.push(c),
        }
    }
    out.push('"');
    out
}

/// Text for a plist `<string>`.
fn xml_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(c),
        }
    }
    out
}

pub fn systemd_timer() -> String {
    format!(
        "[Unit]\nDescription=cmux care tick every {m} minutes\n\n[Timer]\nOnBootSec=2min\nOnUnitActiveSec={m}min\nAccuracySec=30s\n\n[Install]\nWantedBy=timers.target\n",
        m = TICK_SECS / 60
    )
}

pub fn launch_agent(exe: &Path) -> String {
    format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\">\n<dict>\n  <key>Label</key><string>{LABEL}</string>\n  <key>ProgramArguments</key>\n  <array><string>{}</string><string>care</string><string>tick</string></array>\n  <key>StartInterval</key><integer>{TICK_SECS}</integer>\n  <key>RunAtLoad</key><true/>\n  <key>ProcessType</key><string>Background</string>\n  <key>LowPriorityIO</key><true/>\n  <key>Nice</key><integer>10</integer>\n</dict>\n</plist>\n",
        xml_escape(&exe.to_string_lossy())
    )
}

/// Writes `content` to `path` unless it already holds it; whether it wrote.
fn write_if_changed(path: &Path, content: &str) -> Result<bool, String> {
    let same = crate::home_fs::OpenOptions::new()
        .read(true)
        .open(path)
        .ok()
        .and_then(|mut file| {
            use std::io::Read as _;
            let mut old = String::new();
            file.read_to_string(&mut old).ok().map(|_| old == content)
        })
        .unwrap_or(false);
    if same {
        return Ok(false);
    }
    if let Some(dir) = path.parent() {
        crate::home_fs::create_dirs(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    }
    crate::home_fs::write(path, content).map_err(|e| format!("{}: {e}", path.display()))?;
    Ok(true)
}

/// Where the timer's files go and what they hold, for `home` and the binary `exe`.
pub fn timer_files(home: &Path, exe: &Path, macos: bool) -> Vec<(PathBuf, String)> {
    if macos {
        vec![(home.join("Library/LaunchAgents").join(format!("{LABEL}.plist")), launch_agent(exe))]
    } else {
        let dir = home.join(".config/systemd/user");
        vec![
            (dir.join(format!("{UNIT}.service")), systemd_service(exe)),
            (dir.join(format!("{UNIT}.timer")), systemd_timer()),
        ]
    }
}

fn command(program: &str, args: &[&str]) -> Result<(), String> {
    let out = std::process::Command::new(program)
        .args(args)
        .output()
        .map_err(|e| format!("{program}: {e}"))?;
    if out.status.success() {
        Ok(())
    } else {
        Err(format!(
            "{program} {}: {}",
            args.join(" "),
            String::from_utf8_lossy(&out.stderr).trim()
        ))
    }
}

/// Installs the timer (idempotent: files are rewritten only when they differ, the
/// timer is enabled either way) and returns the lines to print.
pub fn install_timer() -> Result<Vec<String>, String> {
    let home = dirs::home_dir().ok_or("no home folder")?;
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let macos = cfg!(target_os = "macos");
    let mut lines = Vec::new();
    for (path, content) in timer_files(&home, &exe, macos) {
        let wrote = write_if_changed(&path, &content)?;
        lines.push(format!("{} {}", if wrote { "wrote" } else { "unchanged" }, path.display()));
    }
    if macos {
        let plist = home.join("Library/LaunchAgents").join(format!("{LABEL}.plist"));
        let uid = std::process::Command::new("id")
            .arg("-u")
            .output()
            .ok()
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .unwrap_or_default();
        let domain = format!("gui/{uid}");
        let _ = command("launchctl", &["bootout", &format!("{domain}/{LABEL}")]);
        command("launchctl", &["bootstrap", &domain, &plist.to_string_lossy()])?;
        lines.push(format!("loaded {LABEL} every {TICK_SECS}s"));
    } else {
        command("systemctl", &["--user", "daemon-reload"])?;
        command("systemctl", &["--user", "enable", "--now", &format!("{UNIT}.timer")])?;
        lines.push(format!("enabled {UNIT}.timer (every {} minutes)", TICK_SECS / 60));
        if command("loginctl", &["enable-linger", &whoami()]).is_ok() {
            lines.push("enabled linger, so the timer runs with no login session".into());
        }
    }
    Ok(lines)
}

fn whoami() -> String {
    std::env::var("USER").unwrap_or_default()
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "care_machine_tests.rs"]
mod tests;
