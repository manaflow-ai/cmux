//! Live dev-loop session, file watcher, reload orchestration, and CLI entry points.

use cmux_process::{Command, Stdio};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Sender, channel};
use std::time::{Duration, Instant};

use cmux_json::JsonSet as _;
use notify::EventKind;
use notify::event::{AccessKind, AccessMode};
use serde_json::{Value, json};

use super::super::daemon::{Daemon, Stop, Wake};
use super::super::{DevOptions, Field as _, design, design_system, exit, scene, share};
use super::probe::VIEWS;
use super::{
    BuildPlan, DEBOUNCE, NewTabPick, Outcome, PICKUP_DEADLINE, PROBE_DEADLINE, Phase, Problem, V1,
    build, build_plan, build_will_run, claim, fingerprint, load_package, load_package_unbuilt,
    load_problem, placements, probe_context, probe_interface, remove_made_folder, skipped, sync,
    web_check, widget_sizes, write_types,
};
use crate::host::GlobalArgs;

/// The loop's state across reloads.
pub(crate) struct Session {
    pub dir: PathBuf,
    pub build: Option<String>,
    pub bun: Option<PathBuf>,
    pub build_timeout: Duration,
    pub daemon: Daemon,
    local_dir: Option<PathBuf>,
    followed: BTreeSet<String>,
    probes: u64,
    /// The last reload's folder and id (for the exit message).
    pub last: Option<(String, PathBuf)>,
    /// The folder's fingerprint right after the last build: what that
    /// reload loaded (its own build output included).
    pub built_print: Option<u64>,
    /// The daemon's types digest the project's `cmux-app.d.ts` was last
    /// checked against: the whole manifest is fetched only when it moves.
    types_digest: Option<String>,
    /// Render a widget at each declared size, not only the probe's (`ext shot --record`).
    pub every_size: bool,
}

impl Session {
    pub(crate) fn new(dir: PathBuf, options: &DevOptions, daemon: Daemon) -> Self {
        Self {
            dir,
            build: options.build.clone(),
            bun: options.bun.clone(),
            build_timeout: options.build_timeout,
            daemon,
            local_dir: None,
            followed: BTreeSet::new(),
            probes: 0,
            last: None,
            built_print: None,
            types_digest: None,
            every_size: options.every_size,
        }
    }

    /// Hot reload of the API itself: when the running cmux's typed global
    /// (`apps-capabilities`) differs from the project's `cmux-app.d.ts`,
    /// writes the live one. Checked on start and whenever the daemon's
    /// digest moves; an older daemon without the manifest changes nothing.
    /// Returns the API version when it wrote the file.
    fn refresh_types(&mut self) -> Option<String> {
        let brief =
            self.daemon.call(json!({ "cmd": "apps-capabilities", "brief": true })).ok()?.ok()?;
        let digest = brief.field("typesDigest").as_str()?.to_string();
        if self.types_digest.as_deref() == Some(digest.as_str()) {
            return None;
        }
        let manifest = self.daemon.call(json!({ "cmd": "apps-capabilities" })).ok()?.ok()?;
        let types = manifest.field("types").as_str()?;
        let version = manifest.field("apiVersion").as_str().unwrap_or_default().to_string();
        let wrote = write_types(&self.dir, types).ok()?;
        self.types_digest = Some(digest);
        wrote.then_some(version)
    }

