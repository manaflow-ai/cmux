//! The machine's folder, as the engine sees it, and the Cloud machine's way of being one.

use std::collections::HashMap;
use std::future::Future;
use std::path::Path;
use std::sync::Mutex;
use std::time::Duration;

use anyhow::{Context as _, Result, anyhow, bail};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use cmux_cloud_api::auto_sessions::OwnerSignIn;
use cmux_cloud_api::machine_io::{Op, Request, RouteChoice, now_ms, perform};
use cmux_sync::two_way::Tree;
use serde_json::Value;

use super::local::keep_path;
use super::{MAX_FILE_BYTES, MAX_FILES, file_key};

/// What the machine's folder holds.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Listing {
    pub tree: Tree,
    /// Changes when something in the folder does; [`Remote::wait`] ends when it differs.
    pub sig: String,
    /// The folder is not there yet (the machine has not taken the chat's folder in).
    pub missing: bool,
    /// The folder is a checkout.
    pub git: bool,
}

/// One change to make on the machine.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Put {
    Write { path: String, bytes: Vec<u8>, executable: bool, expected: Option<String> },
    Delete { path: String, expected: Option<String> },
}

impl Put {
    pub fn path(&self) -> &str {
        match self {
            Put::Write { path, .. } | Put::Delete { path, .. } => path,
        }
    }
    pub fn expected_key(&self) -> Option<&str> {
        match self {
            Put::Write { expected, .. } | Put::Delete { expected, .. } => expected.as_deref(),
        }
    }
    /// Makes a file where the round saw none (a conflict's kept-aside copy is one): these go
    /// first, and nothing is written over or deleted in a batch where one of them failed.
    pub fn creates(&self) -> bool {
        matches!(self, Put::Write { expected: None, .. })
    }
}

pub(crate) trait Remote: Send + Sync + 'static {
    fn list(&self) -> impl Future<Output = Result<Listing>> + Send;
    fn read(
        &self,
        paths: &[String],
    ) -> impl Future<Output = Result<HashMap<String, Vec<u8>>>> + Send;
    /// Makes the changes whose file is still what the round saw (`Put::expected`); returns the
    /// paths it left alone because it was not (written meanwhile) or a step failed.
    fn apply(&self, ops: &[Put]) -> impl Future<Output = Result<Vec<String>>> + Send;
    /// Ends when the folder's signature is no longer `sig`, or after about `secs`. True: changed.
    fn wait(&self, sig: &str, secs: u64) -> impl Future<Output = Result<bool>> + Send;
}

/// Single-quotes `text` for a shell.
pub(crate) fn shq(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''"))
}

/// The shell prelude: go to the chat's folder on the machine. `$HOME/Projects/auto/<id>` is where
/// a Cloud machine puts a chat's folder (`machine::chats_root`).
fn prelude(chat: &str) -> String {
    format!(
        "R=\"$HOME/Projects/auto/\"{}; cd \"$R\" 2>/dev/null || {{ echo '@@nodir'; exit 0; }}; ",
        shq(chat)
    )
}

/// A signature of the folder that changes when a file's name, size or time does.
const SIG: &str = "find . \\( -name .git -o -name node_modules -o -name target \\) -prune -o -type f -printf '%P %s %T@\\n' 2>/dev/null | sort | md5sum | cut -d' ' -f1";

/// Lists the folder: a stat line for every file, and the hash of each whose time is at or after
/// `ts` (a file that changed since the last list).
pub(crate) fn list_script(chat: &str, ts: &str) -> String {
    format!(
        "{pre}set -o pipefail; echo \"@@t $(date +%s.%N)\"; [ -e .git ] && echo '@@git'; echo \"@@sig $({SIG})\"; \
         T=$(mktemp); trap 'rm -f \"$T\"' EXIT; \
         if [ -e .git ]; then git --no-optional-locks ls-files -z --cached --others --exclude-standard; \
         else find . \\( -name .git -o -name node_modules \\) -prune -o -type f -print0 | sed -z 's|^\\./||'; fi \
         | xargs -0 -r stat -c '%f %s %.9Y %n' 2>/dev/null > \"$T\"; \
         echo '@@stat'; cat \"$T\"; echo '@@hash'; \
         awk -v ts={ts} '$3+0>=ts+0 {{ sub(/^[^ ]+ [^ ]+ [^ ]+ /, \"\"); print }}' \"$T\" | tr '\\n' '\\0' | xargs -0 -r sha256sum 2>/dev/null; \
         echo '@@ok'",
        pre = prelude(chat)
    )
}

