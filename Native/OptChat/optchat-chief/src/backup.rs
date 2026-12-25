//! The remote backup of the memory's text export (decision 2026-10-06):
//! after each turn's commit, the chat directory's history is pushed to a
//! private per-Chief repository, `manaflow-ai/chief-memory-<chief id>`,
//! created with `gh` on the first push. A moved remote branch is fetched and
//! merged before retrying, never forced.
//!
//! Before a push, the export lines added since the last scanned commit
//! (`refs/optchat/backup-scanned`) are scanned for secrets (gitleaks when it is
//! on PATH, else a built-in set of token and key shapes). A hit never leaves
//! the machine and never stops the backup: its line (file and message id) goes
//! to `backup-kept-out.txt`, a `backup_kept_out` trace event is written, and
//! from then on each push is a commit of HEAD's tree without the kept-out
//! lines, so no pushed commit holds them. An id the user allows
//! (`backup-allow.txt`: one message id or summary name per line) is pushed
//! with the next turn. (A hold never moved the scan base: 2026-12-06, every turn ran
//! gitleaks over 8,579 commits and nothing pushed for six weeks.) A failed push
//! is retried with bounded jittered backoff by the persister thread; after the
//! retry window the status becomes `blocked` instead of retrying forever. It
//! never blocks a turn.
//!
//! Configuration per Chief home: `OPTCHAT_BACKUP_REMOTE=on|off`, else
//! `optchat/settings.json` `{"backup": {"remote": true|false}}`, else on
//! when `gh auth status` succeeds, except for a tagged dev home
//! (`.../tags/<tag>`, an app's `.../isolated/<tag>`, or a DEV build's own
//! `.../com.cmuxterm.app.debug.<tag>`),
//! which stays off unless configured: every dogfood tag has its own home
//! and would otherwise make its own repository.
//! `OPTCHAT_BACKUP_URL` pushes to another remote instead (a local bare
//! repository in tests).

use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};

use crate::paths::Paths;

/// The GitHub organization the backups live in.
pub const ORG: &str = "manaflow-ai";
/// The git remote name in the chat repository.
const REMOTE: &str = "backup";
/// The remote-tracking ref of the last pushed commit.
const PUSHED: &str = "refs/remotes/backup/main";
/// The last local commit whose added lines were scanned and backed up.
const SCANNED: &str = "refs/optchat/backup-scanned";
/// The last pushed commit made without the kept-out lines. Once it exists,
/// local history (which holds them) is never pushed.
const PUBLISHED: &str = "refs/optchat/backup-published";
/// Git's empty tree: the base of the first scan.
const EMPTY_TREE: &str = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";
const FIRST_RETRY: Duration = Duration::from_secs(30);
const LAST_RETRY: Duration = Duration::from_secs(30 * 60);
const MAX_RETRIES: u32 = 8;
const RETRY_WINDOW: Duration = Duration::from_secs(6 * 60 * 60);
const RECONCILE_ATTEMPTS: u32 = 4;

/// Where a backup goes and where it reports.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BackupConfig {
    /// On, off, or None: on when `gh auth status` succeeds (checked once).
    pub remote: Option<bool>,
    /// A tagged dev home: None above means off.
    pub tagged: bool,
    /// The push URL; None: the per-Chief GitHub repository.
    pub url: Option<String>,
    /// `manaflow-ai/chief-memory-<chief id>`.
    pub repo: String,
    /// `optchat/backup.json`: the last outcome, for the debug view and stats.
    pub status: PathBuf,
    /// `optchat/traces/`: `backup_*` events in the trace format.
    pub traces: PathBuf,
    /// `optchat/backup-allow.txt`: hits the user allowed.
    pub allow: PathBuf,
}

/// A build's own Chief home (one Chief per build: every cmux bundle but
/// NIGHTLY, `~/.cmux/chief/<bundle id>[.<account>]`, cmux-tui
/// `cli/chief/home.rs`): like a tagged home, its remote backup stays off
/// unless configured, so dogfood tags and second identities make no
/// repositories. NIGHTLY's shared home is `~/.cmux/chief/<account>`.
fn local_by_default(home: &Path) -> bool {
    let parent = home.parent().and_then(Path::file_name);
    if parent.is_some_and(|name| name == "tags" || name == "isolated") {
        return true;
    }
    home.file_name()
        .and_then(|n| n.to_str())
        .is_some_and(|name| {
            (name == "com.cmuxterm.app" || name.starts_with("com.cmuxterm.app."))
                && name != "com.cmuxterm.app.nightly"
        })
}

fn on_off(text: &str) -> Option<bool> {
    match text.trim().to_ascii_lowercase().as_str() {
        "on" | "1" | "true" | "yes" => Some(true),
        "off" | "0" | "false" | "no" => Some(false),
        _ => None,
    }
}

