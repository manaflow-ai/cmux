//! A profile root's lifecycle as types (the typestate pattern): each state is its own type, and a transition
//! consumes the value it starts from. So the bugs that wiped cookies twice cannot be written:
//!
//! - Chromium cannot be opened on a root this process has not locked: `open` exists only on
//!   `ProfileRoot<Locked>`, and the only way to a `Locked` is `acquire` (or the end of a migration).
//! - A migration cannot start without its snapshot: `begin_migration` takes it before it returns a `Migrating`.
//! - Chromium cannot be opened mid-migration: `Migrating` has no `open`; it must `commit` or `rollback` first.
//! - A closed root cannot be closed again or used after close: `close` consumes the `Open`.
//!
//! ```compile_fail
//! use cmux_browser_profile::ProfileRoot;
//! let root = ProfileRoot::new("/tmp/none/Chromium", "com.example", "1");
//! // No lock, no open: `open` is not a method of ProfileRoot<Closed>.
//! let _open = root.open();
//! ```
//!
//! ```compile_fail
//! use cmux_browser_profile::{Migrating, ProfileRoot};
//! fn mid_migration(root: ProfileRoot<Migrating>) {
//!     // `open` is not a method of ProfileRoot<Migrating>: commit or roll back first.
//!     let _open = root.open();
//! }
//! ```
//!
//! The legal path, for comparison (it compiles):
//!
//! ```no_run
//! use cmux_browser_profile::{EngineInfo, LaunchPlan, ProfileRoot};
//! let engine = EngineInfo {
//!     chromium_major: 159, cef_version: String::new(), key_tag: "v10".into(), key_check: String::new(),
//!     cookie_db_version: 24, login_db_version: 43,
//! };
//! let mut locked = ProfileRoot::new("/tmp/none/Chromium", "com.example", "1").acquire().map_err(|e| e.error).unwrap();
//! if let LaunchPlan::Migrate { .. } = locked.plan(engine) {
//!     locked = locked.begin_migration().map_err(|e| e.1).unwrap().commit().map_err(|e| e.1).unwrap();
//! }
//! let open = locked.open().map_err(|e| e.1).unwrap();
//! let _closed = open.close(None).0;
//! ```

use crate::detector::{self, CookieDrop};
use crate::lock::{HeldElsewhere, Holder, RootLock, TryLock};
use crate::plan::{DiskView, EngineInfo, LaunchPlan, RecoveryReason, plan};
use crate::snapshot::{self, Snapshot};
use crate::stamp::{self, ProfileRecord, STAMP_VERSION, Stamp, StampRead, private_dir};
use crate::state::ProfileState;
use crate::store::{self, COOKIE_DBS, Integrity, LOGIN_DBS, STORE_FILES};
use crate::time::{folder_stamp, now_ms, rfc3339};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fmt;
use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// The lifecycle folder beside a root (never in it: Chromium reads the root's folders as profiles).
pub const LIFECYCLE_DIR: &str = "Chromium Lifecycle";

/// Where a root's lifecycle files are.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Paths {
    /// `<bundle dir>/Chromium`.
    pub root: PathBuf,
    /// `<bundle dir>/Chromium Lifecycle`.
    pub lifecycle: PathBuf,
}

impl Paths {
    pub fn for_root(root: impl Into<PathBuf>) -> Paths {
        let root = root.into();
        let lifecycle = root
            .parent()
            .map(|p| p.join(LIFECYCLE_DIR))
            .unwrap_or_else(|| PathBuf::from(LIFECYCLE_DIR));
        Paths { root, lifecycle }
    }
    pub fn stamp(&self) -> PathBuf {
        self.lifecycle.join("stamp.json")
    }
    pub fn lock(&self) -> PathBuf {
        self.lifecycle.join("lifecycle.lock")
    }
    pub fn snapshots(&self) -> PathBuf {
        self.lifecycle.join("snapshots")
    }
    /// Present while a migration runs: names its snapshot.
    pub fn migration_journal(&self) -> PathBuf {
        self.lifecycle.join("migration.json")
    }
    pub fn corrupt(&self) -> PathBuf {
        self.lifecycle.join("corrupt")
    }
    pub fn downgrade(&self, major: u32) -> PathBuf {
        self.lifecycle.join(format!("downgrade-{major}"))
    }
}

