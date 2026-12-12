//! The exec router's second place: shared exec hosts. Leo, 2026-12-06: "why not put it into the
//! product? share the servers", and the same morning: get the remote execution working "so that
//! we can just put in all our ... agent sessions on" the Mac session hosts "and then have
//! ourselves work and reserve some other Macs or even Linux machines".
//!
//! A run VM (`run_vm.rs`) is a fork of a Cloud machine, so it exists only inside Cloud machine
//! sessions. A session on an owned machine (a Mac session host with dozens of chats) had nowhere
//! to send a heavy build: it ran on the same cores as every chat's harness. Now the same router
//! sends it to a shared exec host the fleet registry names, and the session stays where it is.
//!
//! **Who routes** ([`plan`]): a host the fleet registry names in role [`SOURCE_ROLE`]
//! (`role_holders`, or the machine's own `roles`), or whose settings say `execRouter.source:
//! true`. `execRouter.source: false` and the run VM kill switch (`CMUX_RUN_VMS=0`,
//! `cloud.runVms: false`) keep everything here. A Cloud machine keeps its run VMs: this place is
//! only asked when there is no Cloud machine id. A machine named in neither keeps today's
//! behaviour exactly.
//!
//! **Where it goes**: the holders of role [`ROLE`], this host left out. A holder is a Mac when its
//! registry entry says `os: "macos"` or names Apple `hardware`; every other holder is Linux.
//! Rust and Go builds and tests go to the Linux holders; Swift and Xcode builds, and a Rust build
//! for an Apple target, go to the Mac holders. With no holder, the settings' `execRouter.target`
//! (a host name or a list of them, reached by `ssh NAME`) are the Linux targets. Among several,
//! the first in the registry's `role_holders` order is taken; a host whose ssh failed inside
//! reach's cooldown is passed over while another is up.
//!
//! **What is shipped** ([`HostLink::prepare`]): the checkout's files as `run_vm.rs` snapshots them
//! (tracked, modified and untracked; `.gitignore`d files never), as one commit pushed with git
//! over ssh into a per-repository object store on the target. Only objects the store lacks cross
//! the wire, so the first command of a repository pays for its tree and each later one for what
//! changed. The target keeps one working copy per (source host, checkout) under
//! `~/.acpmux/exec-mirror/`, set to that commit before the command runs; its ignored files
//! (`target/`, `.build/`) stay between runs, so builds there are incremental. A working copy
//! unused for a day, or the oldest ones while the disk is under 40 GiB free, is removed.
//!
//! **What runs there** ([`host_job_main`], `acpmux exec-host-job`): under a per-working-copy lock,
//! the copy is set to the commit, then the command runs as `sh -c CMD` in the same folder
//! relative to the checkout, exactly as a run VM's (`run_vm_shell.rs`). Its environment is the
//! caller's portable part ([`portable`]): `run_vm_env.rs`'s secrets and host identity are held back
//! as always, and so are this host's own paths (`PATH`, `HOME`, `TMPDIR`, anything under the
//! home or a macOS system folder), each taking the target's own value. A path into the checkout is
//! rewritten to the working copy's. Unlike `sub-fork-job`, the job removes no login files: the
//! target is a shared host whose own sessions hold their own logins, not a fork of this one.
//!
//! **What comes back**: stdout and stderr as they are written, each on its own fd (the working
//! copy's path rewritten to the checkout's), the exit code, and the command's changes inside the
//! checkout as a binary patch applied here (`.gitignore`d outputs such as `target/` stay there).
//! Anything that fails before the command's first output (no ssh, an old acpmux there, a tree
//! that does not match) runs the command here and says why, as every run VM does.

use super::sub_fork::Machines;
use super::sub_fork_run::{ForkLink, Lines};
use super::sub_fork_wire::{B64, Job};
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::OnceLock;