impl BackupConfig {
    /// The configuration of the Chief home `paths` with id `chief_id`.
    pub fn for_home(paths: &Paths, chief_id: &str) -> BackupConfig {
        let settings = std::fs::read(paths.root.join("settings.json"))
            .ok()
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .and_then(|v| v.pointer("/backup/remote").and_then(Value::as_bool));
        let remote = crate::cli::env("OPTCHAT_BACKUP_REMOTE")
            .and_then(|v| on_off(&v))
            .or(settings);
        // Named Chiefs live under <app home>/c/<id> (chief_brains::brain_home).
        // Inherit only the default, never another Chief's settings or destination.
        let owner = paths
            .home
            .parent()
            .filter(|dir| dir.file_name().is_some_and(|n| n == "c"))
            .and_then(Path::parent);
        let tagged = local_by_default(&paths.home) || owner.is_some_and(local_by_default);
        BackupConfig {
            remote,
            tagged,
            url: crate::cli::env("OPTCHAT_BACKUP_URL"),
            repo: format!("{ORG}/chief-memory-{chief_id}"),
            status: paths.root.join("backup.json"),
            traces: paths.root.join("traces"),
            allow: paths.root.join("backup-allow.txt"),
        }
    }
}

/// What one backup attempt did.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
    /// Remote backup is off for this home.
    Off,
    /// Nothing new since the last push.
    UpToDate,
    Pushed {
        head: String,
    },
    /// A possible secret in `what` ("message 12", "summary 8+4"): not pushed.
    Held {
        what: String,
        rule: String,
    },
    /// The push failed; retried after `retry`.
    Failed {
        error: String,
        retry: Duration,
    },
    /// A turn arrived before the next scheduled retry.
    Waiting {
        error: String,
        retry: Duration,
    },
    /// The backup could not be reconciled within its retry window.
    Blocked {
        error: String,
        attempts: u32,
    },
}

pub struct Backup {
    config: BackupConfig,
    remote: Option<bool>,
    created: bool,
    retries: u32,
    retry_until: Option<Instant>,
    due: Option<Instant>,
    last_error: Option<String>,
    blocked: Option<(String, u32)>,
}

/// One secret shape: a prefix, the characters that follow it and how many.
struct Shape {
    rule: &'static str,
    prefix: &'static str,
    chars: fn(u8) -> bool,
    min: usize,
}

fn token(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'-'
}

fn alnum(b: u8) -> bool {
    b.is_ascii_alphanumeric()
}

fn upper_digit(b: u8) -> bool {
    b.is_ascii_uppercase() || b.is_ascii_digit()
}

fn url_part(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'/' || b == b'_' || b == b'-'
}

const SHAPES: &[Shape] = &[
    Shape {
        rule: "github-token",
        prefix: "ghp_",
        chars: alnum,
        min: 36,
    },
    Shape {
        rule: "github-token",
        prefix: "gho_",
        chars: alnum,
        min: 36,
    },
    Shape {
        rule: "github-token",
        prefix: "ghu_",
        chars: alnum,
        min: 36,
    },
    Shape {
        rule: "github-token",
        prefix: "ghs_",
        chars: alnum,
        min: 36,
    },
    Shape {
        rule: "github-token",
        prefix: "ghr_",
        chars: alnum,
        min: 36,
    },
    Shape {
        rule: "github-pat",
        prefix: "github_pat_",
        chars: token,
        min: 60,
    },
    Shape {
        rule: "anthropic-key",
        prefix: "sk-ant-",
        chars: token,
        min: 32,
    },
    Shape {
        rule: "openai-key",
        prefix: "sk-proj-",
        chars: token,
        min: 32,
    },
    Shape {
        rule: "openai-key",
        prefix: "sk-svcacct-",
        chars: token,
        min: 32,
    },
    Shape {
        rule: "aws-access-key",
        prefix: "AKIA",
        chars: upper_digit,
        min: 16,
    },
    Shape {
        rule: "aws-access-key",
        prefix: "ASIA",
        chars: upper_digit,
        min: 16,
    },
    Shape {
        rule: "slack-token",
        prefix: "xoxb-",
        chars: token,
        min: 20,
    },
    Shape {
        rule: "slack-token",
        prefix: "xoxp-",
        chars: token,
        min: 20,
    },
    Shape {
        rule: "slack-token",
        prefix: "xoxa-",
        chars: token,
        min: 20,
    },
    Shape {
        rule: "slack-webhook",
        prefix: "hooks.slack.com/services/T",
        chars: url_part,
        min: 20,
    },
    Shape {
        rule: "stripe-key",
        prefix: "sk_live_",
        chars: alnum,
        min: 20,
    },
    Shape {
        rule: "stripe-key",
        prefix: "rk_live_",
        chars: alnum,
        min: 20,
    },
    Shape {
        rule: "google-api-key",
        prefix: "AIza",
        chars: token,
        min: 35,
    },
    Shape {
        rule: "npm-token",
        prefix: "npm_",
        chars: alnum,
        min: 36,
    },
];