#[derive(Debug, Serialize, Deserialize)]
struct MigrationJournal {
    snapshot: Option<String>,
    from_major: u32,
    to_major: u32,
    started_at: String,
    /// `commit` ran. The journal stays until the first `check_after_open` (or `close`): Chromium migrates its own
    /// schemas when it loads the stores after open, so a crash there is still a migration's crash.
    #[serde(default)]
    committed: bool,
    /// The stamp before the migration, put back with the snapshot.
    #[serde(default)]
    previous_stamp: Option<Stamp>,
}

fn read_journal(path: &Path) -> Option<MigrationJournal> {
    std::fs::read(path).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok())
}

fn write_journal(path: &Path, journal: &MigrationJournal) -> io::Result<()> {
    let bytes = serde_json::to_vec_pretty(journal).map_err(io::Error::other)?;
    stamp::write_atomic(path, &bytes)
}

/// A profile root in state `S`.
pub struct ProfileRoot<S> {
    paths: Paths,
    bundle_id: String,
    app_version: String,
    s: S,
}

impl<S> fmt::Debug for ProfileRoot<S> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ProfileRoot")
            .field("root", &self.paths.root)
            .field("state", &std::any::type_name::<S>())
            .finish()
    }
}

/// Not held by this process.
#[derive(Debug)]
pub struct Closed;

/// This process holds the root's lock; Chromium is not running on it.
#[derive(Debug)]
pub struct Locked {
    lock: RootLock,
    stamp: Option<Stamp>,
    stamp_unreadable: Option<String>,
    planned: Option<(EngineInfo, LaunchPlan)>,
    /// What the detector compares with: the stamp read at acquire (the last close before this launch), kept
    /// through a migration; the migration's own stamp only when the root had none.
    baseline: Option<Stamp>,
}

/// A migration is under way: its snapshot is taken and its journal written.
#[derive(Debug)]
pub struct Migrating {
    locked: Locked,
    engine: EngineInfo,
    snapshot: Option<Snapshot>,
}

/// How Chromium runs on an open root.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OpenMode {
    /// On the root, with its key.
    Normal,
    /// On the root with encryption unavailable (the key changed).
    Refused,
    /// On a copy; the original is untouched.
    DowngradeCopy,
}

/// Chromium runs on the root (or, for a downgrade, on its copy).
#[derive(Debug)]
pub struct Open {
    lock: RootLock,
    previous: Option<Stamp>,
    current: Stamp,
    engine: EngineInfo,
    mode: OpenMode,
    chromium_root: PathBuf,
}

/// Why `acquire` returned no lock.
#[derive(Debug)]
pub enum AcquireError {
    HeldElsewhere(HeldElsewhere),
    Io(io::Error),
}

/// `acquire` failed: the root back, unchanged, and why.
#[derive(Debug)]
pub struct NotAcquired {
    pub root: ProfileRoot<Closed>,
    pub error: AcquireError,
}

/// A transition that could not run, with the reason.
#[derive(Debug)]
pub enum TransitionError {
    /// The last plan does not allow it (or there is no plan yet).
    WrongPlan(String),
    Io(io::Error),
}

impl fmt::Display for TransitionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            TransitionError::WrongPlan(why) => write!(f, "not planned: {why}"),
            TransitionError::Io(e) => write!(f, "{e}"),
        }
    }
}

impl From<io::Error> for TransitionError {
    fn from(e: io::Error) -> Self {
        TransitionError::Io(e)
    }
}

impl<S> ProfileRoot<S> {
    pub fn paths(&self) -> &Paths {
        &self.paths
    }
    pub fn bundle_id(&self) -> &str {
        &self.bundle_id
    }
    pub fn app_version(&self) -> &str {
        &self.app_version
    }
    fn to<T>(self, s: T) -> (ProfileRoot<T>, S) {
        (
            ProfileRoot {
                paths: self.paths,
                bundle_id: self.bundle_id,
                app_version: self.app_version,
                s,
            },
            self.s,
        )
    }
    fn holder(&self) -> Holder {
        Holder {
            pid: std::process::id(),
            bundle_id: self.bundle_id.clone(),
            app_version: self.app_version.clone(),
            started_at: rfc3339(now_ms()),
        }
    }
}