    /// Validate, build, copy, wait for the daemon's reload, check the load.
    /// `probe_unchanged`: check the load even when no file changed
    /// (`--once`, and the first reload).
    pub(crate) fn reload(&mut self, probe_unchanged: bool) -> Outcome {
        let mut outcome = Outcome::new(Phase::Manifest);
        self.built_print = None;
        // A fresh clone has no built main script yet: the build makes it, and
        // the full check below runs after the build.
        let builds = build_will_run(&self.dir, self.build.as_deref(), self.bun.as_deref());
        let pkg = match load_package_unbuilt(&self.dir, builds) {
            Ok(pkg) => pkg,
            Err(errors) => return outcome.failed(Phase::Manifest, errors),
        };
        outcome.app = Some(pkg.id.clone());
        // Before the build, so the build checks against the live API and the
        // fingerprint below includes the rewritten file (no second reload).
        outcome.types_updated = self.refresh_types();
        let plan = build_plan(&pkg, self.build.as_deref(), self.bun.as_deref());
        outcome.build = match &plan {
            BuildPlan::Command(_) => Some("command"),
            BuildPlan::Pack(_) => Some("pack"),
            BuildPlan::None { note } => {
                outcome.build_note = note.clone();
                None
            }
        };
        let started = Instant::now();
        if let Err(errors) = build(&pkg, &plan, self.build_timeout) {
            return outcome.failed(Phase::Build, errors);
        }
        if outcome.build.is_some() {
            outcome.build_ms = Some(started.elapsed().as_millis());
        }
        // The build may have rewritten the manifest or the script.
        let pkg = match load_package(&self.dir) {
            Ok(pkg) => pkg,
            Err(errors) => return outcome.failed(Phase::Manifest, errors),
        };
        self.built_print = Some(fingerprint(&self.dir));
        let gone = |mut outcome: Outcome, stop: Stop| {
            let message = match stop {
                Stop::Gone => "the cmux daemon closed the connection",
                Stop::Interrupted => "interrupted",
                Stop::Timeout => "the cmux daemon did not answer",
            };
            outcome.interrupted = stop == Stop::Interrupted;
            outcome.failed(Phase::Daemon, vec![Problem::message(message)])
        };
        let (local_dir, record) = match self.list(&pkg.id) {
            Ok(found) => found,
            Err(Ok(message)) => {
                return outcome.failed(Phase::Daemon, vec![Problem::message(message)]);
            }
            Err(Err(stop)) => return gone(outcome, stop),
        };
        if let Err(stop) = self.follow(&pkg.id) {
            return gone(outcome, stop);
        }
        let target = local_dir.join(&pkg.name);
        outcome.folder = Some(target.clone());
        self.last = Some((pkg.id.clone(), target.clone()));
        if let Some(stop) = self.daemon.drain() {
            return gone(outcome, stop);
        }
        let _ = self.daemon.take_logs();
        let synced = Instant::now();
        outcome.switched = match claim(&pkg, &target) {
            Ok(switched) => switched,
            Err(problem) => return outcome.failed(Phase::Reload, vec![problem]),
        };
        outcome.changed = match sync(&pkg, &target) {
            Ok(changed) => changed,
            Err(problem) => return outcome.failed(Phase::Reload, vec![problem]),
        };
        if outcome.changed {
            match self.pickup(&pkg.id, &target) {
                Ok(Ok(())) => {}
                Ok(Err(problem)) => {
                    outcome.logs = self.daemon.take_logs();
                    return outcome.failed(Phase::Load, vec![problem]);
                }
                Err(Stop::Timeout) => {
                    return outcome.failed(
                        Phase::Reload,
                        vec![Problem::message(format!(
                            "cmux did not reload {} within {} s (is this the daemon the app uses?)",
                            pkg.id,
                            PICKUP_DEADLINE.as_secs()
                        ))],
                    );
                }
                Err(stop) => return gone(outcome, stop),
            }
        }
        // The install state now (the reload may have changed the record).
        let record = match self.list(&pkg.id) {
            Ok((_, record)) => record,
            Err(_) => record,
        };
        let installed =
            record.as_ref().is_some_and(|r| r.field("installed").as_bool() == Some(true));
        // Turned off in Settings > Apps: only an installed app can be. An app never installed
        // answers `enabled: false` (the daemon's absent record, mirror.rs `absent`), and it
        // still mounts as a preview (hosts.rs `mount_as`), so its probe draws the scene.
        let enabled = !installed
            || record.as_ref().is_none_or(|r| r.field("enabled").as_bool() != Some(false));
        let hidden = record.as_ref().is_some_and(|r| r.field("hidden").as_bool() == Some(true));
        outcome.installed = Some(installed);
        let new_tab = NewTabPick::read();
        outcome.placed =
            placements(&pkg.manifest, &pkg.id, installed && enabled && !hidden, &new_tab);
        let new_tab_held =
            outcome.placed.iter().find_map(|p| p.field("why").as_str().map(str::to_owned));
        match web_check(&pkg.manifest, record.as_ref()) {
            Ok(web) => outcome.web = web,
            Err(problem) => return outcome.failed(Phase::Load, vec![problem]),
        }
        if !installed {
            outcome.next = Some(format!(
                "cmux apps install {}   (shows a card in cmux; until then it loads as a preview)",
                pkg.id
            ));
        } else if !enabled {
            outcome.next = Some(format!("{} is turned off in Settings > Apps", pkg.id));
        } else if let Some(why) = new_tab_held {
            outcome.next = Some(format!("not your New Tab page yet: {why}"));
        }
        if outcome.changed || probe_unchanged {
            outcome.probe = probe_interface(&pkg.manifest);
            if let Some(interface) = outcome.probe.clone().filter(|_| enabled) {
                let base = probe_context(&pkg.manifest, &interface);
                let name = match base.get("size").and_then(Value::as_str) {
                    Some(size) => format!("{interface} {size}"),
                    None => interface.clone(),
                };
                match self.probe(&pkg.id, &interface, base, !installed) {
                    Ok(Ok(ops)) => {
                        outcome.scene = scene::outline(&[&ops]);
                        if VIEWS.contains(&interface.as_str()) {
                            outcome.recorded = vec![(name, ops.clone())];
                        }
                        let (system, problem) = design_system::System::load(&pkg.dir);
                        outcome.design = problem
                            .into_iter()
                            .chain(design::check_in(
                                &[&ops],
                                design::Surface::of(&interface),
                                &system,
                            ))
                            .collect();
                    }
                    Ok(Err(problem)) => {
                        outcome.logs = self.daemon.take_logs();
                        return outcome.failed(Phase::Load, vec![problem]);
                    }
                    Err(Stop::Timeout) => {
                        return outcome.failed(
                            Phase::Load,
                            vec![Problem::message(format!(
                                "{interface} did not render within {} s",
                                PROBE_DEADLINE.as_secs()
                            ))],
                        );
                    }
                    Err(stop) => return gone(outcome, stop),
                }
                // `ext shot --record`: a widget's other declared sizes too, so review checks
                // each size a person can pick, not only the probe's.
                if self.every_size && interface == "cmux.widget/1" {
                    for (size, context) in widget_sizes(&pkg.manifest) {
                        let name = format!("{interface} {size}");
                        if outcome.recorded.iter().any(|(seen, _)| *seen == name) {
                            continue;
                        }
                        match self.probe(&pkg.id, &interface, context, !installed) {
                            Ok(Ok(ops)) => outcome.recorded.push((name, ops)),
                            Ok(Err(problem)) => {
                                outcome.logs = self.daemon.take_logs();
                                let text = format!("at size {size}: {}", problem.text());
                                return outcome.failed(Phase::Load, vec![Problem::message(text)]);
                            }
                            Err(Stop::Timeout) => {
                                return outcome.failed(
                                    Phase::Load,
                                    vec![Problem::message(format!(
                                        "{interface} at size {size} did not render within {} s",
                                        PROBE_DEADLINE.as_secs()
                                    ))],
                                );
                            }
                            Err(stop) => return gone(outcome, stop),
                        }
                    }
                }
            }
            outcome.reload_ms = Some(synced.elapsed().as_millis());
        }
        outcome.logs = self.daemon.take_logs();
        outcome.phase = Phase::Done;
        outcome
    }