/// The first secret shape in `text`, if any (the built-in scan).
pub fn find_secret(text: &str) -> Option<&'static str> {
    let bytes = text.as_bytes();
    if text.contains("-----BEGIN") && text.contains("PRIVATE KEY-----") {
        return Some("private-key");
    }
    for shape in SHAPES {
        let mut from = 0;
        while let Some(k) = text[from..].find(shape.prefix) {
            let start = from + k;
            let before = start.checked_sub(1).map(|p| bytes[p]);
            let after = start + shape.prefix.len();
            let run = bytes[after..]
                .iter()
                .take_while(|b| (shape.chars)(**b))
                .count();
            if before.is_none_or(|b| !b.is_ascii_alphanumeric()) && run >= shape.min {
                return Some(shape.rule);
            }
            from = after;
        }
    }
    None
}

/// Whether the user allowed `what` ("message 12": by id or whole name).
fn is_allowed(allowed: &[String], what: &str) -> bool {
    let id = what.rsplit(' ').next().unwrap_or("");
    allowed.iter().any(|a| a == id || a == what)
}

/// Which message or summary an added export line is.
fn line_owner(line: &str) -> String {
    match serde_json::from_str::<Value>(line) {
        Ok(v) => match (
            v.get("l").and_then(Value::as_u64),
            v.get("i").and_then(Value::as_u64),
        ) {
            (Some(l), Some(i)) => {
                format!("summary {}", optchat_host::NodeId::new(l as u32, i).name())
            }
            (None, Some(i)) => format!("message {i}"),
            _ => "an export line".to_owned(),
        },
        Err(_) => "an export line".to_owned(),
    }
}

fn git_raw(dir: &Path, args: &[&str]) -> Result<String, String> {
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args([
            "-c",
            "user.name=optchat-chief",
            "-c",
            "user.email=optchat-chief@localhost",
            "-c",
            "commit.gpgsign=false",
        ])
        .args(args)
        .output()
        .map_err(|e| format!("running git: {e}"))?;
    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    } else {
        Err(format!(
            "git {}: {}",
            args.join(" "),
            String::from_utf8_lossy(&out.stderr).trim()
        ))
    }
}

fn git(dir: &Path, args: &[&str]) -> Result<String, String> {
    git_raw(dir, args).map(|out| out.trim().to_owned())
}

fn gh(args: &[&str]) -> Result<String, String> {
    let out = Command::new("gh")
        .args(args)
        .output()
        .map_err(|e| format!("running gh: {e}"))?;
    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
    } else {
        Err(format!(
            "gh {}: {}",
            args.join(" "),
            String::from_utf8_lossy(&out.stderr).trim()
        ))
    }
}

fn retry_delay(attempt: u32) -> Duration {
    let exponent = attempt.saturating_sub(1).min(5);
    let base = (FIRST_RETRY * (1u32 << exponent)).min(LAST_RETRY);
    // A small process-local jitter keeps Chiefs that notice the same remote
    // move from waking and colliding on the same schedule.
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.subsec_nanos());
    let percent = 75 + nanos % 51;
    Duration::from_millis((base.as_millis() * u128::from(percent) / 100) as u64)
}

fn index_blob(dir: &Path, stage: u8, path: &str) -> Option<String> {
    let spec = format!(":{stage}:{path}");
    git_raw(dir, &["show", &spec]).ok()
}

/// Merge two JSONL export versions when both writers only appended records.
/// A changed or removed existing line is left as a real conflict so no memory
/// is silently replaced by a second writer.
fn merge_jsonl(
    base: Option<&str>,
    ours: Option<&str>,
    theirs: Option<&str>,
) -> Result<String, String> {
    let Some(ours) = ours else {
        return Err("one writer removed an export file".into());
    };
    let Some(theirs) = theirs else {
        return Err("one writer removed an export file".into());
    };
    let base = base.unwrap_or("");
    if !ours.starts_with(base) || !theirs.starts_with(base) {
        return Err("both writers changed existing export lines".into());
    }
    let mut merged = base.to_owned();
    let mut seen = merged
        .lines()
        .map(str::to_owned)
        .collect::<std::collections::HashSet<_>>();
    for tail in [&ours[base.len()..], &theirs[base.len()..]] {
        if tail.is_empty() {
            continue;
        }
        if !tail.ends_with('\n') {
            return Err("an export append is not a complete JSONL line".into());
        }
        for line in tail.lines() {
            if seen.insert(line.to_owned()) {
                merged.push_str(line);
                merged.push('\n');
            }
        }
    }
    Ok(merged)
}

