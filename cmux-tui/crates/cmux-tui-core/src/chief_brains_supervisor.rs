//! Process lifetime, idle deadlines, and handoff of named Chief homes.

use super::*;

impl Supervisor {
    pub(super) fn run(&mut self, inbox: &mpsc::Receiver<Signal>) {
        loop {
            let signal = match self.next_deadline() {
                Some(at) => {
                    match inbox.recv_timeout(at.saturating_duration_since(Instant::now())) {
                        Ok(signal) => Some(signal),
                        Err(mpsc::RecvTimeoutError::Timeout) => None,
                        Err(mpsc::RecvTimeoutError::Disconnected) => return,
                    }
                }
                None => match inbox.recv() {
                    Ok(signal) => Some(signal),
                    Err(_) => return,
                },
            };
            match signal {
                Some(Signal::Shutdown(done)) => {
                    self.shutdown(inbox);
                    let _ = done.send(());
                    return;
                }
                Some(signal) => {
                    let counted = !matches!(signal, Signal::Exited { .. });
                    self.handle(signal);
                    self.on_time();
                    self.publish_kept(counted);
                }
                None => {
                    self.on_time();
                    self.publish_kept(false);
                }
            }
        }
    }

    /// Publishes what keeps the owner ([`Slot::kept`]) after a signal or a
    /// deadline: the brains with a process or a pending restart, and, when
    /// `counted`, one queued signal fewer. The owner's keepers watch reads
    /// it again when it changed (its client presence wake).
    fn publish_kept(&self, counted: bool) {
        use std::sync::atomic::Ordering;
        let Some(mux) = self.mux.upgrade() else { return };
        let slot = &mux.chiefs().brains;
        let live =
            self.brains.values().filter(|b| b.process.is_some() || b.retry_at.is_some()).count();
        let before = slot.kept();
        slot.live.store(live, Ordering::Release);
        if counted {
            slot.handled();
        }
        if slot.kept() != before {
            mux.clients.notify_client_presence();
        }
    }

    fn next_deadline(&self) -> Option<Instant> {
        self.brains
            .values()
            .flat_map(|b| {
                // The same test as `on_time`'s idle stop: a typing brain is
                // not stopped, so its idle deadline would stay in the past
                // and the thread would wait zero, again and again. The end of
                // its typing sets `last_activity`, from which the stop counts.
                let idle = (b.process.is_some() && !b.stopping && b.typing.is_empty())
                    .then_some(b.last_activity + IDLE);
                [b.retry_at, idle]
            })
            .flatten()
            .min()
    }

    fn handle(&mut self, signal: Signal) {
        match signal {
            Signal::Message { conversation, author } => {
                for chief in self.woken_by(&conversation, &author) {
                    self.wake(&chief);
                }
            }
            Signal::Typing { conversation, participant, on } => {
                let Some(brain) = self.brains.get_mut(&participant) else { return };
                brain.last_activity = Instant::now();
                if on {
                    brain.typing.insert(conversation);
                } else {
                    brain.typing.remove(&conversation);
                    if brain.typing.is_empty() && brain.restart && !brain.stopping {
                        brain.terminate();
                    }
                }
            }
            Signal::Created(record, reply) => {
                if !is_default(&record) {
                    self.wake(&record.id);
                }
                if let Some(reply) = reply {
                    let running = self.brains.get(&record.id).is_some_and(|b| b.process.is_some());
                    let held = lock_held(
                        &brain_home(&self.config.home, &record.id).join("state/host.lock"),
                    );
                    let _ = reply.send(if running || held {
                        BrainStart::Started
                    } else if crate::agent_launch::disabled() {
                        BrainStart::NotStarted("launch_disabled")
                    } else {
                        BrainStart::NotStarted("error")
                    });
                }
            }
            Signal::Updated(record) => {
                let Some(brain) = self.brains.get_mut(&record.id) else { return };
                // Not running, unchanged, or already stopping for good.
                if brain.process.is_none()
                    || brain.prompt == prompt_key(&record)
                    || (brain.stopping && !brain.restart)
                {
                    return;
                }
                brain.restart = true;
                if brain.typing.is_empty() {
                    brain.terminate();
                }
            }
            Signal::Deleted(chief) => {
                if let Some(brain) = self.brains.get_mut(&chief) {
                    brain.restart = false;
                    brain.pending_wake = false;
                    brain.retry_at = None;
                    brain.deleted = true;
                    brain.terminate();
                    if brain.process.is_some() {
                        return;
                    }
                }
                let mux_home = brain_home(&self.config.home, &chief);
                stop_lock_holder(&mux_home.join("state/host.lock"));
                self.end_sessions(&chief);
                self.brains.remove(&chief);
            }
            Signal::Control(chief, reply) => {
                // As a message: a brain that is ending (idle stop, exit 0)
                // starts again after its exit (`pending_wake`).
                self.wake(&chief);
                if let Some(reply) = reply {
                    let running = self.brains.get(&chief).is_some_and(|b| b.process.is_some());
                    let _ = reply.send(running);
                }
            }
            Signal::Exited { chief, pid, success } => self.exited(&chief, pid, success),
            Signal::Shutdown(_) => {}
        }
    }