    /// The running instance as it is, for `ext shot --no-reload`: no build, no copy, no reload
    /// and no probe, so a view keeps its live state (a counter mid-combo). The outcome has the
    /// install state and placements a picture needs; an extension cmux has not loaded is an
    /// error that says to shoot it with a reload.
    pub(crate) fn running(&mut self) -> Outcome {
        let mut outcome = Outcome::new(Phase::Manifest);
        let builds = build_will_run(&self.dir, self.build.as_deref(), self.bun.as_deref());
        let pkg = match load_package_unbuilt(&self.dir, builds) {
            Ok(pkg) => pkg,
            Err(errors) => return outcome.failed(Phase::Manifest, errors),
        };
        outcome.app = Some(pkg.id.clone());
        let record = match self.list(&pkg.id) {
            Ok((local_dir, record)) => {
                outcome.folder = Some(local_dir.join(&pkg.name));
                record
            }
            Err(Ok(message)) => {
                return outcome.failed(Phase::Daemon, vec![Problem::message(message)]);
            }
            Err(Err(_)) => {
                return outcome.failed(
                    Phase::Daemon,
                    vec![Problem::message("the cmux daemon did not answer")],
                );
            }
        };
        let Some(record) = record else {
            return outcome.failed(
                Phase::Reload,
                vec![Problem::message(format!(
                    "cmux is not running {}: shoot it once without --no-reload (cmux ext shot), which loads it",
                    pkg.id
                ))],
            );
        };
        let installed = record.field("installed").as_bool() == Some(true);
        let enabled = !installed || record.field("enabled").as_bool() != Some(false);
        let hidden = record.field("hidden").as_bool() == Some(true);
        outcome.installed = Some(installed);
        outcome.placed = placements(
            &pkg.manifest,
            &pkg.id,
            installed && enabled && !hidden,
            &NewTabPick::read(),
        );
        if !installed {
            outcome.next = Some(format!(
                "cmux apps install {}   (shows a card in cmux; until then it loads as a preview)",
                pkg.id
            ));
        } else if !enabled {
            outcome.next = Some(format!("{} is turned off in Settings > Apps", pkg.id));
        }
        outcome.live = true;
        outcome.phase = Phase::Done;
        outcome
    }