/// The registry role whose holders run other hosts' heavy commands.
pub const ROLE: &str = "agent-exec";
/// The registry role whose holders send their heavy commands to [`ROLE`].
pub const SOURCE_ROLE: &str = "agent-exec-source";
/// Settings: `true` makes this host a source without the registry role, `false` turns it off.
pub const SOURCE_KEY: &str = "execRouter.source";
/// Settings: the Linux targets when no registry host holds [`ROLE`] (a name or a list).
pub const TARGET_KEY: &str = "execRouter.target";
/// The `machine` the router passes for this place (a Cloud machine passes its id).
pub const PLACE: &str = "exec-host";
/// The session variable the shims read: set on sessions of a source host.
pub const SESSION_ENV: &str = "CMUX_EXEC_HOST";
/// Settings: the acpmux the target runs the job with (default `acpmux` on its `PATH`), for a
/// staged rollout of a newer build there.
pub const REMOTE_BIN_KEY: &str = "execRouter.remoteAcpmux";
/// The hidden subcommand the target runs.
pub const JOB: &str = "exec-host-job";
/// The folder under the target's home that holds the stores and working copies.
const MIRROR: &str = ".acpmux/exec-mirror";

/// Where a source sends work.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Targets {
    pub linux: Vec<String>,
    pub mac: Vec<String>,
}

/// The OS a command needs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Os {
    Linux,
    Mac,
}