fn reconcile_remote(dir: &Path) -> Result<(), String> {
    // A newly created backup repository has no branch yet. Fetch reports that
    // case as an error, but there is nothing to reconcile until the first push.
    let _ = git(dir, &["fetch", "--quiet", REMOTE, "main"]);
    let remote = match git(
        dir,
        &["rev-parse", "--verify", "-q", "refs/remotes/backup/main"],
    ) {
        Ok(remote) => remote,
        Err(_) => return Ok(()),
    };
    if git(dir, &["merge-base", "--is-ancestor", "HEAD", &remote]).is_ok() {
        git(dir, &["merge", "--ff-only", &remote])?;
        return Ok(());
    }
    if git(dir, &["merge-base", "--is-ancestor", &remote, "HEAD"]).is_ok() {
        return Ok(());
    }

    let merge = git(
        dir,
        &[
            "merge",
            "--no-commit",
            "--no-ff",
            "--allow-unrelated-histories",
            &remote,
        ],
    );
    if let Err(merge_error) = merge {
        let conflicts = match git(dir, &["diff", "--name-only", "--diff-filter=U"]) {
            Ok(conflicts) => conflicts,
            Err(error) => {
                let _ = git(dir, &["merge", "--abort"]);
                return Err(error);
            }
        };
        if conflicts.is_empty() {
            let _ = git(dir, &["merge", "--abort"]);
            return Err(merge_error);
        }
        for path in conflicts.lines() {
            if !(path.starts_with("main/") || path.starts_with("tree/")) {
                let _ = git(dir, &["merge", "--abort"]);
                return Err(format!("merge conflict in non-memory file {path}"));
            }
            let merged = match merge_jsonl(
                index_blob(dir, 1, path).as_deref(),
                index_blob(dir, 2, path).as_deref(),
                index_blob(dir, 3, path).as_deref(),
            ) {
                Ok(merged) => merged,
                Err(why) => {
                    let _ = git(dir, &["merge", "--abort"]);
                    return Err(format!("merge conflict in {path}: {why}"));
                }
            };
            if let Err(error) = std::fs::write(dir.join(path), merged) {
                let _ = git(dir, &["merge", "--abort"]);
                return Err(format!("write merged export {path}: {error}"));
            }
            if let Err(error) = git(dir, &["add", "--", path]) {
                let _ = git(dir, &["merge", "--abort"]);
                return Err(error);
            }
        }
    }
    if let Err(error) = git(
        dir,
        &["commit", "-q", "-m", "Merge remote Chief memory backup"],
    ) {
        let _ = git(dir, &["merge", "--abort"]);
        return Err(format!("commit reconciled memory: {error}"));
    }
    Ok(())
}

impl Backup {
    pub fn new(config: BackupConfig) -> Backup {
        Backup {
            remote: config.remote,
            config,
            created: false,
            retries: 0,
            retry_until: None,
            due: None,
            last_error: None,
            blocked: None,
        }
    }

    /// When a failed push should be tried again.
    pub fn due(&self) -> Option<Instant> {
        self.due
    }

    fn url(&self) -> String {
        self.config
            .url
            .clone()
            .unwrap_or_else(|| format!("https://github.com/{}.git", self.config.repo))
    }

    fn allowed(&self) -> Vec<String> {
        std::fs::read_to_string(&self.config.allow)
            .unwrap_or_default()
            .lines()
            .map(|l| l.trim().to_owned())
            .filter(|l| !l.is_empty() && !l.starts_with('#'))
            .collect()
    }

    /// Every possible secret in the export lines added in `base..HEAD`, as
    /// (file, owner, rule); allowed owners are left out.
    fn scan(&self, dir: &Path, base: &str) -> Result<Vec<(String, String, String)>, String> {
        let mut hits = gitleaks(dir, base)?;
        let diff = git(
            dir,
            &[
                "diff",
                "--unified=0",
                "--no-color",
                "--src-prefix=a/",
                "--dst-prefix=b/",
                base,
                "HEAD",
                "--",
                "main",
                "tree",
            ],
        )?;
        let mut file = String::new();
        for line in diff.lines() {
            if let Some(path) = line.strip_prefix("+++ b/") {
                file = path.to_owned();
                continue;
            }
            let Some(added) = line.strip_prefix('+').filter(|_| !line.starts_with("+++")) else {
                continue;
            };
            if let Some(rule) = find_secret(added) {
                hits.push((file.clone(), line_owner(added), rule.to_owned()));
            }
        }
        let allowed = self.allowed();
        hits.retain(|(_, what, _)| !is_allowed(&allowed, what));
        Ok(hits)
    }

    /// `backup-kept-out.txt`: one `file<TAB>owner` line per line kept out.
    fn kept_out_path(&self) -> PathBuf {
        self.config.allow.with_file_name("backup-kept-out.txt")
    }

    /// The kept-out lines the user has not allowed. Unreadable, malformed,
    /// or missing after a kept-out push is an error: nothing may be pushed then.
    fn kept_out(&self, dir: &Path) -> Result<Vec<(String, String)>, String> {
        let path = self.kept_out_path();
        let text = match std::fs::read_to_string(&path) {
            Ok(text) => text,
            Err(e)
                if e.kind() == std::io::ErrorKind::NotFound
                    && git(dir, &["rev-parse", "--verify", "-q", PUBLISHED]).is_err() =>
            {
                String::new()
            }
            Err(e) => return Err(format!("read {}: {e}", path.display())),
        };
        let allowed = self.allowed();
        let mut kept = Vec::new();
        for line in text.lines().filter(|l| !l.trim().is_empty()) {
            let (file, what) = line
                .split_once('\t')
                .ok_or_else(|| format!("{}: a line is not file<TAB>owner", path.display()))?;
            if !is_allowed(&allowed, what) {
                kept.push((file.to_owned(), what.to_owned()));
            }
        }
        Ok(kept)
    }