    /// `apps-list`: the daemon's local folder and the app's record. The
    /// outer error is a message (`Ok`) or a stop (`Err`).
    fn list(&mut self, id: &str) -> Result<(PathBuf, Option<Value>), Result<String, Stop>> {
        let data = self.daemon.call(json!({ "cmd": "apps-list" })).map_err(Err)?.map_err(Ok)?;
        let local_dir = match (&self.local_dir, data.field("local_dir").as_str()) {
            (_, Some(dir)) => PathBuf::from(dir),
            (Some(dir), None) => dir.clone(),
            (None, None) => {
                return Err(Ok(format!(
                    "the running daemon does not say where it loads local apps from (it is older than cmux ext dev, or has no state folder); restart it with this cmux: {}",
                    crate::host::restart_routed_daemon()
                )));
            }
        };
        self.local_dir = Some(local_dir.clone());
        let record = data
            .field("apps")
            .as_array()
            .into_iter()
            .flatten()
            .find(|row| row.field("id").as_str() == Some(id))
            .cloned();
        Ok((local_dir, record))
    }

    /// Streams the app's log lines (and the supervisor's, which name a
    /// local folder the daemon refused).
    fn follow(&mut self, id: &str) -> Result<(), Stop> {
        for app in [id, "cmux/supervisor"] {
            if self.followed.contains(app) {
                continue;
            }
            // A daemon that refuses a follow still reloads; logs are extra.
            let _ = self.daemon.call(json!({ "cmd": "apps-logs", "app": app, "follow": true }))?;
            self.followed.insert(app.to_string());
        }
        Ok(())
    }