impl ProfileRoot<Closed> {
    /// A root at `root` (`~/Library/Application Support/<bundle id>/Chromium`) for this app.
    pub fn new(
        root: impl Into<PathBuf>,
        bundle_id: impl Into<String>,
        app_version: impl Into<String>,
    ) -> Self {
        ProfileRoot {
            paths: Paths::for_root(root),
            bundle_id: bundle_id.into(),
            app_version: app_version.into(),
            s: Closed,
        }
    }

    /// Takes the root's lock, or says who holds it.
    pub fn acquire(self) -> Result<ProfileRoot<Locked>, NotAcquired> {
        self.acquire_with(RootLock::try_acquire)
    }

    /// Waits up to `timeout` for the holder to release the root (a closing instance's handoff), then takes it.
    pub fn wait_for_release(self, timeout: Duration) -> Result<ProfileRoot<Locked>, NotAcquired> {
        self.acquire_with(|path, holder| RootLock::wait_for_release(path, holder, timeout))
    }

    fn acquire_with(
        self,
        take: impl FnOnce(&Path, &Holder) -> io::Result<TryLock>,
    ) -> Result<ProfileRoot<Locked>, NotAcquired> {
        if let Err(e) = private_dir(&self.paths.lifecycle) {
            return Err(NotAcquired { root: self, error: AcquireError::Io(e) });
        }
        let holder = self.holder();
        let lock = match take(&self.paths.lock(), &holder) {
            Ok(TryLock::Held(lock)) => lock,
            Ok(TryLock::Elsewhere(other)) => {
                return Err(NotAcquired { root: self, error: AcquireError::HeldElsewhere(other) });
            }
            Err(e) => return Err(NotAcquired { root: self, error: AcquireError::Io(e) }),
        };
        let (stamp, stamp_unreadable) = match stamp::read(&self.paths.stamp()) {
            StampRead::Absent => (None, None),
            StampRead::Read(s) => (Some(*s), None),
            StampRead::Unreadable(why) => (None, Some(why)),
        };
        Ok(self
            .to(Locked { lock, baseline: stamp.clone(), stamp, stamp_unreadable, planned: None })
            .0)
    }
}

impl ProfileRoot<Locked> {
    /// The stamp read at acquire.
    pub fn stamp(&self) -> Option<&Stamp> {
        self.s.stamp.as_ref()
    }

    /// The last plan.
    pub fn last_plan(&self) -> Option<&LaunchPlan> {
        self.s.planned.as_ref().map(|(_, p)| p)
    }

    /// The plain state: Locked, or the plan's own state (Refused, DowngradeCopy, CorruptRecovering).
    pub fn state(&self) -> ProfileState {
        self.last_plan().map_or(ProfileState::Locked, LaunchPlan::state)
    }

    fn disk_view(&self, engine: &EngineInfo) -> DiskView {
        let root = &self.paths.root;
        let mut view = DiskView {
            stamp_unreadable: self.s.stamp_unreadable.clone(),
            downgrade_path: self.paths.downgrade(engine.chromium_major),
            ..DiskView::default()
        };
        let unclean = self.s.stamp.as_ref().is_some_and(|s| !s.clean_close);
        if let Some(journal) = read_journal(&self.paths.migration_journal())
            // A committed migration whose root was not opened since (a clean stamp) is done; one that Chromium
            // opened and that did not reach its first check (an unclean stamp) died in Chromium's own migration.
            && (!journal.committed || unclean)
        {
            view.interrupted_migration = Some(journal.snapshot.unwrap_or_default());
        }
        for profile in store::profile_dirs(root) {
            let dir = root.join(&profile);
            let files = store::present_store_files(&dir);
            if files.is_empty() {
                continue;
            }
            view.has_stores = true;
            view.metas.insert(
                profile.clone(),
                (store::newest_meta(&dir, &COOKIE_DBS), store::newest_meta(&dir, &LOGIN_DBS)),
            );
            if unclean {
                for file in STORE_FILES {
                    let path = dir.join(file);
                    if path.is_file() && matches!(store::quick_check(&path), Integrity::Corrupt(_))
                    {
                        view.corrupt.push(format!("{profile}/{file}"));
                    }
                }
            }
        }
        view.newest_snapshot =
            snapshot::list(&self.paths.snapshots()).into_iter().next().map(|s| s.name);
        view
    }

