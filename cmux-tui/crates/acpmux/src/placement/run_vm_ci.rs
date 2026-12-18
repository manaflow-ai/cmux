//! A heavy command as an interactive CI v2 job (RFD 0144 piece 4, the caller's half; default off).
//!
//! RFD 0144 sends an agent's heavy command to one pool, one queue and one placement engine: the
//! build controller (RFD 0013), not a second scheduler. The controller's half (cmuxterm-hq
//! `build-fleet/cmd/controller/interactive_admit.go`) takes a submit with `request_class:
//! "interactive"` and `start_by_s` (1 to 600, 30 when absent), ranks it above every other agent
//! request, and cancels it, with a reason that says "run it where it is", when no machine took it
//! by its start_by. With `CMUX_CI_INTERACTIVE_ADMIT` off there it answers 501.
//!
//! This is the caller's half. With [`ENV`] on (`CMUX_RUN_VM_VIA_CI=1`, or the settings key
//! [`KEY`] `true`; off by default), [`super::run_vm::fork_or_here`] first asks the controller
//! ([`run`]): submit, wait for the job, stream its log back, exit with its exit code. Anything
//! before the command ran there hands it back to the path it took before, unchanged: a 501, a
//! start_by cancel ("no machine in time; run it where it is"), no controller configured, any
//! error, or a checkout whose tree the job could not have (uncommitted or unpushed work: the
//! job's tree is a pushed commit until RFD 0144's fork-for-the-job lands). The job prints
//! [`READY`] just before the command, so "ran there" is exact. A command that ran there and
//! broke mid-run is not rerun (as on a run VM): it exits 255.
//!
//! The controller is `CMUX_CI_CONTROLLER`, else `controller` in the fleet client's
//! `~/.local/share/cmux-fleet-client/client.json` (as `acpmux host self-update` reads it). It
//! authorizes a submit by the caller's tailnet identity, so there is no token here: a machine
//! with neither setting, or off the tailnet, gets no job and runs the command as before.

use serde::Deserialize;
use serde_json::{Value, json};
use std::path::Path;
use std::time::Duration;

/// The environment switch: `1`, `true`, `on` or `yes` sends heavy commands to the controller first.
pub const ENV: &str = "CMUX_RUN_VM_VIA_CI";
/// The settings key: `true` does the same. Unset is off.
pub const KEY: &str = "cloud.runVmViaCi";
/// How long the controller may take to start the job before it hands it back (`start_by_s`).
pub const START_BY_ENV: &str = "CMUX_RUN_VM_VIA_CI_START_BY_S";
/// The controller's default, sent explicitly so the client's own bound matches it.
pub const START_BY_DEFAULT_S: u64 = 30;
/// The controller's ceiling (`interactiveStartByMax`).
pub const START_BY_MAX_S: u64 = 600;
/// The line the job's script prints once its tree is ready, before the command: the client
/// strips it, and a job that ends without it never ran the command (a hand-back, not a verdict).
pub const READY: &[u8] = b"[run-vm-ci] tree ready\n";
/// The job kind and the pool label: the Linux pool's agent jobs (as `cmux-ci test`'s fleet route).
pub const KIND: &str = "fast-checks";
pub const POOL_LABEL: &str = "cmux-next-linux";
/// Each long poll's bound (`/v1/jobs/wait` answers at most 60 s).
const WAIT_S: u64 = 30;

/// Whether the switch is on: the environment, else the settings file. Off by default.
pub fn on() -> bool {
    use crate::user_settings::{self, Settings};
    let doc = match user_settings::read() {
        Settings::Parsed(doc) => Some(doc),
        _ => None,
    };
    on_in(doc.as_ref(), std::env::var(ENV).ok().as_deref())
}

/// [`on`] over a parsed settings document and the environment variable's value. The variable,
/// when set, decides either way.
pub fn on_in(doc: Option<&Value>, env: Option<&str>) -> bool {
    if let Some(v) = env.map(|v| v.trim().to_ascii_lowercase()).filter(|v| !v.is_empty()) {
        return matches!(v.as_str(), "1" | "true" | "on" | "yes");
    }
    doc.and_then(|d| crate::user_settings::value(d, KEY)) == Some(Value::Bool(true))
}

/// The `start_by_s` to ask for: [`START_BY_ENV`] clamped to 1..=600, else 30.
pub fn start_by_s(env: Option<&str>) -> u64 {
    env.and_then(|v| v.trim().parse::<u64>().ok())
        .map(|s| s.clamp(1, START_BY_MAX_S))
        .unwrap_or(START_BY_DEFAULT_S)
}