/// Hashes the named files.
pub(crate) fn hash_script(chat: &str, paths: &[&str]) -> String {
    let list: Vec<String> = paths.iter().map(|p| shq(p)).collect();
    format!(
        "{}echo '@@hash'; sha256sum -- {} 2>/dev/null; echo '@@ok'",
        prelude(chat),
        list.join(" ")
    )
}

/// Prints each file as `path<TAB>base64`.
pub(crate) fn read_script(chat: &str, paths: &[String]) -> String {
    let list: Vec<String> = paths.iter().map(|p| shq(p)).collect();
    format!(
        "{}for p in {}; do printf '%s\\t' \"$p\"; base64 -w0 -- \"$p\"; echo; done; echo '@@ok'",
        prelude(chat),
        list.join(" ")
    )
}

/// Writes and deletes. A file is written beside its place and moved over it, and only when the
/// file there is still the one the round saw (its key: sha-256, `x` when executable; `none` when
/// there was no file). A path left alone is printed as `@@skip PATH`. After a creation fails,
/// nothing is written over or deleted.
pub(crate) fn apply_script(chat: &str, ops: &[Put]) -> String {
    let mut out = prelude(chat);
    out.push_str(
        "F=; k() { if [ -f \"$1\" ] && [ ! -L \"$1\" ]; then s=$(sha256sum -- \"$1\" | cut -c1-64) || s=gone; \
         [ -x \"$1\" ] && s=\"${s}x\"; printf %s \"$s\"; elif [ -e \"$1\" ] || [ -L \"$1\" ]; then printf other; \
         else printf none; fi; }; ",
    );
    for (n, op) in ops.iter().enumerate() {
        let p = shq(op.path());
        let expected = shq(op.expected_key().unwrap_or("none"));
        let gate = if op.creates() { String::new() } else { "[ -z \"$F\" ] && ".to_owned() };
        let fail = if op.creates() { "F=1; " } else { "" };
        match op {
            Put::Write { path, bytes, executable, .. } => {
                let mode = if *executable { "755" } else { "644" };
                let dir = path.rsplit_once('/').map(|(d, _)| d);
                let tmp = match dir {
                    Some(d) => format!("{d}/.cmux-sync-{n}.tmp"),
                    None => format!(".cmux-sync-{n}.tmp"),
                };
                let mkdir = dir.map(|d| format!("mkdir -p -- {} && ", shq(d))).unwrap_or_default();
                out.push_str(&format!(
                    "if {gate}[ \"$(k {p})\" = {expected} ] && {mkdir}printf %s {data} | base64 -d > {t} && chmod {mode} {t} \
                     && [ \"$(k {p})\" = {expected} ] && mv -f -- {t} {p}; then :; else rm -f -- {t} 2>/dev/null; {fail}printf '@@skip %s\\n' {p}; fi; ",
                    data = shq(&BASE64.encode(bytes)),
                    t = shq(&tmp),
                ));
            }
            Put::Delete { .. } => {
                out.push_str(&format!(
                    "if {gate}[ \"$(k {p})\" = {expected} ] && rm -f -- {p}; then :; else printf '@@skip %s\\n' {p}; fi; "
                ));
            }
        }
    }
    out.push_str("echo '@@ok'");
    out
}

/// The paths an apply left alone.
pub(crate) fn parse_skips(stdout: &str) -> Vec<String> {
    stdout.lines().filter_map(|l| l.strip_prefix("@@skip ")).map(str::to_owned).collect()
}