    /// Waits for the daemon's answer to a copied change: its reload of the
    /// app, its refusal of the saved script (an open view keeps the last
    /// good one), or its refusal of the folder. It asks for the reload
    /// (`apps-reload-local`) instead of waiting on the daemon's file watch,
    /// whose events a loaded Mac delivers seconds late (ask-7fc19bd861): the
    /// pass's events come before its reply, so a reply with none for this
    /// app means the daemon already had these files. A daemon that does not
    /// know the request still reloads on its watch, waited for as before.
    fn pickup(&mut self, id: &str, target: &Path) -> Result<Result<(), Problem>, Stop> {
        let folder = target.display().to_string();
        // It names the folder, so the pass reads only it (an older daemon reads all).
        let asked =
            self.daemon.send(json!({ "cmd": "apps-reload-local", "folders": [&folder] }))?;
        self.daemon.wait(
            Instant::now().checked_add(PICKUP_DEADLINE).unwrap_or_else(Instant::now),
            |value| {
                if value.get("id").and_then(Value::as_str) == Some(asked.as_str()) {
                    if value.field("ok").as_bool() != Some(true) {
                        return None;
                    }
                    let data = value.field("data");
                    if data.field("safeMode").as_bool() == Some(true) {
                        return Some(Err(Problem::message(
                            "cmux is in safe mode: it reloads no extension until safe mode ends",
                        )));
                    }
                    let refused =
                        data.field("rejected").as_array().into_iter().flatten().find_map(|r| {
                            (r.field("dir").as_str() == Some(folder.as_str()))
                                .then(|| r.field("issue").as_str().unwrap_or("refused").to_owned())
                        });
                    return Some(match refused {
                        Some(issue) => {
                            Err(Problem { file: Some(V1.into()), ..Problem::message(issue) })
                        }
                        None => Ok(()),
                    });
                }
                let event = value.get("event").and_then(Value::as_str)?;
                let app = value.get("app").and_then(Value::as_str);
                match event {
                    "apps-changed"
                        if app == Some(id)
                            && value.field("transaction").as_str() == Some("local-reload") =>
                    {
                        Some(Ok(()))
                    }
                    "apps-reload-failed" if app == Some(id) => {
                        Some(Err(load_problem(value.field("reason").as_str().unwrap_or(""))))
                    }
                    "apps-log" if app == Some("cmux/supervisor") => {
                        let message = value.field("message").as_str().unwrap_or("");
                        let issue = message.strip_prefix(&folder)?.strip_prefix(": ")?;
                        Some(Err(Problem { file: Some(V1.into()), ..Problem::message(issue) }))
                    }
                    _ => None,
                }
            },
        )
    }

    /// Mounts `interface` once and waits for its first scene (loaded: its op
    /// batch) or its failure (the load error); then unmounts it.
    fn probe(
        &mut self,
        id: &str,
        interface: &str,
        mut context: Value,
        preview: bool,
    ) -> Result<Result<Value, Problem>, Stop> {
        self.probes = self.probes.saturating_add(1);
        let mount_id = format!("ext-dev-probe-{}-{}", std::process::id(), self.probes);
        if preview {
            context.set("preview", json!(true));
        }
        let request = self.daemon.send(json!({
            "cmd": "apps-mount", "app": id, "interface": interface,
            "mount_id": mount_id, "context": context,
        }))?;
        let result = self.daemon.wait(
            Instant::now().checked_add(PROBE_DEADLINE).unwrap_or_else(Instant::now),
            |value| {
                if value.get("id").and_then(Value::as_str) == Some(request.as_str()) {
                    if value.field("ok").as_bool() == Some(true) {
                        return None;
                    }
                    let message = value.field("error").as_str().unwrap_or("the mount was refused");
                    return Some(Err(Problem::message(message.to_string())));
                }
                if value.field("mount_id").as_str() != Some(mount_id.as_str()) {
                    return None;
                }
                match value.field("event").as_str()? {
                    "apps-scene" => Some(Ok(value.field("ops").clone())),
                    // A widget whose render throws stays mounted and goes stale (let it crash):
                    // the probe reports its error rather than waiting out the deadline.
                    "apps-widget-health" if value.field("stale").as_bool() == Some(true) => {
                        Some(Err(load_problem(value.field("reason").as_str().unwrap_or(""))))
                    }
                    "apps-mount-failed" => {
                        Some(Err(load_problem(value.field("reason").as_str().unwrap_or(""))))
                    }
                    _ => None,
                }
            },
        );
        // A failed mount is gone already; the daemon answers that unmount
        // with an error, which changes nothing.
        let _ = self.daemon.call(json!({ "cmd": "apps-unmount", "mount_id": mount_id }));
        result
    }
}