    /// The scan base: the last scanned commit, else the last pushed one.
    #[doc(hidden)]
    pub fn scan_base(dir: &Path) -> String {
        git(dir, &["rev-parse", "--verify", "-q", SCANNED])
            .or_else(|_| git(dir, &["rev-parse", "--verify", "-q", PUSHED]))
            .unwrap_or_else(|_| EMPTY_TREE.to_owned())
    }

    /// The commit to push for `head`: `head` itself while nothing was kept
    /// out. Else a commit on top of the last pushed one whose memory files are
    /// the pushed lines plus the local lines they lack, kept-out lines never
    /// added: the remote only ever grows by appends, whoever wrote it.
    fn publish(&self, dir: &Path, head: &str) -> Result<String, String> {
        let kept = self.kept_out(dir)?;
        if kept.is_empty() && git(dir, &["rev-parse", "--verify", "-q", PUBLISHED]).is_err() {
            return Ok(head.to_owned());
        }
        let parent = git(dir, &["rev-parse", "--verify", "-q", PUSHED]).ok();
        let tmp = private_temp()?;
        let index = tmp.join("index");
        let with_index = |args: &[&str]| -> Result<String, String> {
            let out = Command::new("git")
                .arg("-C")
                .arg(dir)
                .args(args)
                .env("GIT_INDEX_FILE", &index)
                .output()
                .map_err(|e| format!("running git: {e}"))?;
            if !out.status.success() {
                let why = String::from_utf8_lossy(&out.stderr);
                return Err(format!("git {}: {}", args.join(" "), why.trim()));
            }
            Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
        };
        let tree = (|| {
            with_index(&["read-tree", parent.as_deref().unwrap_or("--empty")])?;
            let changed = match &parent {
                Some(p) => git(dir, &["diff", "--name-only", "--no-renames", p, head])?,
                None => git(dir, &["ls-tree", "-r", "--name-only", head])?,
            };
            for path in changed.lines() {
                // A file gone locally stays as pushed; any other read error
                // could let a kept-out line through: no push.
                if git(dir, &["ls-tree", "--name-only", head, "--", path])?.is_empty() {
                    continue;
                }
                let ours = git_raw(dir, &["show", &format!("{head}:{path}")])?;
                let mut out = match &parent {
                    Some(p)
                        if !git(dir, &["ls-tree", "--name-only", p, "--", path])?.is_empty() =>
                    {
                        git_raw(dir, &["show", &format!("{p}:{path}")])?
                    }
                    _ => String::new(),
                };
                if !out.is_empty() && !out.ends_with('\n') {
                    out.push('\n');
                }
                let mut seen: std::collections::HashSet<String> =
                    out.lines().map(str::to_owned).collect();
                let here: Vec<&str> = kept
                    .iter()
                    .filter(|(f, _)| f == path)
                    .map(|(_, w)| w.as_str())
                    .collect();
                for line in ours.lines() {
                    let kept_line = !here.is_empty() && here.contains(&line_owner(line).as_str());
                    if !kept_line && seen.insert(line.to_owned()) {
                        out.push_str(line);
                        out.push('\n');
                    }
                }
                let blob = hash_blob(dir, out)?;
                with_index(&[
                    "update-index",
                    "--add",
                    "--cacheinfo",
                    &format!("100644,{blob},{path}"),
                ])?;
            }
            with_index(&["write-tree"])
        })();
        let _ = std::fs::remove_dir_all(&tmp);
        let tree = tree?;
        if let Some(p) = &parent
            && git(dir, &["rev-parse", &format!("{p}^{{tree}}")])
                .ok()
                .as_deref()
                == Some(tree.as_str())
        {
            return Ok(p.clone());
        }
        let message = format!("Chief memory ({} lines kept out)", kept.len());
        let mut args = vec!["commit-tree", tree.as_str(), "-m", message.as_str()];
        if let Some(p) = &parent {
            args.extend(["-p", p.as_str()]);
        }
        git(dir, &args)
    }

    /// One attempt: scan what is new since the last push, then push it.
    pub fn run(&mut self, dir: &Path) -> Outcome {
        self.run_at(dir, Instant::now())
    }

    /// Run a backup against a supplied clock. The persister uses [`Self::run`]
    /// with the real clock. This entry point keeps retry-bound tests
    /// deterministic without sleeping through the production backoff.
    #[doc(hidden)]
    pub fn run_at(&mut self, dir: &Path, now: Instant) -> Outcome {
        if let Some((error, attempts)) = &self.blocked {
            return Outcome::Blocked {
                error: error.clone(),
                attempts: *attempts,
            };
        }
        if let Some(at) = self.due
            && now < at
        {
            return Outcome::Waiting {
                error: self
                    .last_error
                    .clone()
                    .unwrap_or_else(|| "backup retry is pending".to_owned()),
                retry: at.saturating_duration_since(now),
            };
        }
        let outcome = self.attempt(dir, now);
        match &outcome {
            Outcome::Failed { .. } | Outcome::Waiting { .. } | Outcome::Blocked { .. } => {}
            _ => {
                self.retries = 0;
                self.retry_until = None;
                self.due = None;
                self.last_error = None;
            }
        }
        if let Outcome::Blocked { error, attempts } = &outcome {
            self.blocked = Some((error.clone(), *attempts));
        }
        self.report(&outcome);
        outcome
    }

