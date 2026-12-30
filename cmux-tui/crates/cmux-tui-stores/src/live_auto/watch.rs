use super::*;

/// One checkout's watcher thread.
pub struct Watch {
    pub root: PathBuf,
    pub emit: Emit,
    pub(super) stats: Arc<Mutex<Stats>>,
    pub(super) error: Arc<Mutex<Option<String>>>,
    pub state: Option<PathBuf>,
    pub(super) file: Arc<Mutex<()>>,
    pub probe: Arc<dyn Fn(&Path) -> Live + Send + Sync>,
    /// The app FFI closure, when known already (tests); else read at start.
    pub ffi: Option<FfiClosure>,
}

impl Watch {
    pub(super) fn fail(&self, message: String) {
        eprintln!("cmux-tui: live auto: {}: {message}", self.root.display());
        *lock(&self.error) = Some(message);
    }

    pub(super) fn run(self, wake: Sender<Wake>, wakes: Receiver<Wake>) {
        // Armed first: a save while the rules load waits in the channel.
        let sender = wake;
        let mut watcher = match notify::recommended_watcher(move |event| {
            let _ = sender.send(Wake::Fs(event));
        }) {
            Ok(watcher) => watcher,
            Err(error) => return self.fail(format!("watch: {error}")),
        };
        if let Err(error) = arm(&mut watcher, &self.root) {
            return self.fail(format!("watch {}: {error}", self.root.display()));
        }
        let receipts = rust_live_dir();
        if let Some(dir) = &receipts {
            let _ = std::fs::create_dir_all(dir);
            let _ = watcher.watch(dir, RecursiveMode::NonRecursive);
        }
        let ffi = match self.ffi.clone() {
            Some(ffi) => ffi,
            None => ffi_closure(&self.root).unwrap_or_else(|error| {
                self.fail(format!("{error}; app FFI inputs are routed as daemon Rust only"));
                FfiClosure::default()
            }),
        };
        let mut rules = match Rules::load(&self.root, ffi) {
            Ok(rules) => rules,
            Err(error) => return self.fail(error),
        };
        // Receipts that came while no daemon ran (rust-live swapped this one).
        self.check_receipt(receipts.as_deref());
        loop {
            let first = match wakes.recv_timeout(Duration::from_secs(60)) {
                Ok(Wake::Stop) | Err(RecvTimeoutError::Disconnected) => return,
                Ok(Wake::Fs(event)) => event,
                Err(RecvTimeoutError::Timeout) => {
                    self.check_receipt(receipts.as_deref());
                    continue;
                }
            };
            let began = Instant::now();
            let mut paths: Vec<PathBuf> = Vec::new();
            let mut receipt = false;
            let mut new_dirs = Vec::new();
            let mut take = |event: notify::Result<notify::Event>| {
                let Ok(event) = event else { return };
                if matches!(event.kind, EventKind::Access(_)) {
                    return;
                }
                for path in event.paths {
                    if receipts.as_deref().is_some_and(|dir| path.parent() == Some(dir)) {
                        receipt |= path.file_name().is_some_and(|n| n == "last.json");
                    } else {
                        if matches!(event.kind, EventKind::Create(_)) && path.is_dir() {
                            new_dirs.push(path.clone());
                        }
                        paths.push(path);
                    }
                }
            };
            take(first);
            // The burst: until QUIET passes with no event, at most MAX_BURST.
            let mut stopped = false;
            loop {
                let left = MAX_BURST.saturating_sub(began.elapsed());
                if left.is_zero() {
                    break;
                }
                match wakes.recv_timeout(QUIET.min(left)) {
                    Ok(Wake::Fs(event)) => take(event),
                    Ok(Wake::Stop) | Err(RecvTimeoutError::Disconnected) => {
                        stopped = true;
                        break;
                    }
                    Err(RecvTimeoutError::Timeout) => break,
                }
            }
            if stopped {
                return;
            }
            for dir in &new_dirs {
                if relevant(&self.root, dir).is_some() {
                    let _ = arm(&mut watcher, dir);
                }
            }
            let mut seen = HashSet::new();
            let rels: Vec<String> = paths
                .iter()
                .filter(|p| !p.is_dir())
                .filter_map(|p| relevant(&self.root, p))
                .filter(|p| seen.insert(p.clone()))
                .collect();
            if !rels.is_empty() {
                self.dispatch(&rules, &rels, began);
                // After the dispatch, never before it: the FFI closure takes
                // seconds to read (live_apply.py --ffi-closure), and only a
                // later save can depend on it.
                let manifest = rels.iter().any(|p| p.ends_with("Cargo.toml"));
                if manifest
                    || rels.iter().any(|p| {
                        p == rules::RULES_FILE || p == rules::MAP_FILE || p == rules::CLASSES_FILE
                    })
                {
                    let ffi = if manifest {
                        ffi_closure(&self.root).unwrap_or_else(|_| rules.ffi.clone())
                    } else {
                        rules.ffi.clone()
                    };
                    match Rules::load(&self.root, ffi) {
                        Ok(new) => rules = new,
                        Err(error) => self.fail(error),
                    }
                }
            }
            if receipt {
                self.check_receipt(receipts.as_deref());
            }
        }
    }