/// The folder watch: one notify watcher whose events (changes only, skipped
/// names left out) wake the loop. No timer and no poll.
pub(crate) fn watch(
    dir: &Path,
    sender: Sender<Wake>,
) -> notify::Result<notify::RecommendedWatcher> {
    use notify::Watcher as _;
    let roots: Vec<PathBuf> =
        [Some(dir.to_path_buf()), dir.canonicalize().ok()].into_iter().flatten().collect();
    let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
        if relevant(&event, &roots) {
            let _ = sender.send(Wake::Files);
        }
    })?;
    watcher.watch(dir, notify::RecursiveMode::Recursive)?;
    Ok(watcher)
}

/// Whether a watch event can mean a change to the extension's files: not a
/// read (inotify reports every open, and a reload reads the folder), not a
/// skipped name. A lost-events report counts.
pub(crate) fn relevant(event: &notify::Result<notify::Event>, roots: &[PathBuf]) -> bool {
    let Ok(event) = event else { return true };
    if event.need_rescan() {
        return true;
    }
    match event.kind {
        EventKind::Access(AccessKind::Close(AccessMode::Write)) => {}
        EventKind::Access(_) => return false,
        _ => {}
    }
    event.paths.iter().any(|path| {
        let rel = roots.iter().find_map(|root| path.strip_prefix(root).ok());
        match rel {
            Some(rel) => !rel.components().any(|c| skipped(&c.as_os_str().to_string_lossy())),
            None => false,
        }
    })
}

/// The JSON fields of an extension row for `ext list`.
pub(crate) fn list_rows(data: &Value) -> Vec<Value> {
    data.field("apps")
        .as_array()
        .into_iter()
        .flatten()
        .filter(|row| row.field("id").as_str().is_some_and(|id| id.starts_with("local/")))
        .map(|row| {
            // Where `ext add` got it (its link), when it did.
            let from = row
                .field("bundle_dir")
                .as_str()
                .and_then(|folder| share::recorded_origin(Path::new(folder)))
                .map(|origin| origin.field("link").clone())
                .unwrap_or(Value::Null);
            json!({
                "from": from,
                "app": row.field("id"), "version": row.field("version"),
                "installed": row.field("installed"), "enabled": row.field("enabled"),
                "available": row.field("available"), "folder": row.field("bundle_dir"),
            })
        })
        .collect()
}

/// Groups `ext list` rows by app for the table.
pub(crate) fn list_table(rows: &[Value]) -> String {
    let mut by_app: BTreeMap<String, &Value> = BTreeMap::new();
    for row in rows {
        by_app.insert(row.field("app").as_str().unwrap_or("").to_string(), row);
    }
    let width = by_app.keys().map(String::len).max().unwrap_or(3).max(3);
    let mut out = format!("{:width$}  {:9}  {:10}  FOLDER\n", "APP", "VERSION", "STATE");
    for (app, row) in by_app {
        let state = if row.field("installed").as_bool() != Some(true) {
            "preview"
        } else if row.field("enabled").as_bool() == Some(false) {
            "off"
        } else {
            "installed"
        };
        out.push_str(&format!(
            "{app:width$}  {:9}  {state:10}  {}",
            row.field("version").as_str().unwrap_or(""),
            row.field("folder").as_str().unwrap_or("")
        ));
        if let Some(link) = row.field("from").as_str() {
            out.push_str(&format!("  from {link}"));
        }
        out.push('\n');
    }
    out
}

/// Ctrl-C wakes the loop (the CLI's signal handlers are installed at start).
pub(crate) fn arm_interrupt(sender: Sender<Wake>) {
    let _ = std::thread::Builder::new().name("cmux-ext-interrupt".into()).spawn(move || {
        crate::host::wait_for_shutdown_signal();
        let _ = sender.send(Wake::Interrupt);
    });
}

/// `bun` on PATH.
pub(crate) fn find_bun() -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    std::env::split_paths(&path).map(|dir| dir.join("bun")).find(|bun| bun.is_file())
}