    fn attempt(&mut self, dir: &Path, now: Instant) -> Outcome {
        let (url, tagged) = (self.config.url.is_some(), self.config.tagged);
        let remote = *self
            .remote
            .get_or_insert_with(|| url || (!tagged && gh(&["auth", "status"]).is_ok()));
        if !remote {
            return Outcome::Off;
        }
        let Ok(head) = git(dir, &["rev-parse", "--verify", "-q", "HEAD"]) else {
            return Outcome::UpToDate;
        };
        let base = Self::scan_base(dir);
        if base == head {
            return Outcome::UpToDate;
        }
        let hits = match self.scan(dir, &base) {
            Ok(hits) => hits,
            Err(error) => return self.failed(error, now),
        };
        let known = match self.kept_out(dir) {
            Ok(known) => known,
            Err(error) => return self.failed(error, now),
        };
        let mut lines = String::new();
        for (file, what, rule) in hits {
            if !known.iter().any(|(f, w)| *f == file && *w == what)
                && !lines.contains(&format!("{file}\t{what}\n"))
            {
                trace_event(
                    &self.config.traces,
                    "backup_kept_out",
                    json!({"what": what, "rule": rule}),
                );
                lines.push_str(&format!("{file}\t{what}\n"));
            }
        }
        if !lines.is_empty() {
            use std::io::Write;
            // A torn last line must not swallow the first new entry.
            let old = std::fs::read(self.kept_out_path()).unwrap_or_default();
            if old.last().is_some_and(|b| *b != b'\n') {
                lines.insert(0, '\n');
            }
            let written = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(self.kept_out_path())
                .and_then(|mut f| f.write_all(lines.as_bytes()));
            if let Err(error) = written {
                // Unrecorded, a kept-out line could be pushed by a later attempt.
                return self.failed(format!("record kept-out lines: {error}"), now);
            }
        }
        match self.push(dir, &head) {
            Ok((pushed, local)) => {
                // `local` is HEAD after any merge: the merged-in lines are the
                // other writer's, already in the backup.
                let _ = git(dir, &["update-ref", SCANNED, &local]);
                Outcome::Pushed { head: pushed }
            }
            Err(error) => self.failed(error, now),
        }
    }

    /// Push `head` (or its kept-out commit); the pushed commit and the local
    /// HEAD it was made from.
    fn push(&mut self, dir: &Path, head: &str) -> Result<(String, String), String> {
        let url = self.url();
        match git(dir, &["remote", "get-url", REMOTE]) {
            Ok(current) if current == url => {}
            Ok(_) => git(dir, &["remote", "set-url", REMOTE, &url]).map(|_| ())?,
            Err(_) => git(dir, &["remote", "add", REMOTE, &url]).map(|_| ())?,
        }
        if self.config.url.is_none() && !self.created {
            if gh(&["repo", "view", &self.config.repo, "--json", "name"]).is_err() {
                let created = gh(&[
                    "repo",
                    "create",
                    &self.config.repo,
                    "--private",
                    "--disable-issues",
                    "--disable-wiki",
                    "--description",
                    "OptChat Chief memory: the text export, pushed after every turn",
                ]);
                if let Err(error) = created
                    && gh(&["repo", "view", &self.config.repo, "--json", "name"]).is_err()
                {
                    return Err(format!(
                        "create backup repository {}: {error}",
                        self.config.repo
                    ));
                }
            }
            self.created = true;
        }
        // gh signs the push in for github.com; never forced. A moved branch is
        // reconciled below and then pushed again from the merged commit.
        let helper = "credential.helper=!gh auth git-credential";
        let mut auth: Vec<&str> = Vec::new();
        if self.config.url.is_none() {
            auth.extend(["-c", "credential.helper=", "-c", helper]);
        }
        let mut head = head.to_owned();
        for _ in 0..=RECONCILE_ATTEMPTS {
            let commit = self.publish(dir, &head)?;
            let refspec = format!("{commit}:refs/heads/main");
            let mut args = auth.clone();
            args.extend(["push", "--quiet", REMOTE, &refspec]);
            match git(dir, &args) {
                Ok(_) => {
                    git(dir, &["update-ref", PUSHED, &commit])?;
                    if commit != head {
                        git(dir, &["update-ref", PUBLISHED, &commit])?;
                    }
                    return Ok((commit, head));
                }
                Err(push_error) => {
                    // After a kept-out push local history is never pushed again:
                    // fetch, take the other writer's lines, publish on top.
                    let reconcile = match git(dir, &["rev-parse", "--verify", "-q", PUBLISHED]) {
                        Ok(_) => reconcile_published(dir, &auth),
                        Err(_) => reconcile_remote(dir),
                    };
                    match reconcile {
                        Ok(()) => {
                            head = git(dir, &["rev-parse", "--verify", "HEAD"])?;
                        }
                        Err(reconcile_error) => {
                            return Err(format!(
                                "backup push refused ({push_error}); reconciling remote memory failed: {reconcile_error}"
                            ));
                        }
                    }
                }
            }
        }
        Err(format!(
            "backup push did not converge after {RECONCILE_ATTEMPTS} remote reconciliations"
        ))
    }