    /// Classifies, routes and reports one burst; returns its trigger time.
    pub fn dispatch(&self, rules: &Rules, rels: &[String], began: Instant) -> Option<f64> {
        let files = saved_files(&self.root, rels);
        let live = (self.probe)(&self.root);
        let dispatches = plan(rules, &files, live);
        // The latest save in the burst: what the person waits on.
        let saved_at =
            rels.iter().filter_map(|p| mtime_secs(&self.root.join(p))).fold(f64::NAN, f64::max);
        let now = now_secs();
        let since_event = began.elapsed().as_secs_f64();
        // fs event to dispatch: from the last save's mtime when it is known
        // (it counts the event's delivery too), else from the burst's first event.
        let trigger =
            if saved_at.is_finite() && now >= saved_at { now - saved_at } else { since_event };
        let trigger_ms = round_ms(trigger);
        {
            let mut stats = lock(&self.stats);
            stats.bursts = stats.bursts.saturating_add(1);
            stats.saves = stats.saves.saturating_add(u64::try_from(rels.len()).unwrap_or(u64::MAX));
            if dispatches.is_empty() {
                stats.no_app = stats.no_app.saturating_add(1);
            } else {
                if stats.trigger_ms.len() >= SAMPLES {
                    stats.trigger_ms.pop_front();
                }
                stats.trigger_ms.push_back(trigger_ms);
            }
        }
        if dispatches.is_empty() {
            return None;
        }
        let mut handed = Vec::new();
        for dispatch in &dispatches {
            match dispatch.action {
                Action::Observed | Action::Report => {
                    (self.emit)(event(&self.root, dispatch, trigger_ms));
                }
                Action::HandOff => handed.push(Pending {
                    worktree: self.root.clone(),
                    layer: dispatch.layer.as_str().to_string(),
                    paths: dispatch.paths.clone(),
                    saved_at: if saved_at.is_finite() { saved_at } else { now - since_event },
                    dispatched_at: now,
                    trigger_ms,
                }),
            }
        }
        if !handed.is_empty()
            && let Some(dir) = &self.state
        {
            let _guard = lock(&self.file);
            let mut state = load_state(dir);
            state.pending.extend(handed);
            store_state(dir, &state);
        }
        Some(trigger_ms)
    }

    /// Reports a new rust-live receipt to the hand-offs it answers.
    pub fn check_receipt(&self, receipts: Option<&Path>) {
        let (Some(dir), Some(state_dir)) = (receipts, &self.state) else { return };
        let Some(entry) = std::fs::read(dir.join("last.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        else {
            return;
        };
        let key = receipt_key(&entry);
        let events = {
            let _guard = lock(&self.file);
            let mut state = load_state(state_dir);
            let (mine, others): (Vec<Pending>, Vec<Pending>) = std::mem::take(&mut state.pending)
                .into_iter()
                .partition(|p| p.worktree == self.root);
            if mine.is_empty() {
                state.pending = others;
                state.reported = Some(key);
                store_state(state_dir, &state);
                return;
            }
            if state.reported.as_deref() == Some(key.as_str()) {
                // Seen already: only time-outs can come of it.
                let (events, waiting) = settle(mine, &json!({"saved_at": -1.0}), now_secs());
                state.pending = others.into_iter().chain(waiting).collect();
                store_state(state_dir, &state);
                events
            } else {
                let (events, waiting) = settle(mine, &entry, now_secs());
                state.pending = others.into_iter().chain(waiting).collect();
                state.reported = Some(key);
                store_state(state_dir, &state);
                events
            }
        };
        for payload in events {
            (self.emit)(payload);
        }
    }
}

/// Watches `dir` for saves. FSEvents (macOS) takes the whole tree in one
/// stream; inotify needs a watch per folder, so it walks the tree past the
/// skipped folders, and new folders are armed as they appear.
pub(super) fn arm(watcher: &mut notify::RecommendedWatcher, dir: &Path) -> notify::Result<()> {
    if cfg!(target_os = "macos") {
        return watcher.watch(dir, RecursiveMode::Recursive);
    }
    let mut stack = vec![dir.to_path_buf()];
    let mut first = true;
    while let Some(folder) = stack.pop() {
        match watcher.watch(&folder, RecursiveMode::NonRecursive) {
            Ok(()) => {}
            Err(error) if first => return Err(error),
            Err(_) => continue,
        }
        first = false;
        let Ok(entries) = std::fs::read_dir(&folder) else { continue };
        for entry in entries.flatten() {
            let is_dir = entry.file_type().is_ok_and(|t| t.is_dir());
            let name = entry.file_name();
            if is_dir && !name.to_str().is_some_and(|n| SKIP_DIRS.contains(&n)) {
                stack.push(entry.path());
            }
        }
    }
    Ok(())
}