/// Ends with the signature changed, or after `secs`. `inotifywait` wakes it at once; without it
/// the folder is looked at every 0.3 s.
pub(crate) fn wait_script(chat: &str, sig: &str, secs: u64) -> String {
    format!(
        "{pre}S={sig}; F=$(mktemp); IP=; trap '[ -n \"$IP\" ] && kill $IP 2>/dev/null; rm -f \"$F\"' EXIT; \
         if command -v inotifywait >/dev/null 2>&1; then \
         inotifywait -m -q -r -e modify,create,delete,move,attrib --exclude '(^|/)(\\.git|node_modules|target)(/|$)' . >\"$F\" 2>/dev/null & IP=$!; fi; \
         END=$(( $(date +%s) + {secs} )); \
         while :; do : > \"$F\"; C=$({SIG}); \
         if [ \"$C\" != \"$S\" ]; then echo '@@changed'; exit 0; fi; \
         [ $(date +%s) -ge $END ] && {{ echo '@@idle'; exit 0; }}; \
         if [ -n \"$IP\" ]; then i=0; while [ $i -lt 60 ] && [ ! -s \"$F\" ]; do sleep 0.05; i=$((i+1)); done; \
         else sleep 0.3; fi; done",
        pre = prelude(chat),
        sig = shq(sig),
    )
}

/// What a listing script answered, before any file is hashed that was not.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Parsed {
    pub t: Option<f64>,
    pub sig: String,
    pub git: bool,
    pub missing: bool,
    pub ok: bool,
    /// `(mode, size, mtime text, path)` of every file.
    pub stats: Vec<(u32, u64, String, String)>,
    pub hashes: HashMap<String, String>,
}

pub(crate) fn parse_list(stdout: &str) -> Parsed {
    let mut p = Parsed::default();
    let mut section = "";
    for line in stdout.lines() {
        if let Some(rest) = line.strip_prefix("@@") {
            let (tag, value) = rest.split_once(' ').unwrap_or((rest, ""));
            match tag {
                "nodir" => p.missing = true,
                "t" => p.t = value.trim().parse().ok(),
                "sig" => p.sig = value.trim().to_owned(),
                "git" => p.git = true,
                "stat" | "hash" => section = if tag == "stat" { "stat" } else { "hash" },
                "ok" => p.ok = true,
                _ => {}
            }
            continue;
        }
        match section {
            "stat" => {
                let mut f = line.splitn(4, ' ');
                let (Some(mode), Some(size), Some(mtime), Some(path)) =
                    (f.next(), f.next(), f.next(), f.next())
                else {
                    continue;
                };
                let (Ok(mode), Ok(size)) = (u32::from_str_radix(mode, 16), size.parse()) else {
                    continue;
                };
                p.stats.push((mode, size, mtime.to_owned(), path.to_owned()));
            }
            "hash" => {
                // `sha256sum` writes a name with a backslash or a newline escaped: those stay out.
                if line.starts_with('\\') {
                    continue;
                }
                if let Some((sha, path)) = line.split_once("  ")
                    && sha.len() == 64
                {
                    p.hashes.insert(path.to_owned(), sha.to_owned());
                }
            }
            _ => {}
        }
    }
    p
}

pub(crate) fn parse_read(stdout: &str) -> Result<HashMap<String, Vec<u8>>> {
    let mut out = HashMap::new();
    for line in stdout.lines() {
        if let Some((path, data)) = line.split_once('\t') {
            let bytes =
                BASE64.decode(data.trim()).context("a file came back that is not base64")?;
            out.insert(path.to_owned(), bytes);
        }
    }
    Ok(out)
}

/// What the last list learned of each file, so only files that changed are hashed again.
#[derive(Default)]
struct Known {
    t: Option<f64>,
    files: HashMap<String, (u64, String, String)>,
}

/// The chat's folder on a Cloud machine, reached as the owner.
pub(crate) struct MachineRemote<S> {
    sign_in: std::sync::Arc<S>,
    machine: String,
    chat: String,
    http: reqwest::Client,
    known: Mutex<Known>,
    /// The laptop's folder is a checkout: the machine's must be one too before it is listed.
    pub local_git: bool,
    /// The folder is no checkout, so its ignore rules apply on this side too.
    pub plain: bool,
    root: std::path::PathBuf,
}

const SLACK: f64 = 2.0;
/// A read or an apply carries about this much at a time.
const BATCH_BYTES: u64 = 3 << 20;