/// `ext dev --once`: one reload, its result printed; the exit code says how
/// it ended.
pub(crate) fn run_once(global: &GlobalArgs, options: &DevOptions, json_out: bool) -> i32 {
    let dir = options.dir.clone();
    let outcome = once(global, options, true);
    if json_out {
        println!("{}", outcome.to_json(&dir));
    } else {
        println!("{}", outcome.line());
        if let Some(next) = &outcome.next {
            println!("next: {next}");
        }
    }
    outcome.exit_code()
}

/// The reload behind `run_once` (tests read it directly, with no Ctrl-C
/// watch: with no signal handler installed it would wake at once).
pub(crate) fn once(global: &GlobalArgs, options: &DevOptions, interrupts: bool) -> Outcome {
    if options.headless {
        return super::super::headless::once(options);
    }
    // A broken manifest or build needs no daemon to report. The main script
    // the build will write is checked after the build (`Session::reload`).
    let builds = build_will_run(&options.dir, options.build.as_deref(), options.bun.as_deref());
    if let Err(errors) = load_package_unbuilt(&options.dir, builds) {
        return Outcome::new(Phase::Manifest).failed(Phase::Manifest, errors);
    }
    let (sender, wakes) = channel();
    if interrupts {
        arm_interrupt(sender.clone());
    }
    let daemon = match Daemon::connect(global, sender, wakes) {
        Ok(daemon) => daemon,
        Err(message) => {
            let mut outcome = Outcome::new(Phase::Daemon);
            let Ok(pkg) = load_package_unbuilt(&options.dir, builds) else {
                return outcome.failed(Phase::Daemon, vec![Problem::message(message)]);
            };
            outcome.app = Some(pkg.id.clone());
            // With no daemon the build still runs: a broken build is the
            // first thing to fix, and it says so with its own exit code.
            let plan = build_plan(&pkg, options.build.as_deref(), options.bun.as_deref());
            if let Err(errors) = build(&pkg, &plan, options.build_timeout) {
                return outcome.failed(Phase::Build, errors);
            }
            return outcome.failed(Phase::Daemon, vec![Problem::message(message)]);
        }
    };
    Session::new(options.dir.clone(), options, daemon).reload(true)
}

/// [`Session::running`] with its own daemon connection: `ext shot --no-reload`.
pub(crate) fn running(global: &GlobalArgs, options: &DevOptions) -> Outcome {
    let (sender, wakes) = channel();
    match Daemon::connect(global, sender, wakes) {
        Ok(daemon) => Session::new(options.dir.clone(), options, daemon).running(),
        Err(message) => {
            Outcome::new(Phase::Daemon).failed(Phase::Daemon, vec![Problem::message(message)])
        }
    }
}

/// The debounce after a file event: DEBOUNCE of quiet after the last one (a
/// deadline only while file events come; log lines and other daemon events
/// do not hold the reload back). Returns why the loop stops when a wake said
/// so, else `None`: one reload is due.
pub(crate) fn settle(daemon: &mut Daemon) -> Option<(&'static str, i32)> {
    let mut quiet_at = Instant::now().checked_add(DEBOUNCE).unwrap_or_else(Instant::now);
    loop {
        let left = quiet_at.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return None;
        }
        match daemon.next_wake_within(left) {
            None => return None,
            Some(Wake::Files) => {
                quiet_at = Instant::now().checked_add(DEBOUNCE).unwrap_or_else(Instant::now);
            }
            Some(Wake::Interrupt) => return Some(("stopped", exit::OK)),
            Some(Wake::DaemonGone) => return Some(("the cmux daemon went away", exit::NO_DAEMON)),
            Some(Wake::Installed(installed)) => super::super::daemon::print_installed(installed),
            Some(Wake::Daemon(_)) => {}
        }
    }
}