fn names(v: Option<&Value>) -> Vec<String> {
    match v {
        Some(Value::String(s)) if !s.trim().is_empty() => vec![s.trim().to_owned()],
        Some(Value::Array(a)) => a
            .iter()
            .filter_map(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .collect(),
        _ => Vec::new(),
    }
}

/// Whether registry entry `m` (named `name`) is `me`, by name or alias.
fn is_me(name: &str, m: &Value, me: &str) -> bool {
    let me = me.to_ascii_lowercase();
    name.eq_ignore_ascii_case(&me)
        || m.get("aliases").and_then(Value::as_array).is_some_and(|a| {
            a.iter().filter_map(Value::as_str).any(|x| x.eq_ignore_ascii_case(&me))
        })
}

fn holds(m: &Value, role: &str) -> bool {
    m.get("roles")
        .and_then(Value::as_array)
        .is_some_and(|r| r.iter().any(|x| x.as_str() == Some(role)))
}

fn is_mac(m: &Value) -> bool {
    match m.get("os").and_then(Value::as_str).map(str::to_ascii_lowercase).as_deref() {
        Some("macos" | "darwin" | "mac") => true,
        Some(_) => false,
        None => m.get("hardware").and_then(Value::as_str).is_some_and(|h| !h.trim().is_empty()),
    }
}

/// The targets for `me`, from a registry (role holders already folded in, as
/// [`super::load_registry`] answers) and the settings document: None when `me` is no source or
/// there is nowhere to send.
pub fn targets_in(registry: Option<&Value>, settings: Option<&Value>, me: &str) -> Option<Targets> {
    let setting = settings.and_then(|d| crate::user_settings::value(d, SOURCE_KEY));
    if setting == Some(Value::Bool(false)) {
        return None;
    }
    let machines = registry.and_then(|r| r.get("machines")).and_then(Value::as_object);
    let source_by_role =
        machines.is_some_and(|ms| ms.iter().any(|(n, m)| is_me(n, m, me) && holds(m, SOURCE_ROLE)));
    if !(source_by_role || setting == Some(Value::Bool(true))) {
        return None;
    }
    let mut t = Targets::default();
    // The registry's `role_holders` order is the preference order; a machine that holds the role
    // only in its own `roles` comes after them, by name.
    let mut order: Vec<String> =
        names(registry.and_then(|r| r.pointer(&format!("/role_holders/{ROLE}"))));
    for (name, m) in machines.into_iter().flatten() {
        if holds(m, ROLE) && !order.contains(name) {
            order.push(name.clone());
        }
    }
    for name in order {
        let Some(m) = machines.and_then(|ms| ms.get(&name)) else { continue };
        if !holds(m, ROLE) || is_me(&name, m, me) {
            continue;
        }
        if is_mac(m) { t.mac.push(name) } else { t.linux.push(name) }
    }
    if t.linux.is_empty() && t.mac.is_empty() {
        t.linux = names(settings.and_then(|d| crate::user_settings::value(d, TARGET_KEY)).as_ref())
            .into_iter()
            .filter(|n| !n.eq_ignore_ascii_case(me))
            .collect();
    }
    (!(t.linux.is_empty() && t.mac.is_empty())).then_some(t)
}

/// This host's targets, read once per process: None off a source host, on a Cloud machine, or
/// with run VMs killed.
pub fn plan() -> Option<Targets> {
    static PLAN: OnceLock<Option<Targets>> = OnceLock::new();
    PLAN.get_or_init(|| {
        if super::sub_fork::this_machine().is_some() || !super::run_vm::run_vms_on() {
            return None;
        }
        let me = crate::sent_by::this_host()?;
        let settings = match crate::user_settings::read() {
            crate::user_settings::Settings::Parsed(doc) => Some(doc),
            _ => None,
        };
        targets_in(super::load_registry().as_ref(), settings.as_ref(), &me)
    })
    .clone()
}

/// Where this process's heavy commands go: the Cloud machine's id, else [`PLACE`] on a source.
pub fn place() -> Option<String> {
    super::sub_fork::this_machine().or_else(|| plan().map(|_| PLACE.to_owned()))
}

/// The class and OS a command goes to an exec host as, or None to keep it here. Builds and tests
/// whose inputs are all tracked go (Rust, Go; Swift and Xcode to a Mac); a JavaScript, Python or
/// JVM run needs `.gitignore`d inputs (`node_modules`, a virtualenv) that are never shipped, so it
/// stays. `forced`: the conformance switch sends anything, to Linux first.
pub fn class_of(command: &str, t: &Targets, forced: bool) -> Option<(&'static str, Os)> {
    let heavy = super::run_vm::heavy_class(command);
    let apple = command.contains("apple-darwin") || command.contains("apple-ios");
    let os = match heavy {
        Some(c) if c.starts_with("a Rust ") && apple => Some(Os::Mac),
        Some(c) if c.starts_with("a Rust ") || c.starts_with("a Go ") => Some(Os::Linux),
        Some(c) if c.starts_with("a Swift ") || c.starts_with("an Xcode ") => Some(Os::Mac),
        _ => None,
    };
    let any = || if t.linux.is_empty() { Os::Mac } else { Os::Linux };
    let os = if forced { os.unwrap_or_else(any) } else { os? };
    let have = match os {
        Os::Linux => !t.linux.is_empty(),
        Os::Mac => !t.mac.is_empty(),
    };
    have.then(|| (heavy.unwrap_or("a command CMUX_EXEC_ROUTE=routed sent"), os))
}

/// The programs whose heavy runs go to an exec host under `t` (the shims' [`ROUTES_FILE`]).
///
/// [`ROUTES_FILE`]: super::exec_router::ROUTES_FILE
pub fn routed_programs(t: &Targets) -> Vec<&'static str> {
    let mut v = Vec::new();
    if !t.linux.is_empty() {
        v.extend(["cargo", "go"]);
    }
    if !t.mac.is_empty() {
        v.extend(["swift", "xcodebuild"]);
        if !v.contains(&"cargo") {
            v.push("cargo");
        }
    }
    v
}

/// A short stable hex key for `parts`.
pub fn key(parts: &[&str]) -> String {
    use sha2::Digest as _;
    let mut h = sha2::Sha256::new();
    for p in parts {
        h.update(p.as_bytes());
        h.update([0u8]);
    }
    h.finalize().iter().take(8).map(|b| format!("{b:02x}")).collect()
}