    /// The Chiefs a message by `author` in `conversation` starts: each
    /// participant that is a Chief (not the default, not the author) when the
    /// author is a person or a Chief.
    fn woken_by(&self, conversation: &str, author: &str) -> Vec<String> {
        let Some(mux) = self.mux.upgrade() else { return Vec::new() };
        let head = match mux.with_conversations(|store| store.head(conversation)) {
            Ok(Some(head)) => head,
            _ => return Vec::new(),
        };
        let chiefs: BTreeSet<String> = list_chiefs(&mux).into_iter().map(|r| r.id).collect();
        let by_person = head
            .participants
            .iter()
            .any(|p| p.id == author && p.kind == cmux_conversation::ParticipantKind::Human);
        if !by_person && !chiefs.contains(author) {
            return Vec::new();
        }
        head.participants
            .iter()
            .map(|p| p.id.clone())
            .filter(|id| id != author && id != DEFAULT_CHIEF && chiefs.contains(id))
            .collect()
    }

    fn wake(&mut self, chief: &str) {
        let brain = self.brains.entry(chief.to_owned()).or_insert_with(Brain::new);
        brain.last_activity = Instant::now();
        if brain.process.is_some() {
            brain.pending_wake = true;
            return;
        }
        // A brain that failed starts again at its retry time, not per message.
        if brain.retry_at.is_some_and(|at| at > Instant::now()) {
            return;
        }
        brain.retry_at = None;
        self.spawn(chief);
    }

    fn exited(&mut self, chief: &str, pid: u32, success: bool) {
        let Some(brain) = self.brains.get_mut(chief) else { return };
        if brain.process.as_ref().map(|p| p.pid) != Some(pid) {
            return;
        }
        brain.process = None;
        brain.typing.clear();
        if brain.deleted {
            self.brains.remove(chief);
            self.end_sessions(chief);
            return;
        }
        let expected = std::mem::take(&mut brain.stopping);
        let woken = std::mem::take(&mut brain.pending_wake);
        if std::mem::take(&mut brain.restart) || (woken && (expected || success)) {
            brain.failures = 0;
            self.spawn(chief);
            return;
        }
        if expected || success {
            brain.failures = 0;
            return;
        }
        if brain.started_at.elapsed() >= HEALTHY_RUN {
            brain.failures = 0;
        }
        brain.back_off();
    }

    fn on_time(&mut self) {
        let now = Instant::now();
        let mut retry = Vec::new();
        for (chief, brain) in &mut self.brains {
            if brain.retry_at.is_some_and(|at| at <= now) {
                brain.retry_at = None;
                if brain.last_activity.elapsed() < IDLE {
                    retry.push(chief.clone());
                }
            }
            if brain.process.is_some()
                && !brain.stopping
                && brain.typing.is_empty()
                && brain.last_activity + IDLE <= now
            {
                brain.restart = false;
                brain.pending_wake = false;
                brain.terminate();
            }
        }
        for chief in retry {
            self.spawn(&chief);
        }
    }