impl<S: OwnerSignIn + 'static> MachineRemote<S> {
    pub fn new(
        sign_in: std::sync::Arc<S>,
        machine: &str,
        chat: &str,
        root: &Path,
        local_git: bool,
    ) -> Result<Self> {
        let http = cmux_cloud_api::machine_io::http_client().map_err(|e| anyhow!(e))?;
        Ok(MachineRemote {
            sign_in,
            machine: machine.to_owned(),
            chat: chat.to_owned(),
            http,
            known: Mutex::new(Known::default()),
            local_git,
            plain: !local_git,
            root: root.to_owned(),
        })
    }

    /// One exec on the machine: its stdout when it exits 0.
    async fn exec(&self, command: String, timeout: Duration) -> Result<String> {
        for attempt in 0..2 {
            let signed = self.sign_in.sign_in().await.map_err(|e| anyhow!(e))?;
            let request = Request {
                api: signed.api.clone(),
                credential: signed.credential.clone(),
                team: signed.team.clone(),
                machine: self.machine.clone(),
                op: Op::Exec,
                path: None,
                data_base64: None,
                mode: None,
                command: Some(command.clone()),
                timeout_ms: Some(timeout.as_millis() as u64),
                cache_dir: None,
                route: RouteChoice::Auto,
                app_version: None,
                local_only: false,
                max_bytes: None,
                answer_within_ms: None,
            };
            let (_, answer) = perform(&self.http, &request, now_ms).await;
            if answer.status == 401 && attempt == 0 {
                self.sign_in.refused(&signed.credential);
                continue;
            }
            if !(200..300).contains(&answer.status) {
                let code: String = answer
                    .body
                    .pointer("/error/code")
                    .and_then(Value::as_str)
                    .unwrap_or("no answer")
                    .chars()
                    .filter(|c| c.is_ascii_alphanumeric() || "._-".contains(*c))
                    .take(80)
                    .collect();
                bail!("the machine did not run it (HTTP {}: {code})", answer.status);
            }
            let exit = answer.body.get("exitCode").and_then(Value::as_i64).unwrap_or(-1);
            let stdout = answer.body.get("stdout").and_then(Value::as_str).unwrap_or_default();
            if exit != 0 {
                let err = answer.body.get("stderr").and_then(Value::as_str).unwrap_or_default();
                let tail: String =
                    err.chars().rev().take(200).collect::<Vec<_>>().into_iter().rev().collect();
                bail!("the machine's step exited {exit}: {tail}");
            }
            return Ok(stdout.to_owned());
        }
        bail!("the machine refused the sign-in")
    }
}