/// The host among `hosts` (in preference order): the first one not `down`, else the first, so
/// the failure is the host's own answer. Every checkout of a source goes to the same host while
/// it is up, which keeps its working copy warm.
pub fn pick(hosts: &[String], down: impl Fn(&str) -> bool) -> Option<String> {
    hosts.iter().find(|h| !down(h)).or_else(|| hosts.first()).cloned()
}

/// The host for `os` from `t`.
pub fn target_for(t: &Targets, os: Os) -> Option<String> {
    let hosts = match os {
        Os::Linux => &t.linux,
        Os::Mac => &t.mac,
    };
    let failures = super::reach::Failures::load();
    let now = crate::store::now_ms();
    pick(hosts, |h| failures.failure(h, now).is_some())
}

/// The variables that name this host's own places: each takes the target's own value.
const HOST_LOCAL: &[&str] = &[
    "PATH",
    "HOME",
    "USER",
    "LOGNAME",
    "SHELL",
    "TMPDIR",
    "PWD",
    "OLDPWD",
    "SHLVL",
    "_",
    "CARGO_HOME",
    "RUSTUP_HOME",
    "GOPATH",
    "GOROOT",
    "GOCACHE",
    "GOMODCACHE",
    "SDKROOT",
    "DEVELOPER_DIR",
    "MANPATH",
    "INFOPATH",
    "COMMAND_MODE",
    "SECURITYSESSIONID",
    "LaunchInstanceID",
];
/// Name prefixes of macOS session variables.
const HOST_PREFIXES: &[&str] =
    &["__CF", "XPC_", "TERM_PROGRAM", "Apple_", "HOMEBREW_", "MallocNano"];
/// Value parts that are a path only this host has.
const HOST_PATHS: &[&str] =
    &["/opt/homebrew", "/Applications/", "/Library/", "/System/", "/private/", "/var/folders/"];

/// The part of a job's environment (`KEY=VALUE` lines, already without `run_vm_env`'s held-back
/// names) that means the same on another host: paths into `checkout` rewritten to `remote`, this
/// host's own places held back. Answers (sent, held names).
pub fn portable(
    env: &[Vec<u8>],
    held: &[String],
    home: &str,
    checkout: &str,
    remote: &str,
) -> (Vec<Vec<u8>>, Vec<String>) {
    let mut sent = Vec::new();
    let mut out_held: Vec<String> = held.to_vec();
    for kv in env {
        let text = String::from_utf8_lossy(kv);
        let Some((k, v)) = text.split_once('=') else { continue };
        let v = if checkout.is_empty() { v.to_owned() } else { v.replace(checkout, remote) };
        let local = HOST_LOCAL.contains(&k)
            || HOST_PREFIXES.iter().any(|p| k.starts_with(p))
            || HOST_PATHS.iter().any(|p| v.contains(p))
            || (!home.is_empty() && v.contains(home));
        if local {
            if !out_held.iter().any(|h| h == k) {
                out_held.push(k.to_owned());
            }
        } else {
            sent.push(format!("{k}={v}").into_bytes());
        }
    }
    for k in HOST_LOCAL {
        if !out_held.iter().any(|h| h == k) {
            out_held.push((*k).to_owned());
        }
    }
    (sent, out_held)
}

/// Whether `name` is one this process's environment holds back from an exec host
/// ([`portable`]), on an exec host source; always false elsewhere. The conformance suite's
/// `whole-env` case leaves these out (`exec_conformance::NORMALIZED`).
pub fn held_here(name: &[u8]) -> bool {
    static HELD: OnceLock<Vec<String>> = OnceLock::new();
    let held = HELD.get_or_init(|| {
        if plan().is_none() {
            return Vec::new();
        }
        let env: Vec<Vec<u8>> =
            std::env::vars().map(|(k, v)| format!("{k}={v}").into_bytes()).collect();
        let home = std::env::var("HOME").unwrap_or_default();
        portable(&env, &[], &home, "", "").1
    });
    held.iter().any(|h| h.as_bytes() == name)
}