    fn spawn(&mut self, chief: &str) {
        let Some(mux) = self.mux.upgrade() else { return };
        let Some(record) = list_chiefs(&mux).into_iter().find(|r| r.id == chief) else {
            self.brains.remove(chief);
            return;
        };
        if is_default(&record) {
            return;
        }
        // cx-tgf4h: no brain while agents are off in this build session (its
        // turns could not start an agent; it would only hold the message).
        if crate::agent_launch::disabled() {
            let brain = self.brains.entry(chief.to_owned()).or_insert_with(Brain::new);
            if !std::mem::replace(&mut brain.lock_noted, true) {
                eprintln!(
                    "cmux-tui: Chief brain {chief} does not start: {}",
                    crate::agent_launch::MESSAGE
                );
            }
            return;
        }
        let mux_home = brain_home(&self.config.home, chief);
        if !sockets_fit(&mux_home) {
            let brain = self.brains.entry(chief.to_owned()).or_insert_with(Brain::new);
            if !std::mem::replace(&mut brain.lock_noted, true) {
                eprintln!(
                    "cmux-tui: Chief brain {chief} cannot start: {} is too long for its sockets",
                    mux_home.display()
                );
            }
            return;
        }
        // Two ids with the same tail would share a directory: the first keeps it.
        let owner = std::fs::read_to_string(mux_home.join("chief-id")).unwrap_or_default();
        if !owner.trim().is_empty() && owner.trim() != chief {
            let brain = self.brains.entry(chief.to_owned()).or_insert_with(Brain::new);
            if !std::mem::replace(&mut brain.lock_noted, true) {
                eprintln!(
                    "cmux-tui: Chief brain {chief} cannot start: {} is Chief {}'s",
                    mux_home.display(),
                    owner.trim()
                );
            }
            return;
        }
        // A brain this daemon did not start (one an earlier owner left)
        // holds the lock: keep it; a new token would only end its binding.
        if lock_held(&brain_home(&self.config.home, chief).join("state/host.lock")) {
            let brain = self.brains.entry(chief.to_owned()).or_insert_with(Brain::new);
            if !std::mem::replace(&mut brain.lock_noted, true) {
                eprintln!("cmux-tui: Chief brain {chief} already runs (its lock is held)");
            }
            return;
        }
        match self.launch(&mux, &record) {
            Ok(process) => {
                let brain = self.brains.entry(chief.to_owned()).or_insert_with(Brain::new);
                brain.process = Some(process);
                brain.lock_noted = false;
                brain.started_at = Instant::now();
                brain.prompt = prompt_key(&record);
            }
            Err(error) => {
                eprintln!("cmux-tui: Chief brain {chief} did not start: {error:#}");
                self.brains.entry(chief.to_owned()).or_insert_with(Brain::new).back_off();
            }
        }
    }

    /// SIGTERM every brain, wait (bounded) for their exits, then SIGKILL
    /// what is left: a brain must not outlive its owner unseen.
    fn shutdown(&mut self, inbox: &mpsc::Receiver<Signal>) {
        for brain in self.brains.values_mut() {
            brain.restart = false;
            brain.pending_wake = false;
            brain.retry_at = None;
            brain.terminate();
        }
        let deadline = Instant::now() + SHUTDOWN_GRACE;
        while self.brains.values().any(|b| b.process.is_some()) {
            match inbox.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                Ok(Signal::Exited { chief, pid, .. }) => {
                    if let Some(brain) = self.brains.get_mut(&chief)
                        && brain.process.as_ref().map(|p| p.pid) == Some(pid)
                    {
                        brain.process = None;
                    }
                }
                Ok(_) => {}
                Err(_) => break,
            }
        }
        for brain in self.brains.values() {
            if let Some(process) = &brain.process {
                process.signal(SIGKILL);
            }
        }
    }
}