/// The controller's base URL (no trailing `/`): `CMUX_CI_CONTROLLER` from `env`, else the fleet
/// client's `client.json` at `client_json`. None when neither names an http(s) URL.
pub fn controller_url(
    env: impl Fn(&str) -> Option<String>,
    client_json: Option<&Path>,
) -> Option<String> {
    let url = env("CMUX_CI_CONTROLLER").filter(|v| !v.trim().is_empty()).or_else(|| {
        let text = std::fs::read(client_json?).ok()?;
        let client: Value = serde_json::from_slice(&text).ok()?;
        client.get("controller")?.as_str().map(str::to_owned)
    })?;
    let url = url.trim().trim_end_matches('/').to_owned();
    (url.starts_with("http://") || url.starts_with("https://")).then_some(url)
}

/// The fleet client's file, where the controller's URL is kept.
pub fn client_json() -> Option<std::path::PathBuf> {
    Some(dirs::home_dir()?.join(".local/share/cmux-fleet-client/client.json"))
}

/// One HTTP answer: its status and body.
#[derive(Debug, Clone, Default)]
pub struct Answer {
    pub status: u16,
    pub body: Vec<u8>,
}

/// The controller calls a run needs. [`Http`] is the real one; tests pass fakes.
pub trait Controller: Send + Sync {
    fn post(&self, path: &str, body: &Value)
    -> impl Future<Output = Result<Answer, String>> + Send;
    fn get(&self, path: &str) -> impl Future<Output = Result<Answer, String>> + Send;
}

/// The controller over HTTP (plain http on the tailnet, no redirects, bounded).
pub struct Http {
    base: String,
    client: reqwest::Client,
}

impl Http {
    pub fn new(base: String) -> Result<Self, String> {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let client = crate::happy_dial::http_client()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(WAIT_S + 15))
            .connect_timeout(Duration::from_secs(5))
            .user_agent(concat!("acpmux/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|e| e.to_string())?;
        Ok(Self { base, client })
    }

    async fn answer(response: reqwest::Response) -> Result<Answer, String> {
        let status = response.status().as_u16();
        let body = response.bytes().await.map_err(|e| e.to_string())?.to_vec();
        Ok(Answer { status, body })
    }
}

impl Controller for Http {
    async fn post(&self, path: &str, body: &Value) -> Result<Answer, String> {
        let url = format!("{}{path}", self.base);
        let response = self.client.post(&url).json(body).send().await.map_err(|e| e.to_string())?;
        Self::answer(response).await
    }