/// `data` with every `from` replaced by `to` (the working copy's path to the checkout's).
pub fn rewrite(data: &[u8], from: &[u8], to: &[u8]) -> Vec<u8> {
    if from.is_empty() {
        return data.to_vec();
    }
    let mut out = Vec::with_capacity(data.len());
    let mut rest = data;
    while !rest.is_empty() {
        if rest.starts_with(from) {
            out.extend_from_slice(to);
            rest = rest.get(from.len()..).unwrap_or_default();
        } else if let Some((first, tail)) = rest.split_first() {
            out.push(*first);
            rest = tail;
        }
    }
    out
}

/// No machine to make or delete: the "fork" is the target host itself.
pub struct HostMachines {
    pub target: String,
}

impl Machines for HostMachines {
    async fn fork(&self, _machine: &str, _client_key: &str) -> Result<String, String> {
        Ok(self.target.clone())
    }
    async fn delete(&self, _machine: &str) -> Result<(), String> {
        Ok(())
    }
}

/// The remote side's setup script: the store, the working copy and the eviction; prints the
/// working copy's absolute path. Arguments: store key, working-copy key.
pub const SETUP: &str = r#"set -e
umask 077
R="$HOME/.acpmux/exec-mirror"
S="$R/s-$1.git"
W="$R/w-$2"
mkdir -p "$R"
[ -d "$S" ] || git init -q --bare "$S"
if [ ! -d "$W/.git" ]; then
  mkdir -p "$W"
  git -C "$W" init -q
  echo "$S/objects" > "$W/.git/objects/info/alternates"
fi
touch "$W/.git/acpmux-used"
for d in "$R"/w-*; do
  [ "$d" = "$W" ] && continue
  [ -f "$d/.git/acpmux-used" ] || continue
  if [ -n "$(find "$d/.git/acpmux-used" -mmin +1440 2>/dev/null)" ]; then rm -rf "$d"; fi
done
avail() { df -Pk "$R" | awk 'NR==2 {print int($4/1048576)}'; }
while [ "$(avail)" -lt 40 ]; do
  old=$(ls -1tr "$R"/w-*/.git/acpmux-used 2>/dev/null | grep -v "^$W/" | head -n 1)
  [ -n "$old" ] || break
  rm -rf "${old%/.git/acpmux-used}"
done
printf '%s\n' "$W"
"#;

/// The ssh options every call to a target uses: one multiplexed connection per target, kept a
/// minute, so the setup, the push and the job share one handshake.
fn ssh_opts() -> Vec<String> {
    let dir = crate::config::home().join("ssh-mux");
    let _ = crate::home_fs::create_dir_all(&dir, 0o700);
    let mut v: Vec<String> = [
        "BatchMode=yes",
        "ConnectTimeout=15",
        "ServerAliveInterval=15",
        "ServerAliveCountMax=4",
        "ControlMaster=auto",
        "ControlPersist=60",
    ]
    .iter()
    .flat_map(|o| ["-o".to_owned(), (*o).to_owned()])
    .collect();
    v.push("-o".into());
    v.push(format!("ControlPath={}/%C", dir.display()));
    v
}

fn sh_word(s: &str) -> String {
    format!("'{}'", s.replace('\'', r"'\''"))
}

#[derive(Debug, Clone)]
struct Mirror {
    dir: String,
    sha: String,
}

/// The link to an exec host: [`ForkLink::prepare`] ships the snapshot, `open` runs the job.
pub struct HostLink {
    /// This host's name (part of the working copy's key).
    pub me: String,
    mirror: Mutex<Option<Mirror>>,
}

impl HostLink {
    pub fn new(me: String) -> Self {
        Self { me, mirror: Mutex::new(None) }
    }

    /// The working copy's path on the target, once prepared.
    pub fn remote_dir(&self) -> Option<String> {
        self.mirror.lock().ok()?.as_ref().map(|m| m.dir.clone())
    }
}