/// Blocks until child `pid` has exited, without reaping it (`WNOWAIT`);
/// whether it waits as a zombie now.
#[cfg(unix)]
pub(super) fn wait_exited(pid: u32) -> bool {
    let id = libc::id_t::from(pid);
    loop {
        // SAFETY: a zeroed siginfo_t is a valid out buffer for waitid.
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        // SAFETY: waitid writes only into `info`; WNOWAIT leaves the child
        // waitable for Child::wait.
        let done =
            unsafe { libc::waitid(libc::P_PID, id, &mut info, libc::WEXITED | libc::WNOWAIT) };
        if done == 0 {
            return true;
        }
        if std::io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
            return false;
        }
    }
}

/// Whether a process holds `lock` (`flock`, as optchat-chief's lock.rs
/// takes it). A missing file means no brain.
pub(super) fn lock_held(lock: &Path) -> bool {
    #[cfg(unix)]
    {
        let Ok(file) = std::fs::OpenOptions::new().read(true).open(lock) else { return false };
        lock_held_on(file)
    }
    #[cfg(not(unix))]
    {
        let _ = lock;
        false
    }
}

/// [`lock_held`] on the lock file opened as `file`.
/// The look never leaves a lock behind (a brain that starts meanwhile must find its lock free,
/// also while a child the server forked meanwhile has this descriptor). A look that fails reads
/// as held, as before.
#[cfg(unix)]
fn lock_held_on(file: std::fs::File) -> bool {
    use cmux_file_lock::{FileLock, Kind};
    FileLock::held_elsewhere(&file, Kind::Exclusive).unwrap_or(true)
}

/// Removes deleted Chief `chief`'s brain folder: a real folder only (never a link out of the
/// Chief home), whose `chief-id` names that Chief (never another Chief's with the same id tail),
/// and never while a brain still holds its lock (a stale holder that has not exited yet keeps
/// it; the folder then stays).
pub(super) fn remove_brain_home(dir: &Path, chief: &str) {
    let owner = std::fs::read_to_string(dir.join("chief-id")).unwrap_or_default();
    if !std::fs::symlink_metadata(dir).is_ok_and(|m| m.is_dir())
        || owner.trim() != chief
        || lock_held(&dir.join("state/host.lock"))
    {
        return;
    }
    if let Err(error) = std::fs::remove_dir_all(dir) {
        eprintln!("cmux-tui: removing {}: {error}", dir.display());
    }
}

/// SIGTERM to the process that holds `lock` (a brain an earlier owner left),
/// by the pid optchat-chief writes in it.
fn stop_lock_holder(lock: &Path) {
    #[cfg(unix)]
    if lock_held(lock)
        && let Some(pid) = std::fs::read_to_string(lock)
            .ok()
            .and_then(|text| text.split_whitespace().next()?.parse::<i32>().ok())
            .filter(|pid| *pid > 1)
    {
        // SAFETY: kill and getpgid have no memory preconditions; the lock
        // is held, so its recorded holder is alive. A group leader (as this
        // supervisor starts brains) gets the signal for its whole group.
        let target = if unsafe { libc::getpgid(pid) } == pid { -pid } else { pid };
        // SAFETY: as above.
        unsafe { libc::kill(target, libc::SIGTERM) };
    }
    #[cfg(not(unix))]
    let _ = lock;
}

fn is_default(record: &ChiefRecord) -> bool {
    record.is_default || record.id == DEFAULT_CHIEF
}

/// The live Chiefs of `mux`'s registry (opened on first use).
pub(super) fn list_chiefs(mux: &Mux) -> Vec<ChiefRecord> {
    let mut store = mux.chiefs().store.lock().unwrap_or_else(PoisonError::into_inner);
    if store.is_none() {
        match ChiefStore::open(mux.session_state_directory().as_deref()) {
            Ok(opened) => *store = Some(opened),
            Err(_) => return Vec::new(),
        }
    }
    store.as_ref().and_then(|s| s.list().ok()).unwrap_or_default()
}

#[cfg(test)]
mod supervisor_idle_tests {
    use super::*;