    async fn get(&self, path: &str) -> Result<Answer, String> {
        let url = format!("{}{path}", self.base);
        let response = self.client.get(&url).send().await.map_err(|e| e.to_string())?;
        Self::answer(response).await
    }
}

/// Where the command's tree comes from: the repository, the commit, and the directory in it.
#[derive(Debug, Clone, PartialEq)]
pub struct Source {
    /// `owner/name` on GitHub.
    pub repo: String,
    /// The 40-hex commit the job checks out.
    pub commit: String,
    /// The command's directory relative to the checkout's top ("" at the top).
    pub dir: String,
}

/// The source of `cwd`'s checkout, or why the job could not have this checkout's tree.
pub fn source_of(cwd: &Path) -> Result<Source, String> {
    let git = |args: &[&str]| -> Result<String, String> {
        let out = cmux_process::Command::new("git")
            .arg("-C")
            .arg(cwd)
            .args(args)
            .output()
            .map_err(|e| format!("git: {e}"))?;
        if !out.status.success() {
            return Err(format!(
                "git {}: {}",
                args.join(" "),
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
    };
    if !git(&["status", "--porcelain", "--untracked-files=no"])?.is_empty() {
        return Err(
            "the checkout has uncommitted changes (a job's tree is a commit, not this VM)".into()
        );
    }
    let commit = git(&["rev-parse", "HEAD"])?;
    if git(&["branch", "-r", "--contains", "HEAD"])?.is_empty() {
        return Err("HEAD is not on any remote branch (a job checks out a pushed commit)".into());
    }
    let repo = github_repo(&git(&["remote", "get-url", "origin"])?)
        .ok_or("origin is not a github.com repository")?;
    let dir = git(&["rev-parse", "--show-prefix"])?.trim_end_matches('/').to_owned();
    Ok(Source { repo, commit, dir })
}

/// `owner/name` of a github.com remote URL (https or ssh), or None.
pub fn github_repo(url: &str) -> Option<String> {
    let rest = url
        .trim()
        .strip_prefix("https://github.com/")
        .or_else(|| url.trim().strip_prefix("git@github.com:"))
        .or_else(|| url.trim().strip_prefix("ssh://git@github.com/"))?;
    let rest = rest.trim_end_matches('/').trim_end_matches(".git");
    let mut parts = rest.split('/');
    let (owner, name) = (parts.next()?, parts.next()?);
    (parts.next().is_none() && !owner.is_empty() && !name.is_empty())
        .then(|| format!("{owner}/{name}"))
}

fn sh_word(s: &str) -> String {
    format!("'{}'", s.replace('\'', r"'\''"))
}

/// The shell the pool runs: fetch `source`'s commit into a fresh directory (quietly, and stop
/// there when it cannot), print [`READY`], then the command in the same relative directory.
pub fn job_script(source: &Source, command: &str) -> String {
    let dir = if source.dir.is_empty() { ".".to_owned() } else { sh_word(&source.dir) };
    format!(
        "{{ git init -q src && cd src && git fetch -q --depth 1 {url} {commit} \
         && git checkout -q FETCH_HEAD && cd {dir}; }} >/dev/null 2>&1 || exit 1\n\
         printf '%s\\n' {ready}\n\
         exec /bin/sh -c {command}\n",
        url = sh_word(&format!("https://github.com/{}.git", source.repo)),
        commit = sh_word(&source.commit),
        ready = sh_word(std::str::from_utf8(READY).unwrap_or_default().trim_end()),
        command = sh_word(command),
    )
}

/// The submit body: an interactive agent job on the Linux pool.
pub fn submit_body(source: &Source, command: &str, start_by_s: u64, agent: &str) -> Value {
    json!({
        "kind": KIND,
        "labels": [POOL_LABEL],
        "repo": source.repo,
        "ref": source.commit,
        "command": job_script(source, command),
        "agent": agent,
        "request_class": "interactive",
        "start_by_s": start_by_s,
    })
}

/// The job fields a caller reads.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct Job {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub exit_code: Option<i32>,
    #[serde(default)]
    pub error: String,
}

impl Job {
    fn terminal(&self) -> bool {
        matches!(self.state.as_str(), "done" | "failed" | "cancelled")
    }
}

/// How a run through the controller ended.
#[derive(Debug, PartialEq)]
pub enum Outcome {
    /// The command ran there: its exit code, and the job's id.
    Ran { exit: i32, job: String },
    /// The command never ran there: the caller takes its usual path. Why.
    HandBack(String),
}

/// The job's log as it is read: everything before [`READY`] is held back (the setup is quiet,
/// so it is nothing), everything after goes to `out`.
struct Log<'a> {
    offset: usize,
    ready: bool,
    held: Vec<u8>,
    out: &'a mut (dyn FnMut(&[u8]) + Send),
}

impl Log<'_> {
    fn take(&mut self, chunk: &[u8]) {
        if self.ready {
            (self.out)(chunk);
            return;
        }
        self.held.extend_from_slice(chunk);
        if let Some(at) = self.held.windows(READY.len()).position(|w| w == READY) {
            self.ready = true;
            let rest = self.held.split_off(at + READY.len());
            self.held.clear();
            if !rest.is_empty() {
                (self.out)(&rest);
            }
        }
    }

    /// Read the job's log from where it stopped until it has no more.
    async fn drain<C: Controller>(&mut self, controller: &C, id: &str) {
        loop {
            let path = format!("/v1/jobs/log?id={id}&offset={}", self.offset);
            let Ok(a) = controller.get(&path).await else { return };
            if a.status != 200 || a.body.is_empty() {
                return;
            }
            self.offset += a.body.len();
            self.take(&a.body);
        }
    }
}

/// Submit `body`, wait for the job, hand the command's output to `out` as it comes: its exit,
/// or a hand-back when the command never ran there. A job still queued `start_by_s` (plus a
/// margin) after the submit is cancelled here too, in case the controller's canceller is late.
pub async fn run<C: Controller>(
    controller: &C,
    body: &Value,
    start_by_s: u64,
    out: &mut (dyn FnMut(&[u8]) + Send),
) -> Outcome {
    let back = Outcome::HandBack;
    let answer = match controller.post("/v1/jobs", body).await {
        Ok(a) => a,
        Err(e) => return back(format!("the controller did not answer: {e}")),
    };
    match answer.status {
        200 => {}
        501 => return back("the controller does not take interactive jobs (501)".into()),
        s => {
            return back(format!(
                "the controller refused the job ({s}): {}",
                excerpt(&answer.body)
            ));
        }
    }
    let mut job: Job = match serde_json::from_slice(&answer.body) {
        Ok(j) => j,
        Err(e) => return back(format!("the controller's answer is not a job: {e}")),
    };
    if job.id.is_empty() {
        return back("the controller named no job".into());
    }
    let id = job.id.clone();
    let began = tokio::time::Instant::now();
    let bound = Duration::from_secs(start_by_s + 15);
    let mut log = Log { offset: 0, ready: false, held: Vec::new(), out };
    loop {
        log.drain(controller, &id).await;
        if job.terminal() {
            log.drain(controller, &id).await;
            return ended(&job, log.ready);
        }
        if job.state == "queued" && began.elapsed() > bound {
            cancel(controller, &id, "not started in time: the caller runs it where it is").await;
            return back(format!("no machine took job {id} in {start_by_s} s"));
        }
        let path = format!("/v1/jobs/wait?id={id}&state={}&timeout={WAIT_S}", job.state);
        let why = match controller.get(&path).await {
            Ok(a) if a.status == 200 => match serde_json::from_slice::<Job>(&a.body) {
                Ok(next) => {
                    job = next;
                    continue;
                }
                Err(e) => format!("the job's state: {e}"),
            },
            Ok(a) => format!("waiting on the job: HTTP {}", a.status),
            Err(e) => format!("waiting on the job: {e}"),
        };
        if log.ready {
            // It ran there and the wait broke: not rerun here (it may not be idempotent).
            return Outcome::Ran { exit: 255, job: id };
        }
        cancel(controller, &id, "the caller lost the job: it runs it where it is").await;
        return back(format!("job {id}: {why}"));
    }
}

async fn cancel<C: Controller>(controller: &C, id: &str, reason: &str) {
    let _ = controller.post(&format!("/v1/jobs/cancel?id={id}"), &json!({"reason": reason})).await;
}

/// A job that ended: the command's exit when it ran, else a hand-back saying why.
fn ended(job: &Job, ready: bool) -> Outcome {
    let id = job.id.clone();
    if !ready {
        let why = if job.error.is_empty() { "its tree could not be set up" } else { &job.error };
        return Outcome::HandBack(format!(
            "job {id} ended {} before the command ran: {why}",
            job.state
        ));
    }
    let exit = match (job.state.as_str(), job.exit_code) {
        (_, Some(exit)) => exit,
        ("done", None) => 0,
        _ => 255,
    };
    Outcome::Ran { exit, job: id }
}

/// The router's notes for this path, on stderr (`run_vm::is_note` knows them).
pub const NOTE: &str = "[run-vm] ci: ";

/// The hook in [`super::run_vm::fork_or_here`]: with the switch on, run `command` (a `class`)
/// as an interactive job, its output on this stdout. `Some(exit)` when it ran there; None (and
/// a note saying why) hands it back to the run-VM path, which runs it as it did before.
pub async fn first(class: &str, command: &str, via: &'static str) -> Option<i32> {
    if !on() {
        return None;
    }
    let here = |why: &str| {
        eprintln!("{NOTE}handed back: {why}");
        None
    };
    let Some(base) = controller_url(|k| std::env::var(k).ok(), client_json().as_deref()) else {
        return here(
            "no build controller is configured (CMUX_CI_CONTROLLER or the fleet client's client.json)",
        );
    };
    let cwd = match std::env::current_dir() {
        Ok(c) => c,
        Err(e) => return here(&format!("no working directory: {e}")),
    };
    let source = match source_of(&cwd) {
        Ok(s) => s,
        Err(e) => return here(&e),
    };
    let http = match Http::new(base) {
        Ok(h) => h,
        Err(e) => return here(&format!("http client: {e}")),
    };
    let start_by = start_by_s(std::env::var(START_BY_ENV).ok().as_deref());
    let agent = std::env::var("CMUX_VM_ID").unwrap_or_else(|_| "acpmux-run-vm".into());
    let body = submit_body(&source, command, start_by, &agent);
    eprintln!("{NOTE}{class}: asking the CI pool (start by {start_by} s)");
    let began = std::time::Instant::now();
    let mut write = |data: &[u8]| {
        use std::io::Write as _;
        let mut stdout = std::io::stdout().lock();
        let _ = stdout.write_all(data);
        let _ = stdout.flush();
    };
    let outcome = run(&http, &body, start_by, &mut write).await;
    let mut row = super::run_vm_rows::Row {
        class: class.to_owned(),
        via: Some(via),
        program: super::run_vm_rows::program_of(command),
        wall_ms: Some(began.elapsed().as_millis() as u64),
        ..Default::default()
    };
    match outcome {
        Outcome::Ran { exit, job } => {
            row.ran = "ci";
            row.exit = Some(exit);
            row.fork = Some(job.clone());
            super::run_vm_rows::write_row(&row);
            eprintln!("{NOTE}ran as job {job}: exit {exit}, {} s", row.wall_ms.unwrap_or(0) / 1000);
            Some(exit)
        }
        Outcome::HandBack(why) => here(&why),
    }
}

fn excerpt(body: &[u8]) -> String {
    let text = String::from_utf8_lossy(body);
    text.trim().chars().take(300).collect()
}

#[cfg(test)]
#[path = "run_vm_ci_tests.rs"]
mod tests;