    fn failed(&mut self, error: String, now: Instant) -> Outcome {
        self.retries += 1;
        let until = *self.retry_until.get_or_insert(now + RETRY_WINDOW);
        if self.retries >= MAX_RETRIES || now >= until {
            self.due = None;
            let outcome = Outcome::Blocked {
                error,
                attempts: self.retries,
            };
            if let Outcome::Blocked { error, .. } = &outcome {
                self.last_error = Some(error.clone());
            }
            return outcome;
        }
        let retry = retry_delay(self.retries);
        self.due = Some(now + retry);
        self.last_error = Some(error.clone());
        Outcome::Failed { error, retry }
    }

    /// The status file and the trace event of an outcome.
    fn report(&self, outcome: &Outcome) {
        let at = chrono::Local::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, false);
        let (status, event) = match outcome {
            Outcome::Off => (json!({"state": "off", "at": at}), None),
            Outcome::UpToDate => return,
            Outcome::Pushed { head } => (
                json!({"state": "ok", "head": head, "repo": self.config.repo, "at": at,
                    "kept_out": std::fs::read_to_string(self.kept_out_path())
                        .map_or(0, |t| t.lines().count())}),
                Some(("backup_pushed", json!({"head": head}))),
            ),
            Outcome::Held { what, rule } => {
                let text = format!("(backup held: possible secret in {what})");
                (
                    json!({"state": "held", "text": text, "what": what, "rule": rule, "at": at}),
                    Some(("backup_held", json!({"what": what, "rule": rule}))),
                )
            }
            Outcome::Failed { error, retry } => (
                json!({"state": "retrying", "error": error, "retry_s": retry.as_secs(), "at": at}),
                Some((
                    "backup_failed",
                    json!({"error": error, "retry_s": retry.as_secs()}),
                )),
            ),
            Outcome::Waiting { .. } => return,
            Outcome::Blocked { error, attempts } => {
                let text = format!(
                    "backup push stopped after {attempts} attempts: {error}; inspect the backup repository and retry"
                );
                (
                    json!({
                        "state": "blocked",
                        "text": text,
                        "error": error,
                        "attempts": attempts,
                        "at": at
                    }),
                    Some((
                        "backup_blocked",
                        json!({"error": error, "attempts": attempts}),
                    )),
                )
            }
        };
        let tmp = self.config.status.with_extension("json.tmp");
        if std::fs::write(&tmp, status.to_string()).is_ok() {
            let _ = std::fs::rename(&tmp, &self.config.status);
        }
        if let Some((ev, fields)) = event {
            trace_event(&self.config.traces, ev, fields);
        }
    }
}

/// A new directory only this user can read (0700), unique per call; an
/// existing path is never reused.
fn private_temp() -> Result<PathBuf, String> {
    use std::os::unix::fs::DirBuilderExt;
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    for _ in 0..8 {
        let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let dir =
            std::env::temp_dir().join(format!("optchat-backup-{}-{nanos}-{n}", std::process::id()));
        if std::fs::DirBuilder::new().mode(0o700).create(&dir).is_ok() {
            return Ok(dir);
        }
    }
    Err("could not make a private temp directory".into())
}