async fn run(mut cmd: cmux_process::Command, what: &str) -> Result<Vec<u8>, String> {
    cmd.stdin(cmux_process::Stdio::null());
    let out = tokio::task::spawn_blocking(move || cmd.output())
        .await
        .map_err(|e| format!("{what}: {e}"))?
        .map_err(|e| format!("{what}: {e}"))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        let last = err.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("").trim();
        return Err(format!("{what}: exit {}: {last}", out.status.code().unwrap_or(-1)));
    }
    Ok(out.stdout)
}

/// The checkout's shared object store (worktrees of one repository share it).
fn common_dir(checkout: &Path) -> String {
    super::sub_fork::git(
        checkout,
        None,
        &["rev-parse", "--path-format=absolute", "--git-common-dir"],
        None,
    )
    .map(|o| String::from_utf8_lossy(&o).trim().to_owned())
    .unwrap_or_else(|_| checkout.to_string_lossy().into_owned())
}

impl ForkLink for HostLink {
    async fn prepare(&self, target: &str, checkout: &Path, base: &str) -> Result<(), String> {
        let skey = key(&[&self.me, &common_dir(checkout)]);
        let wkey = key(&[&self.me, &checkout.to_string_lossy()]);
        let mut ssh = cmux_process::Command::new("ssh");
        ssh.args(ssh_opts()).arg(target);
        ssh.arg(format!("sh -c {} sh {skey} {wkey}", sh_word(SETUP)));
        let dir = match run(ssh, "setting up the exec host").await {
            Ok(dir) => dir,
            Err(e) => {
                // ssh's own failure (255: no route, refused, timed out): the next command passes
                // this host over for reach's cooldown instead of waiting on it again.
                if e.contains("exit 255") {
                    let now = crate::store::now_ms();
                    let _ = super::reach::Failures::update(&crate::config::home(), |f| {
                        f.record(target, "exec host ssh failed", now)
                    });
                }
                return Err(e);
            }
        };
        let dir = String::from_utf8_lossy(&dir).lines().last().unwrap_or("").trim().to_owned();
        if !dir.starts_with('/') || !dir.contains(MIRROR) {
            return Err(format!("the exec host answered no working copy ({dir:?})"));
        }
        // One commit of the snapshot's tree, fixed identity and date: the same tree is the same
        // commit, so a repeated command pushes nothing.
        let commit = {
            let mut c = cmux_process::Command::new("git");
            c.arg("-C").arg(checkout).args([
                "commit-tree",
                "--no-gpg-sign",
                base,
                "-m",
                "acpmux exec host",
            ]);
            for (k, v) in [
                ("GIT_AUTHOR_NAME", "acpmux"),
                ("GIT_AUTHOR_EMAIL", "acpmux@localhost"),
                ("GIT_COMMITTER_NAME", "acpmux"),
                ("GIT_COMMITTER_EMAIL", "acpmux@localhost"),
                ("GIT_AUTHOR_DATE", "@0 +0000"),
                ("GIT_COMMITTER_DATE", "@0 +0000"),
            ] {
                c.env(k, v);
            }
            let out = run(c, "git commit-tree").await?;
            String::from_utf8_lossy(&out).trim().to_owned()
        };
        let store = format!("{}/s-{skey}.git", dir.rsplit_once('/').map(|(r, _)| r).unwrap_or(""));
        let mut push = cmux_process::Command::new("git");
        let ssh_cmd = std::iter::once("ssh".to_owned())
            .chain(ssh_opts().into_iter().map(|o| sh_word(&o)))
            .collect::<Vec<_>>()
            .join(" ");
        push.arg("-C").arg(checkout).env("GIT_SSH_COMMAND", ssh_cmd);
        push.args(["push", "-q", "--no-verify", "--force"]);
        push.arg(format!("{target}:{store}"));
        push.arg(format!("{commit}:refs/acpmux/w-{wkey}"));
        run(push, "git push to the exec host").await?;
        if let Ok(mut m) = self.mirror.lock() {
            *m = Some(Mirror { dir, sha: commit });
        }
        Ok(())
    }