    /// Plans the launch of `engine` on this root, and remembers it for the next transition.
    pub fn plan(&mut self, engine: EngineInfo) -> LaunchPlan {
        let view = self.disk_view(&engine);
        let plan = plan(self.s.stamp.as_ref(), &engine, &view);
        self.s.planned = Some((engine, plan.clone()));
        plan
    }

    /// Takes a snapshot of every store now (`reason` names it), then applies the retention.
    pub fn snapshot(&self, reason: &str) -> io::Result<Option<Snapshot>> {
        let major = self.s.planned.as_ref().map_or(0, |(e, _)| e.chromium_major);
        let taken = snapshot::take(
            &self.paths.root,
            &self.paths.snapshots(),
            &self.app_version,
            major,
            reason,
        )?;
        snapshot::prune(&self.paths.snapshots(), now_ms());
        Ok(taken)
    }

    /// Starts the planned migration: takes the snapshot first, records the journal, and only then returns the
    /// `Migrating` root. Fails (and keeps the lock) when the plan is not `Migrate` or the snapshot fails.
    pub fn begin_migration(
        self,
    ) -> Result<ProfileRoot<Migrating>, (ProfileRoot<Locked>, TransitionError)> {
        let Some((engine, LaunchPlan::Migrate { from_major, to_major, .. })) =
            self.s.planned.clone()
        else {
            return Err((
                self,
                TransitionError::WrongPlan("begin_migration needs a Migrate plan".into()),
            ));
        };
        let snapshot = match self.snapshot("migration") {
            Ok(s) => s,
            Err(e) => return Err((self, e.into())),
        };
        let journal = MigrationJournal {
            snapshot: snapshot.as_ref().map(|s| s.name.clone()),
            from_major,
            to_major,
            started_at: rfc3339(now_ms()),
            committed: false,
            previous_stamp: self.s.stamp.clone(),
        };
        if let Err(e) = write_journal(&self.paths.migration_journal(), &journal) {
            return Err((self, e.into()));
        }
        let (root, locked) = self.to(());
        Ok(root.to(Migrating { locked, engine, snapshot }).0)
    }

    /// Restores what the last plan's `CorruptRecovering` names: an interrupted migration's whole snapshot, or the
    /// damaged stores (moved aside to `Chromium Lifecycle/corrupt/<UTC>/`) from the newest snapshot that has them.
    /// Then plans again with the same engine. Returns the restored `<profile>/<file>` paths.
    pub fn recover(&mut self) -> Result<Vec<String>, TransitionError> {
        let Some((engine, LaunchPlan::CorruptRecovering { reason, stores, snapshot: name })) =
            self.s.planned.clone()
        else {
            return Err(TransitionError::WrongPlan(
                "recover needs a CorruptRecovering plan".into(),
            ));
        };
        let parent = self.paths.snapshots();
        let restored = match reason {
            RecoveryReason::InterruptedMigration => {
                let restored = match name
                    .filter(|n| !n.is_empty())
                    .and_then(|n| snapshot::read(&parent.join(n)))
                {
                    Some(snap) => snapshot::restore(&snap, &self.paths.root, None)?,
                    None => Vec::new(),
                };
                // The stores are the old engine's again: so is the stamp.
                let previous =
                    read_journal(&self.paths.migration_journal()).and_then(|j| j.previous_stamp);
                match &previous {
                    Some(stamp) => stamp::write(&self.paths.stamp(), stamp)?,
                    None => remove_if_present(&self.paths.stamp())?,
                }
                self.s.stamp = previous.clone();
                self.s.baseline = previous;
                remove_if_present(&self.paths.migration_journal())?;
                restored
            }
            RecoveryReason::QuickCheckFailed => {
                let aside = self.paths.corrupt().join(folder_stamp(now_ms()));
                let mut restored = Vec::new();
                for db in &stores {
                    for side in store::SIDECARS {
                        let src = self.paths.root.join(format!("{db}{side}"));
                        if src.is_file() {
                            let dst = aside.join(format!("{db}{side}"));
                            private_dir(dst.parent().unwrap_or(&aside))?;
                            std::fs::rename(&src, &dst)?;
                        }
                    }
                    if let Some(snap) =
                        snapshot::list(&parent).into_iter().find(|s| s.files.contains(db))
                    {
                        restored.extend(snapshot::restore(
                            &snap,
                            &self.paths.root,
                            Some(std::slice::from_ref(db)),
                        )?);
                    }
                }
                // The damaged files are aside and the rest passed: the stamp's unclean close is dealt with.
                if let Some(stamp) = self.s.stamp.as_mut() {
                    stamp.clean_close = true;
                    stamp.state = ProfileState::Locked;
                    stamp::write(&self.paths.stamp(), stamp)?;
                }
                restored
            }
        };
        self.plan(engine);
        Ok(restored)
    }

