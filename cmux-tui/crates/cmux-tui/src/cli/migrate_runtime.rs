//! Runtime adapters used by `cmux migrate` apply.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use cmux_migrate::apply::{self, Cloud, Created, Local, LocalWork, PatchRoute};
use serde_json::Value;

use super::{GlobalArgs, HEADLESS_BOUND, bounded, home};

/// Each machine through `cloud journey --repo --machine-config [--keep]` (no app: CI, Linux). It
/// measures the time to the first chat reply in the machine's checkout; local files do not go.
pub(super) struct Headless {
    pub(super) global: GlobalArgs,
    pub(super) backend: String,
}

const HEADLESS_ONLY: &str = "--headless only makes machines (clone and setup): run without --headless, in the signed-in app, to carry local files";

impl Cloud for Headless {
    fn create_machine(
        &mut self,
        name: &str,
        repo: Option<&str>,
        machine_toml: &str,
    ) -> Result<Created, String> {
        let repo = repo.ok_or("--headless needs a project with a remote to clone")?;
        let dir = std::env::temp_dir().join(format!("cmux-migrate-{}-{name}", std::process::id()));
        std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        let config = dir.join("machine.toml");
        std::fs::write(&config, machine_toml).map_err(|e| e.to_string())?;
        let exe = std::env::current_exe().map_err(|e| e.to_string())?;
        let mut command = cmux_process::Command::new(exe);
        let keep = std::env::var("CMUX_MIGRATE_JOURNEY_DELETE").as_deref() != Ok("1");
        let stub = std::env::var("CMUX_MIGRATE_MODEL_STUB").ok();
        command
            .args(super::super::cloud_start_chat::forwarded_globals(&self.global))
            .args(headless_journey_args(&self.backend, repo, &dir, &config, keep, stub.as_deref()))
            .stdin(cmux_process::Stdio::null())
            .stdout(cmux_process::Stdio::null())
            .stderr(cmux_process::Stdio::inherit());
        let mut child = command.spawn().map_err(|e| e.to_string())?;
        let deadline = Instant::now() + HEADLESS_BOUND;
        while !child.exited_within(Duration::from_secs(1)).unwrap_or(true) {
            if Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!(
                    "the headless create took over {} s",
                    HEADLESS_BOUND.as_secs()
                ));
            }
        }
        let _ = child.wait();
        let text = std::fs::read_to_string(dir.join("journey.json"))
            .map_err(|e| format!("journey.json: {e}"))?;
        let journey: Value =
            serde_json::from_str(&text).map_err(|e| format!("journey.json: {e}"))?;
        headless_created(&journey)
    }

    /// No keychain here: every name is still to set (`cmux cloud secret set NAME`).
    fn deliver_secrets(&mut self, _: &str, names: &[String]) -> Result<Vec<String>, String> {
        Ok(names.to_vec())
    }
    fn write_file(&mut self, _: &str, _: &str, _: &str) -> Result<(), String> {
        Err(HEADLESS_ONLY.into())
    }
    fn exec(&mut self, _: &str, _: &str) -> Result<String, String> {
        Err(HEADLESS_ONLY.into())
    }
    fn delete_machine(&mut self, machine: &str) -> Result<(), String> {
        Err(format!("--headless cannot delete {machine}: `cmux vm rm {machine}`"))
    }
    fn carries_files(&self) -> bool {
        false
    }
}

/// `cloud journey`'s words for one headless create. `keep` leaves the machine running (a person's
/// move); without it the journey deletes it after the first reply, pass or fail (CI sets
/// `CMUX_MIGRATE_JOURNEY_DELETE=1`, so its runs leave no machines behind).
pub(super) fn headless_journey_args(
    backend: &str,
    repo: &str,
    out: &Path,
    config: &Path,
    keep: bool,
    stub: Option<&str>,
) -> Vec<String> {
    let mut args: Vec<String> = ["cloud", "journey", "--backend", backend, "--repo", repo, "--out"]
        .map(str::to_owned)
        .to_vec();
    args.push(out.display().to_string());
    args.push("--machine-config".into());
    args.push(config.display().to_string());
    if keep {
        args.push("--keep".into());
    }
    if let Some(stub) = stub {
        args.extend(["--model-stub".to_owned(), stub.to_owned()]);
    }
    args
}