impl<S: OwnerSignIn + 'static> Remote for MachineRemote<S> {
    async fn list(&self) -> Result<Listing> {
        let ts = {
            let known = self.known.lock().unwrap_or_else(|e| e.into_inner());
            known.t.map_or(0.0, |t| (t - SLACK).max(0.0))
        };
        let out = self
            .exec(list_script(&self.chat, &format!("{ts:.3}")), Duration::from_secs(60))
            .await?;
        let p = parse_list(&out);
        if p.missing {
            return Ok(Listing { missing: true, ..Listing::default() });
        }
        if !p.ok {
            bail!("the machine's listing did not finish");
        }
        if p.stats.len() > MAX_FILES {
            bail!("more than {MAX_FILES} files");
        }
        let mut files: HashMap<String, (u64, String, String)> = HashMap::new();
        let mut need: Vec<String> = Vec::new();
        let mut entries: Vec<(String, bool, u64, String)> = Vec::new();
        {
            let known = self.known.lock().unwrap_or_else(|e| e.into_inner());
            for (mode, size, mtime, path) in &p.stats {
                if mode & 0xF000 != 0x8000 || *size > MAX_FILE_BYTES {
                    continue;
                }
                if !keep_path(&self.root, path, self.plain && !p.git) {
                    continue;
                }
                let exec = mode & 0o100 != 0;
                let sha = p.hashes.get(path).cloned().or_else(|| {
                    known
                        .files
                        .get(path)
                        .filter(|(s, m, _)| s == size && m == mtime)
                        .map(|(_, _, sha)| sha.clone())
                });
                match sha {
                    Some(sha) => {
                        files.insert(path.clone(), (*size, mtime.clone(), sha.clone()));
                        entries.push((path.clone(), exec, *size, sha));
                    }
                    None => {
                        need.push(path.clone());
                        entries.push((path.clone(), exec, *size, String::new()));
                        files.insert(path.clone(), (*size, mtime.clone(), String::new()));
                    }
                }
            }
        }
        if !need.is_empty() {
            for chunk in need.chunks(400) {
                let refs: Vec<&str> = chunk.iter().map(String::as_str).collect();
                let out =
                    self.exec(hash_script(&self.chat, &refs), Duration::from_secs(60)).await?;
                let hashed = parse_list(&out);
                for path in chunk {
                    if let Some(sha) = hashed.hashes.get(path) {
                        if let Some(f) = files.get_mut(path) {
                            f.2 = sha.clone();
                        }
                        for e in entries.iter_mut().filter(|e| &e.0 == path) {
                            e.3 = sha.clone();
                        }
                    }
                }
            }
        }
        let mut tree = Tree::new();
        for (path, exec, _, sha) in entries {
            // A file that could not be hashed (it went away between the two) is left out.
            if sha.is_empty() {
                files.remove(&path);
                continue;
            }
            tree.insert(path, file_key(&sha, exec));
        }
        {
            let mut known = self.known.lock().unwrap_or_else(|e| e.into_inner());
            known.t = p.t;
            known.files = files;
        }
        Ok(Listing { tree, sig: p.sig, missing: false, git: p.git })
    }

    async fn read(&self, paths: &[String]) -> Result<HashMap<String, Vec<u8>>> {
        let mut out = HashMap::new();
        let mut batch: Vec<String> = Vec::new();
        let mut bytes = 0u64;
        let sizes: HashMap<String, u64> = {
            let known = self.known.lock().unwrap_or_else(|e| e.into_inner());
            paths.iter().map(|p| (p.clone(), known.files.get(p).map_or(0, |f| f.0))).collect()
        };
        let mut flush = |batch: &mut Vec<String>| -> Option<String> {
            if batch.is_empty() {
                return None;
            }
            Some(read_script(&self.chat, &std::mem::take(batch)))
        };
        let mut scripts = Vec::new();
        for path in paths {
            let size = sizes.get(path).copied().unwrap_or(0);
            if !batch.is_empty() && bytes + size > BATCH_BYTES {
                scripts.extend(flush(&mut batch));
                bytes = 0;
            }
            bytes += size;
            batch.push(path.clone());
        }
        scripts.extend(flush(&mut batch));
        for script in scripts {
            let stdout = self.exec(script, Duration::from_secs(120)).await?;
            if !stdout.contains("@@ok") {
                bail!("the machine's read did not finish");
            }
            out.extend(parse_read(&stdout)?);
        }
        Ok(out)
    }

    async fn apply(&self, ops: &[Put]) -> Result<Vec<String>> {
        let mut batch: Vec<Put> = Vec::new();
        let mut bytes = 0u64;
        let mut batches: Vec<Vec<Put>> = Vec::new();
        for op in ops {
            let size = match op {
                Put::Write { bytes, .. } => bytes.len() as u64,
                Put::Delete { .. } => 0,
            };
            if !batch.is_empty() && bytes + size > BATCH_BYTES {
                batches.push(std::mem::take(&mut batch));
                bytes = 0;
            }
            bytes += size;
            batch.push(op.clone());
        }
        if !batch.is_empty() {
            batches.push(batch);
        }
        let mut skipped: Vec<String> = Vec::new();
        let mut created_failed = false;
        for batch in batches {
            // A creation left undone in an earlier batch holds back every overwrite and delete.
            let (send, hold): (Vec<Put>, Vec<Put>) =
                batch.into_iter().partition(|op| op.creates() || !created_failed);
            skipped.extend(hold.iter().map(|op| op.path().to_owned()));
            if send.is_empty() {
                continue;
            }
            let out = self.exec(apply_script(&self.chat, &send), Duration::from_secs(120)).await?;
            if !out.contains("@@ok") {
                bail!("the machine's write did not finish");
            }
            let left = parse_skips(&out);
            created_failed |=
                send.iter().any(|op| op.creates() && left.iter().any(|p| p == op.path()));
            skipped.extend(left);
        }
        Ok(skipped)
    }

    async fn wait(&self, sig: &str, secs: u64) -> Result<bool> {
        let out =
            self.exec(wait_script(&self.chat, sig, secs), Duration::from_secs(secs + 30)).await?;
        Ok(out.contains("@@changed"))
    }
}