/// `ext dev` without `--once`: reload, then reload on every save.
pub(crate) fn run_watch(
    global: &GlobalArgs,
    options: &DevOptions,
    install_argv: Vec<String>,
) -> i32 {
    let dir = options.dir.clone();
    let (sender, wakes) = channel();
    arm_interrupt(sender.clone());
    let _watcher = match watch(&dir, sender.clone()) {
        Ok(watcher) => watcher,
        Err(error) => {
            eprintln!("cmux: cannot watch {}: {error}", dir.display());
            return exit::LOAD_FAILED;
        }
    };
    let daemon = match Daemon::connect(global, sender.clone(), wakes) {
        Ok(daemon) => daemon,
        Err(message) => {
            eprintln!("cmux: {message}");
            return exit::NO_DAEMON;
        }
    };
    let mut session = Session::new(dir.clone(), options, daemon);
    session.daemon.echo_logs = true;
    println!("cmux ext dev: watching {} (Ctrl-C stops)", dir.display());
    let first = session.reload(true);
    println!("{}", first.line());
    if first.interrupted {
        return exit::OK;
    }
    if first.phase == Phase::Daemon {
        return exit::NO_DAEMON;
    }
    if first.installed == Some(false) && options.install {
        if let Some(app) = &first.app {
            ask_install(app, install_argv, sender.clone());
        }
    } else if let Some(next) = &first.next {
        println!("next: {next}");
    }
    let mut print = session.built_print.unwrap_or_else(|| fingerprint(&dir));
    if session.daemon.files_changed {
        let _ = sender.send(Wake::Files);
    }
    let code = loop {
        let stop = match session.daemon.next_wake() {
            None | Some(Wake::DaemonGone) => Some(("the cmux daemon went away", exit::NO_DAEMON)),
            Some(Wake::Interrupt) => Some(("stopped", exit::OK)),
            Some(Wake::Installed(installed)) => {
                super::super::daemon::print_installed(installed);
                None
            }
            Some(Wake::Daemon(_)) => None,
            Some(Wake::Files) => {
                let mut stop = settle(&mut session.daemon);
                if stop.is_none() && !dir.is_dir() {
                    stop = Some(("the extension folder is gone", exit::OK));
                }
                if stop.is_none() && fingerprint(&dir) != print {
                    session.daemon.files_changed = false;
                    let outcome = session.reload(false);
                    println!("{}", outcome.line());
                    if outcome.interrupted {
                        stop = Some(("stopped", exit::OK));
                    } else if outcome.phase == Phase::Daemon {
                        stop = Some(("the cmux daemon went away", exit::NO_DAEMON));
                    }
                    // What this reload loaded, its build's own output
                    // included; a save during the reload differs from it
                    // and reloads again.
                    print = session.built_print.unwrap_or_else(|| fingerprint(&dir));
                    if session.daemon.files_changed {
                        let _ = sender.send(Wake::Files);
                    }
                }
                stop
            }
        };
        if let Some((why, code)) = stop {
            println!("{why}");
            break code;
        }
    };
    if let Some((app, folder)) = &session.last {
        if options.remove_on_exit {
            match remove_made_folder(folder) {
                Ok(_) => println!(
                    "{app} is removed from cmux (its copy in {} is deleted)",
                    folder.display()
                ),
                Err(message) => eprintln!("cmux: {message}"),
            }
        } else {
            println!("{app} stays in cmux (`cmux ext remove {app}` removes it)");
        }
    }
    code
}

/// Asks the person to install `app` with the existing consent flow
/// (`cmux apps install`, a card in cmux), in a child that may wait for them;
/// its end wakes the loop.
fn ask_install(app: &str, mut argv: Vec<String>, sender: Sender<Wake>) {
    let Ok(exe) = std::env::current_exe() else { return };
    argv.extend(["apps".into(), "install".into(), app.into()]);
    println!("asking you to install {app} in cmux (until then it loads as a preview)");
    let child = Command::new(exe).args(argv).stdin(Stdio::null()).stdout(Stdio::null()).spawn();
    let Ok(mut child) = child else { return };
    let _ = std::thread::Builder::new().name("cmux-ext-install".into()).spawn(move || {
        let installed = child.wait().is_ok_and(|status| status.success());
        let _ = sender.send(Wake::Installed(installed));
    });
}