    fn supervisor() -> Supervisor {
        let (sender, _) = mpsc::channel();
        Supervisor {
            mux: Weak::new(),
            socket: PathBuf::new(),
            config: BrainsConfig {
                executable: PathBuf::new(),
                home: PathBuf::new(),
                app: AppValues::default(),
            },
            brains: BTreeMap::new(),
            sender,
        }
    }

    /// A running brain still typing past the idle stop is not stopped
    /// (`on_time` waits for its turn to end), so its idle deadline must not
    /// stay in the past: the supervisor thread waited zero, found nothing to
    /// do and ran again, a core at 100% in the app's headless owner for as
    /// long as the turn kept its typing on.
    #[test]
    fn a_brain_typing_past_the_idle_stop_leaves_no_past_deadline() {
        let now = Instant::now();
        let Some(long_ago) = now.checked_sub(IDLE + Duration::from_secs(60)) else { return };
        let mut supervisor = supervisor();
        let mut brain = Brain::new();
        // Reaped: the test's terminate (if any) signals nothing.
        brain.process = Some(Process { pid: 0, reaped: Arc::new(Mutex::new(true)) });
        brain.last_activity = long_ago;
        brain.typing.insert("conversation".into());
        supervisor.brains.insert("chief".into(), brain);

        supervisor.on_time();
        let brain = &supervisor.brains["chief"];
        assert!(!brain.stopping, "a typing brain is not stopped for idleness");
        assert!(
            supervisor.next_deadline().is_none_or(|at| at > now),
            "the supervisor's next wait is zero: it would spin"
        );

        // The turn ends: the idle stop counts from then.
        supervisor.handle(Signal::Typing {
            conversation: "conversation".into(),
            participant: "chief".into(),
            on: false,
        });
        let deadline = supervisor.next_deadline().expect("an idle brain has its stop due");
        assert!(deadline >= now + IDLE - Duration::from_secs(1));
    }
}

#[cfg(all(test, unix))]
mod lock_probe_tests {
    use super::*;

    /// A look at a free brain lock leaves it free, also while a child the server forked
    /// meanwhile has the look's descriptor: else a brain that starts then exits as a second
    /// brain, and the next look reports a brain that is not there.
    #[test]
    fn a_look_at_a_free_brain_lock_leaves_it_free_while_a_forked_child_keeps_its_descriptor() {
        let dir = crate::fork_tests::Scratch::new("chief_brains");
        let lock = dir.path().join("host.lock");
        std::fs::write(&lock, b"").unwrap();
        let look = std::fs::File::open(&lock).unwrap();
        let keeper = crate::fork_tests::Keeper::fork();
        let held = lock_held_on(look);
        let free = crate::fork_tests::free(&lock);
        drop(keeper);
        assert!(!held, "a free brain lock read as held");
        assert!(free, "the look left the brain lock held");
    }
}

#[cfg(all(test, unix))]
mod host_log_tests {
    use super::*;

    /// A brain's log does not grow for the brain's whole life: a launch moves a log over the
    /// limit aside (one older log kept) and starts a new one.
    #[test]
    fn a_launch_rotates_a_host_log_over_the_limit() {
        let dir = std::env::temp_dir().join(format!("cmux-chief-log-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("host.log");
        let limit = usize::try_from(HOST_LOG_ROTATE_BYTES).unwrap();
        std::fs::write(&log, vec![b'x'; limit + 1]).unwrap();
        drop(open_host_log(&log).unwrap());
        assert_eq!(std::fs::metadata(&log).unwrap().len(), 0, "a new log starts");
        let kept = dir.join("host.log.1");
        assert_eq!(std::fs::metadata(&kept).unwrap().len(), HOST_LOG_ROTATE_BYTES + 1);

        // A log under the limit is appended to.
        std::fs::write(&log, b"small").unwrap();
        use std::io::Write as _;
        open_host_log(&log).unwrap().write_all(b" more").unwrap();
        assert_eq!(std::fs::read(&log).unwrap(), b"small more");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