    /// Starts Chromium's turn on the root under the last plan: `Open` (the stamp now names this engine and an
    /// unclean close until `close`), `Refused` (a snapshot first; the stamp keeps the old key's verifier), or
    /// `DowngradeCopy` (copies the root once to the plan's path; the original and its stamp stay as they are).
    /// `Migrate` and `CorruptRecovering` must run first.
    pub fn open(self) -> Result<ProfileRoot<Open>, (ProfileRoot<Locked>, TransitionError)> {
        let Some((engine, plan)) = self.s.planned.clone() else {
            return Err((self, TransitionError::WrongPlan("open needs a plan".into())));
        };
        let now = now_ms();
        let result: Result<(OpenMode, PathBuf, Stamp), TransitionError> = match &plan {
            LaunchPlan::Open => {
                let mut stamp = self.fresh_stamp(&engine, now);
                stamp.clean_close = false;
                stamp.state = ProfileState::Open;
                stamp::write(&self.paths.stamp(), &stamp)
                    .map(|_| (OpenMode::Normal, self.paths.root.clone(), stamp))
                    .map_err(Into::into)
            }
            LaunchPlan::Refused { .. } => (|| {
                self.snapshot("refused")?;
                let mut stamp =
                    self.s.stamp.clone().unwrap_or_else(|| self.fresh_stamp(&engine, now));
                stamp.clean_close = false;
                stamp.state = ProfileState::Refused;
                stamp.written_at = rfc3339(now);
                stamp.written_at_ms = now;
                stamp::write(&self.paths.stamp(), &stamp)?;
                Ok((OpenMode::Refused, self.paths.root.clone(), stamp))
            })(),
            LaunchPlan::DowngradeCopy { path, .. } => (|| {
                if !path.exists() {
                    let tmp = path.with_file_name(format!(
                        ".{}.tmp",
                        path.file_name()
                            .map(|n| n.to_string_lossy().into_owned())
                            .unwrap_or_default()
                    ));
                    if tmp.exists() {
                        std::fs::remove_dir_all(&tmp)?;
                    }
                    snapshot::clone_or_copy(&self.paths.root, &tmp)?;
                    std::fs::rename(&tmp, path)?;
                }
                let stamp = self.s.stamp.clone().unwrap_or_else(|| self.fresh_stamp(&engine, now));
                Ok((OpenMode::DowngradeCopy, path.clone(), stamp))
            })(),
            LaunchPlan::Migrate { .. } => Err(TransitionError::WrongPlan("migrate first".into())),
            LaunchPlan::CorruptRecovering { .. } => {
                Err(TransitionError::WrongPlan("recover first".into()))
            }
        };
        match result {
            Err(e) => Err((self, e)),
            Ok((mode, chromium_root, current)) => {
                let (root, locked) = self.to(());
                Ok(root
                    .to(Open {
                        lock: locked.lock,
                        previous: locked.baseline,
                        current,
                        engine,
                        mode,
                        chromium_root,
                    })
                    .0)
            }
        }
    }

    /// The stamp of this engine on this root as it is on disk now, keeping the old stamp's counts and clears.
    fn fresh_stamp(&self, engine: &EngineInfo, now: i64) -> Stamp {
        stamp_for(
            &self.paths,
            &self.bundle_id,
            &self.app_version,
            self.s.stamp.as_ref(),
            engine,
            now,
        )
    }

    /// Releases the lock without opening.
    pub fn release(self) -> ProfileRoot<Closed> {
        let (root, locked) = self.to(Closed);
        locked.lock.release();
        root
    }
}