    async fn start(&self, _target: &str) -> Result<(), String> {
        Ok(())
    }

    async fn open(&self, target: &str, job: &Job) -> Result<Lines, String> {
        use tokio::io::AsyncWriteExt as _;
        let m = self.mirror.lock().ok().and_then(|m| m.clone()).ok_or("not prepared")?;
        let local = job.checkout.to_string_lossy().into_owned();
        let mut job = job.clone();
        let rel = job
            .cwd
            .as_deref()
            .and_then(|c| c.strip_prefix(&job.checkout).ok())
            .map(Path::to_path_buf);
        job.checkout = PathBuf::from(&m.dir);
        job.cwd = Some(match rel {
            Some(r) if !r.as_os_str().is_empty() => PathBuf::from(&m.dir).join(r),
            _ => PathBuf::from(&m.dir),
        });
        job.path = None;
        let home = std::env::var("HOME").unwrap_or_default();
        let env: Vec<Vec<u8>> = job.env.iter().map(|b| b.0.clone()).collect();
        let (sent, held) = portable(&env, &job.env_held, &home, &local, &m.dir);
        job.env = sent.into_iter().map(B64).collect();
        job.env_held = held;
        let mut ssh = cmux_process::Command::new("ssh");
        ssh.args(ssh_opts()).arg(target);
        let bin = remote_bin();
        ssh.arg(format!("cd {} && exec {bin} {JOB} --at {}", sh_word(&m.dir), sh_word(&m.sha)));
        ssh.stdin(cmux_process::Stdio::piped())
            .stdout(cmux_process::Stdio::piped())
            .stderr(cmux_process::Stdio::null());
        let mut child = ssh.spawn().map_err(|e| format!("ssh: {e}"))?;
        let stdin = child.stdin.take().ok_or("ssh: no stdin")?;
        let mut stdin =
            tokio::process::ChildStdin::from_std(stdin).map_err(|e| format!("ssh: {e}"))?;
        let body = serde_json::to_vec(&job).map_err(|e| format!("job: {e}"))?;
        stdin.write_all(&body).await.map_err(|e| format!("ssh: {e}"))?;
        drop(stdin);
        let stdout = child.stdout.take().ok_or("ssh: no stdout")?;
        let stdout =
            tokio::process::ChildStdout::from_std(stdout).map_err(|e| format!("ssh: {e}"))?;
        Ok(super::sub_fork_run::owned_lines(stdout, child))
    }
}

/// Run `command` (a `class`) on this host's exec host: `Some(exit)` when it ran there, None when
/// it must run here (the row says why). `run_vm::fork_or_here` hands [`PLACE`] here.
#[cfg(unix)]
pub async fn host_or_here(
    class: &'static str,
    command: &str,
    via: &'static str,
) -> anyhow::Result<Option<i32>> {
    use super::run_vm::NOTE_RAN_HERE;
    let force = super::exec_router::Force::from_env() == super::exec_router::Force::Routed;
    let (Some(t), Some(me)) = (plan(), crate::sent_by::this_host()) else {
        eprintln!("{NOTE_RAN_HERE}this host sends no work to an exec host");
        return Ok(None);
    };
    let Some((_, os)) = class_of(command, &t, force) else {
        eprintln!("{NOTE_RAN_HERE}no exec host runs this kind of command");
        return Ok(None);
    };
    let cwd = std::env::current_dir()?;
    let Some(target) = target_for(&t, os) else {
        eprintln!("{NOTE_RAN_HERE}no exec host");
        return Ok(None);
    };
    eprintln!("[run-vm] {class}{}slot on exec host {target}", super::run_vm::NOTE_ASKING);
    let link = HostLink::new(me);
    let machines = std::sync::Arc::new(HostMachines { target: target.clone() });
    let local = super::sub_fork::git(&cwd, None, &["rev-parse", "--show-toplevel"], None)
        .map(|o| String::from_utf8_lossy(&o).trim().to_owned())
        .unwrap_or_default();
    let call = super::run_vm::Call {
        class,
        command,
        cwd: &cwd,
        env: std::env::vars_os().collect(),
        merged: super::run_vm_shell::stdio_merged(),
        size: None,
    };
    let map = |d: &[u8]| match link.remote_dir() {
        Some(r) if !local.is_empty() => rewrite(d, r.as_bytes(), local.as_bytes()),
        _ => d.to_vec(),
    };
    super::run_vm::replayed(machines, &link, &target, &call, via, &map).await
}