/// `git hash-object -w --stdin`, fed from a thread so a full stdout pipe
/// never blocks the write.
fn hash_blob(dir: &Path, data: String) -> Result<String, String> {
    use std::io::Write;
    use std::process::Stdio;
    let mut child = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["hash-object", "-w", "--stdin"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("running git: {e}"))?;
    let mut stdin = child.stdin.take().ok_or("git hash-object: no stdin")?;
    let writer = std::thread::spawn(move || stdin.write_all(data.as_bytes()));
    let out = child
        .wait_with_output()
        .map_err(|e| format!("git hash-object: {e}"))?;
    let wrote = writer
        .join()
        .map_err(|_| "git hash-object: writer panicked")?;
    wrote.map_err(|e| format!("git hash-object: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "git hash-object: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

/// After a kept-out push, a refused push: fetch the backup branch and add
/// the lines it has that the local export files lack, as a local commit.
/// `publish` then appends the local lines onto the fetched files, so neither
/// writer's memory is replaced and nothing is reordered.
fn reconcile_published(dir: &Path, auth: &[&str]) -> Result<(), String> {
    if !git(dir, &["status", "--porcelain", "--", "main", "tree"])?.is_empty() {
        return Err("export lines not committed yet; merging after the next commit".into());
    }
    let mut fetch = auth.to_vec();
    fetch.extend(["fetch", "--quiet", REMOTE, "main"]);
    git(dir, &fetch)?;
    let remote = git(dir, &["rev-parse", "--verify", "-q", PUSHED])?;
    let changed = git(
        dir,
        &[
            "diff",
            "--name-only",
            "--no-renames",
            "HEAD",
            &remote,
            "--",
            "main",
            "tree",
        ],
    )?;
    let mut added = false;
    for path in changed.lines() {
        if git(dir, &["ls-tree", "--name-only", &remote, "--", path])?.is_empty() {
            continue;
        }
        let theirs = git_raw(dir, &["show", &format!("{remote}:{path}")])?;
        let mut ours = if git(dir, &["ls-tree", "--name-only", "HEAD", "--", path])?.is_empty() {
            String::new()
        } else {
            git_raw(dir, &["show", &format!("HEAD:{path}")])?
        };
        if !ours.is_empty() && !ours.ends_with('\n') {
            ours.push('\n');
        }
        let mut seen: std::collections::HashSet<String> = ours.lines().map(str::to_owned).collect();
        let before = ours.len();
        for line in theirs.lines() {
            if seen.insert(line.to_owned()) {
                ours.push_str(line);
                ours.push('\n');
            }
        }
        if ours.len() == before {
            continue;
        }
        let file = dir.join(path);
        if let Some(parent) = file.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("write merged export {path}: {e}"))?;
        }
        std::fs::write(&file, ours).map_err(|e| format!("write merged export {path}: {e}"))?;
        git(dir, &["add", "--", path])?;
        added = true;
    }
    if added {
        git(
            dir,
            &["commit", "-q", "-m", "Merge remote Chief memory backup"],
        )?;
    }
    Ok(())
}

/// gitleaks over `base..HEAD`, when it is on PATH: each finding's file, owner
/// and rule; none when clean or when gitleaks is missing or fails (the
/// built-in scan runs anyway).
fn gitleaks(dir: &Path, base: &str) -> Result<Vec<(String, String, String)>, String> {
    // Unredacted, so each finding's lines can be found below; the report is
    // in a 0700 directory, removed at once, and no secret is ever printed.
    let tmp = private_temp()?;
    let report = tmp.join("report.json");
    let range = if base == EMPTY_TREE {
        "HEAD".to_owned()
    } else {
        format!("{base}..HEAD")
    };
    let out = Command::new("gitleaks")
        .args([
            "detect",
            "--no-banner",
            "--exit-code",
            "3",
            "--report-format",
            "json",
        ])
        .arg("--report-path")
        .arg(&report)
        .arg("--source")
        .arg(dir)
        .arg(format!("--log-opts={range}"))
        .output();
    let Ok(out) = out else {
        let _ = std::fs::remove_dir_all(&tmp);
        return Ok(Vec::new()); // gitleaks is not installed: the built-in scan runs
    };
    let findings: Value = std::fs::read(&report)
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or(Value::Null);
    let _ = std::fs::remove_dir_all(&tmp);
    match out.status.code() {
        Some(0) => return Ok(Vec::new()),
        Some(3) => {}
        // A crash or a config error is no clean result: no push.
        code => return Err(format!("gitleaks exited {code:?}")),
    }
    let Some(all) = findings.as_array().filter(|a| !a.is_empty()) else {
        return Err("gitleaks reported a finding without a report".into());
    };
    // Every line of the finding's file that holds its secret is kept out (the
    // same secret may be in several messages); none found: no push.
    let mut hits = Vec::new();
    for f in all {
        let rule = f["RuleID"].as_str().unwrap_or("gitleaks").to_owned();
        let file = f["File"].as_str().unwrap_or_default().to_owned();
        let at = f["Commit"]
            .as_str()
            .filter(|c| !c.is_empty())
            .unwrap_or("HEAD");
        let secret = f["Secret"]
            .as_str()
            .and_then(|s| s.lines().next())
            .unwrap_or("");
        let text = git_raw(dir, &["show", &format!("{at}:{file}")])?;
        let before = hits.len();
        for line in text
            .lines()
            .filter(|l| !secret.is_empty() && l.contains(secret))
        {
            hits.push((file.clone(), line_owner(line), rule.clone()));
        }
        if hits.len() == before {
            return Err("a gitleaks finding is on no line of its file".into());
        }
    }
    Ok(hits)
}

/// One trace line, `{"ts", "ev", ...}`, in `dir/YYYY-MM-DD.jsonl` (the
/// trace format, mode 0600); a failed write is dropped.
pub fn trace_event(dir: &Path, ev: &str, fields: Value) {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    if optchat_host::db::private_dir(dir).is_err() {
        return;
    }
    let now = chrono::Local::now();
    let mut line = json!({"ts": now.timestamp_millis(), "ev": ev});
    if let (Some(map), Value::Object(extra)) = (line.as_object_mut(), fields) {
        map.extend(extra);
    }
    let mut bytes = line.to_string().into_bytes();
    bytes.push(b'\n');
    let file = dir.join(format!("{}.jsonl", now.format("%Y-%m-%d")));
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .open(file)
    {
        let _ = f.write_all(&bytes);
    }
}