fn remove_if_present(path: &Path) -> io::Result<()> {
    match std::fs::remove_file(path) {
        Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}

fn count_from_disk(root: &Path, profile: &str) -> Option<u64> {
    store::cookie_db(&root.join(profile)).and_then(|db| store::count_persistent_cookies(&db))
}

impl ProfileRoot<Migrating> {
    /// The migration's snapshot (None: the root had no stores).
    pub fn snapshot(&self) -> Option<&Snapshot> {
        self.s.snapshot.as_ref()
    }

    /// The stores now belong to the engine: the stamp names it (with the counts on disk), the journal goes, and
    /// the root is planned again (`Open`).
    pub fn commit(self) -> Result<ProfileRoot<Locked>, (ProfileRoot<Migrating>, TransitionError)> {
        let now = now_ms();
        let staged = (|| -> io::Result<Stamp> {
            let root = &self.paths.root;
            let mut stamp = stamp_for(
                &self.paths,
                &self.bundle_id,
                &self.app_version,
                self.s.locked.stamp.as_ref(),
                &self.s.engine,
                now,
            );
            for (profile, record) in stamp.profiles.iter_mut() {
                record.persistent_cookies =
                    count_from_disk(root, profile).or(record.persistent_cookies);
            }
            stamp::write(&self.paths.stamp(), &stamp)?;
            let journal_path = self.paths.migration_journal();
            if let Some(mut journal) = read_journal(&journal_path) {
                journal.committed = true;
                write_journal(&journal_path, &journal)?;
            }
            Ok(stamp)
        })();
        match staged {
            Err(e) => Err((self, e.into())),
            Ok(stamp) => {
                let (root, migrating) = self.to(());
                let engine = migrating.engine;
                let baseline = migrating.locked.baseline.or_else(|| Some(stamp.clone()));
                let mut locked = root
                    .to(Locked {
                        lock: migrating.locked.lock,
                        stamp: Some(stamp),
                        stamp_unreadable: None,
                        planned: None,
                        baseline,
                    })
                    .0;
                locked.plan(engine);
                Ok(locked)
            }
        }
    }

    /// The migration failed: puts the snapshot back byte for byte (removing journals and WALs written since),
    /// drops the journal, and plans `Refused`: Chromium must not start with a key that could not move the stores.
    pub fn rollback(
        self,
    ) -> Result<ProfileRoot<Locked>, (ProfileRoot<Migrating>, TransitionError)> {
        let undone = (|| -> io::Result<()> {
            if let Some(snap) = &self.s.snapshot {
                snapshot::restore(snap, &self.paths.root, None)?;
            }
            remove_if_present(&self.paths.migration_journal())
        })();
        match undone {
            Err(e) => Err((self, e.into())),
            Ok(()) => {
                let (root, migrating) = self.to(());
                let Locked { lock, stamp, stamp_unreadable, baseline, .. } = migrating.locked;
                let plan = LaunchPlan::Refused { reason: "the migration was rolled back".into() };
                Ok(root
                    .to(Locked {
                        lock,
                        stamp,
                        stamp_unreadable,
                        baseline,
                        planned: Some((migrating.engine, plan)),
                    })
                    .0)
            }
        }
    }
}

/// A stamp of `engine` on `root`'s disk now, keeping `previous`'s counts and clears.
fn stamp_for(
    paths: &Paths,
    bundle_id: &str,
    app_version: &str,
    previous: Option<&Stamp>,
    engine: &EngineInfo,
    now: i64,
) -> Stamp {
    let mut profiles = BTreeMap::new();
    for profile in store::profile_dirs(&paths.root) {
        let dir = paths.root.join(&profile);
        if store::present_store_files(&dir).is_empty() {
            continue;
        }
        let old = previous.and_then(|s| s.profiles.get(&profile));
        profiles.insert(
            profile.clone(),
            ProfileRecord {
                cookie_db: store::newest_meta(&dir, &COOKIE_DBS),
                login_db: store::newest_meta(&dir, &LOGIN_DBS),
                persistent_cookies: old.and_then(|o| o.persistent_cookies),
                cleared_at_ms: old.and_then(|o| o.cleared_at_ms),
            },
        );
    }
    Stamp {
        stamp_version: STAMP_VERSION,
        chromium_major: engine.chromium_major,
        cef_version: engine.cef_version.clone(),
        app_version: app_version.to_string(),
        bundle_id: bundle_id.to_string(),
        key_tag: engine.key_tag.clone(),
        key_check: engine.key_check.clone(),
        profiles,
        clean_close: true,
        state: ProfileState::Locked,
        written_at: rfc3339(now),
        written_at_ms: now,
    }
}

impl ProfileRoot<Open> {
    /// How Chromium runs.
    pub fn mode(&self) -> OpenMode {
        self.s.mode
    }

    /// The folder to give Chromium as its root: the root, or the downgrade copy.
    pub fn chromium_root(&self) -> &Path {
        &self.s.chromium_root
    }

    /// The plain state.
    pub fn state(&self) -> ProfileState {
        match self.s.mode {
            OpenMode::Normal => ProfileState::Open,
            OpenMode::Refused => ProfileState::Refused,
            OpenMode::DowngradeCopy => ProfileState::DowngradeCopy,
        }
    }

    /// The worst cookie drop of `counts_now` (persistent cookies per profile folder, as Chromium loaded them)
    /// against the last clean close. None in Refused or DowngradeCopy mode.
    /// The first check after a migration also ends it: Chromium loaded the stores, so its own schema migration
    /// is past (the journal goes; a crash before this call is recovered from the snapshot at the next acquire).
    pub fn check_after_open(&self, counts_now: &BTreeMap<String, u64>) -> Option<CookieDrop> {
        if self.s.mode == OpenMode::Normal {
            let _ = remove_if_present(&self.paths.migration_journal());
        }
        if self.s.mode != OpenMode::Normal {
            return None;
        }
        let previous = self.s.previous.as_ref()?;
        let cleared: BTreeMap<String, i64> = self
            .s
            .current
            .profiles
            .iter()
            .filter_map(|(p, r)| r.cleared_at_ms.map(|t| (p.clone(), t)))
            .collect();
        detector::check(
            previous,
            counts_now,
            &cleared,
            &self.app_version,
            self.s.engine.chromium_major,
            &self.s.engine.key_tag,
        )
    }

    /// The person cleared `profile`'s cookies (Clear Browsing Data, all time): a drop from here is theirs, not a
    /// wipe, and the snapshots forget that profile's cookies too.
    pub fn record_clear(&mut self, profile: &str) -> io::Result<()> {
        let now = now_ms();
        self.s.current.profiles.entry(profile.to_string()).or_default().cleared_at_ms = Some(now);
        snapshot::forget_cookies(&self.paths.snapshots(), profile);
        if self.s.mode == OpenMode::DowngradeCopy {
            return Ok(());
        }
        stamp::write(&self.paths.stamp(), &self.s.current)
    }

    /// Closes the root after Chromium shut down (its stores flushed): writes the clean-close stamp with `counts`
    /// (None: counted from the cookie files) and releases the lock. The stamp error, if any, comes back with the
    /// closed root; the lock is released either way.
    pub fn close(
        self,
        counts: Option<&BTreeMap<String, u64>>,
    ) -> (ProfileRoot<Closed>, io::Result<()>) {
        let now = now_ms();
        let mode = self.s.mode;
        if mode == OpenMode::Normal {
            let _ = remove_if_present(&self.paths.migration_journal());
        }
        let mut stamp = self.s.current.clone();
        let written = match mode {
            OpenMode::DowngradeCopy => Ok(()),
            OpenMode::Normal | OpenMode::Refused => {
                stamp.state = ProfileState::Closing;
                if mode == OpenMode::Normal {
                    let root = &self.paths.root;
                    for profile in store::profile_dirs(root) {
                        if store::present_store_files(&root.join(&profile)).is_empty() {
                            continue;
                        }
                        let dir = root.join(&profile);
                        let record = stamp.profiles.entry(profile.clone()).or_default();
                        record.cookie_db = store::newest_meta(&dir, &COOKIE_DBS);
                        record.login_db = store::newest_meta(&dir, &LOGIN_DBS);
                        let counted = counts
                            .and_then(|c| c.get(&profile).copied())
                            .or_else(|| count_from_disk(root, &profile));
                        if counted.is_some() {
                            record.persistent_cookies = counted;
                        }
                    }
                }
                stamp.clean_close = true;
                stamp.state = ProfileState::Closed;
                stamp.written_at = rfc3339(now);
                stamp.written_at_ms = now;
                stamp::write(&self.paths.stamp(), &stamp)
            }
        };
        let (root, open) = self.to(Closed);
        open.lock.release();
        (root, written)
    }
}