#[cfg(not(unix))]
pub async fn host_or_here(
    class: &'static str,
    command: &str,
    via: &'static str,
) -> anyhow::Result<Option<i32>> {
    let _ = (class, command, via);
    Ok(None)
}

/// The target's acpmux, shell-quoted: [`REMOTE_BIN_KEY`] or `acpmux`.
fn remote_bin() -> String {
    let doc = match crate::user_settings::read() {
        crate::user_settings::Settings::Parsed(doc) => Some(doc),
        _ => None,
    };
    doc.and_then(|d| crate::user_settings::value(&d, REMOTE_BIN_KEY))
        .and_then(|v| v.as_str().map(str::trim).filter(|s| !s.is_empty()).map(sh_word))
        .unwrap_or_else(|| "acpmux".to_owned())
}

/// `acpmux exec-host-job --at COMMIT`, on the target: lock the working copy, set it to `COMMIT`,
/// run the job's command (`run_vm_shell.rs`), frames on stdout. Removes no login files: this is a
/// shared host, not a fork of the caller (module doc).
pub async fn host_job_main(at: Option<&str>) -> anyhow::Result<()> {
    use super::sub_fork_run::Frame;
    use tokio::io::AsyncWriteExt as _;
    let mut input = Vec::new();
    tokio::io::AsyncReadExt::read_to_end(&mut tokio::io::stdin(), &mut input).await?;
    let mut stdout = tokio::io::stdout();
    let say = |e: String| Frame::Error(e).line();
    let job = match serde_json::from_slice::<Job>(&input) {
        Ok(job) if job.command.is_some() => job,
        Ok(_) => {
            stdout.write_all(say("an exec host runs commands only".into()).as_bytes()).await?;
            return Ok(stdout.flush().await?);
        }
        Err(e) => {
            stdout.write_all(say(format!("not a job: {e}")).as_bytes()).await?;
            return Ok(stdout.flush().await?);
        }
    };
    // One command per working copy at a time; the lock's descriptor is close-on-exec, so nothing
    // the command leaves running holds it.
    let lock_path = job.checkout.join(".git").join("acpmux-exec.lock");
    let lock = tokio::task::spawn_blocking(move || -> std::io::Result<std::fs::File> {
        let f = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(&lock_path)?;
        f.lock()?;
        Ok(f)
    })
    .await?;
    let _lock = match lock {
        Ok(f) => f,
        Err(e) => {
            stdout.write_all(say(format!("lock: {e}")).as_bytes()).await?;
            return Ok(stdout.flush().await?);
        }
    };
    if let Some(sha) = at {
        let set = super::sub_fork::git(
            &job.checkout,
            None,
            &["checkout", "-q", "-f", "--detach", sha],
            None,
        )
        .and_then(|_| super::sub_fork::git(&job.checkout, None, &["clean", "-fdq"], None));
        if let Err(e) = set {
            stdout.write_all(say(format!("setting the working copy: {e}")).as_bytes()).await?;
            return Ok(stdout.flush().await?);
        }
    }
    super::sub_fork_run::run_job(&job, &super::run_vm_shell::ShellHarness, &mut stdout).await?;
    stdout.flush().await?;
    Ok(())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "exec_hosts_tests.rs"]
mod tests;