/// A kept journey's machine and its time to the first reply: every step's time through `reply`.
pub(super) fn headless_created(journey: &Value) -> Result<Created, String> {
    let steps =
        journey.get("steps").and_then(Value::as_array).ok_or("journey.json has no steps")?;
    let field = |s: &Value, k: &str| s.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
    if let Some(failed) = steps.iter().find(|s| field(s, "status").eq_ignore_ascii_case("fail")) {
        return Err(format!("{}: {}", field(failed, "step"), field(failed, "detail")));
    }
    let machine_id = steps
        .iter()
        .find(|s| field(s, "step") == "create machine")
        .and_then(|s| field(s, "detail").split_whitespace().next().map(str::to_owned))
        .ok_or("the journey made no machine")?;
    let mut total = 0i64;
    let mut replied = false;
    for step in steps {
        total += step.get("ms").and_then(Value::as_i64).unwrap_or(0);
        if field(step, "step") == "reply" {
            replied = true;
            break;
        }
    }
    let checkout = steps
        .iter()
        .find(|s| field(s, "step") == "clone repo")
        .and_then(|s| field(s, "detail").rsplit_once(" in ").map(|(_, path)| path.to_owned()));
    Ok(Created { machine_id, checkout, first_chat_ms: replied.then_some(total) })
}

/// This computer: files under HOME, git through cmux-git.
pub(super) struct HomeLocal {
    home: PathBuf,
    started: Instant,
    epoch_ms: i64,
}

impl HomeLocal {
    pub(super) fn new() -> Self {
        let epoch_ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX));
        Self { home: home().unwrap_or_default(), started: Instant::now(), epoch_ms }
    }

    fn real(&self, path: &str) -> PathBuf {
        match path.strip_prefix("~/") {
            Some(rest) => self.home.join(rest),
            None => PathBuf::from(path),
        }
    }

    fn plan_path(&self, real: &Path) -> String {
        match real.strip_prefix(&self.home) {
            Ok(rest) => format!("~/{}", rest.display()),
            Err(_) => real.display().to_string(),
        }
    }
}

impl HomeLocal {
    /// The local work of a checkout here, read by the same script a remote source runs.
    fn local_work(&self, checkout: &str) -> Result<LocalWork, String> {
        let dir = self.real(checkout).display().to_string();
        apply::parse_work(&bounded("sh", &["-s"], Some(&apply::work_script(&dir)))?)
    }
}

impl Local for HomeLocal {
    fn read_text(&self, path: &str, max: u64) -> Option<String> {
        let real = self.real(path);
        let meta = std::fs::metadata(&real).ok()?;
        if !meta.is_file() || meta.len() > max {
            return None;
        }
        String::from_utf8(std::fs::read(real).ok()?).ok()
    }

    fn files(&self, path: &str) -> Vec<(String, u64)> {
        let mut found = Vec::new();
        let mut stack = vec![(self.real(path), 0usize)];
        while let Some((dir, depth)) = stack.pop() {
            let Ok(meta) = std::fs::symlink_metadata(&dir) else { continue };
            if meta.is_file() {
                found.push((self.plan_path(&dir), meta.len()));
                continue;
            }
            // Chat histories go per project (move-chats), never as settings.
            if !meta.is_dir()
                || depth > 6
                || dir
                    .file_name()
                    .is_some_and(|n| n == "projects" || n == "sessions" || n == ".git")
            {
                continue;
            }
            for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
                stack.push((entry.path(), depth + 1));
            }
            if found.len() > 5000 {
                break;
            }
        }
        found
    }

    /// Read where the checkout is: here for a laptop or a folder, over the source's shell for an
    /// SSH host or a codespace ([`apply::patch_route`]).
    fn work_patch(
        &self,
        source: &cmux_migrate::Source,
        project: &str,
        checkout: &str,
    ) -> Result<LocalWork, String> {
        match apply::patch_route(source, project) {
            PatchRoute::Local => self.local_work(checkout),
            PatchRoute::Remote { program, args } => {
                let args: Vec<&str> = args.iter().map(String::as_str).collect();
                let out = bounded(&program, &args, Some(&apply::work_script(checkout)))?;
                apply::parse_work(&out)
            }
            PatchRoute::Unsupported(why) => Err(why),
        }
    }

    fn now_ms(&self) -> i64 {
        self.epoch_ms + i64::try_from(self.started.elapsed().as_millis()).unwrap_or(0)
    }
}
