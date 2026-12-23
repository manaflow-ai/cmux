//! cmux Classic beside cmux NEXT (plans/cmux-next/classic-side-by-side.md). NEXT carries Classic's
//! last release as an app of its own, `Contents/Library/cmux Classic.app`, under its own bundle id
//! (scripts/cmux-next/bundle-classic.sh). Classic keys its data by bundle id, so the first open
//! copies what the Classic that NEXT replaced left under NEXT's id to Classic's new one:
//!
//! - `classic_app.inspect` `{home, bundle}` → `{bundleIdentifier, name, version, build, app,
//!   copied}`, or null when the app carries no Classic it may open.
//! - `classic_app.copy_data` `{home, bundle}` → `{ok, copied, error}`: the files. Blocking.
//! - `classic_app.preferences` `{keys}` → `{copy, set}`: which preferences go along, and the ones
//!   the copy starts with instead.
//! - `classic_app.finish_copy` `{home, bundle, items}` → whether the copy is recorded as done.
//! - `classic_app.stage` `{home, bundle}` → `{ok, app, error}`: Classic's checked copy outside
//!   NEXT's bundle, the one to launch. Blocking.
//!
//! The source is only read. A file already at Classic's new id is never replaced, and nothing is
//! copied again once the copy is recorded: from then on Classic's data is its own.

use super::{OpError, de};
use cmux_process::{Command, Stdio};
use serde::Deserialize;
use serde_json::{Value, json};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

/// Where NEXT carries Classic.
const NESTED: &str = "Contents/Library/cmux Classic.app";
/// Classic's Info.plist key naming the app that carries it; a copy made for another app is refused.
const HOST_KEY: &str = "CMUXClassicHostBundleIdentifier";
/// The record of a finished copy, in Classic's folder.
const RECORD: &str = "copied.json";

/// A NEXT app and the Classic it carries.
#[derive(Debug)]
struct Pair {
    home: PathBuf,
    nested: PathBuf,
    host_id: String,
    id: String,
    name: String,
    version: String,
    build: String,
}

#[derive(Deserialize)]
struct Place {
    home: PathBuf,
    bundle: PathBuf,
}

impl Pair {
    fn read(home: &Path, bundle: &Path) -> Option<Pair> {
        let nested = bundle.join(NESTED);
        let (host, classic) = (info(bundle)?, info(&nested)?);
        let (host_id, id) =
            (string(&host, "CFBundleIdentifier")?, string(&classic, "CFBundleIdentifier")?);
        // Under any other id Classic would take stable's control socket and update itself.
        let isolated = ["com.cmuxterm.app.staging.", "com.cmuxterm.app.debug."];
        let ours = string(&classic, HOST_KEY)? == host_id
            && id != host_id
            && isolated.iter().any(|prefix| id.starts_with(prefix))
            && plain(&id)
            && plain(&host_id);
        ours.then(|| Pair {
            home: home.to_owned(),
            nested,
            name: string(&classic, "CFBundleName").unwrap_or_else(|| "cmux Classic".into()),
            version: string(&classic, "CFBundleShortVersionString").unwrap_or_default(),
            build: string(&classic, "CFBundleVersion").unwrap_or_default(),
            host_id,
            id,
        })
    }

    fn support(&self) -> PathBuf {
        self.home.join("Library/Application Support")
    }

    /// Classic's folder in NEXT's own support folder: the app to launch and the copy's record.
    fn folder(&self) -> PathBuf {
        self.support().join("cmux-next/classic-app").join(&self.id)
    }

    fn app(&self) -> PathBuf {
        self.folder().join(format!("{}.app", self.name.replace('/', "-")))
    }

    fn copied(&self) -> bool {
        self.folder().join(RECORD).is_file()
    }
}

/// A bundle id that is safe in a file name.
fn plain(id: &str) -> bool {
    !id.contains("..") && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
}

fn info(bundle: &Path) -> Option<plist::Dictionary> {
    plist::Value::from_file(bundle.join("Contents/Info.plist")).ok()?.into_dictionary()
}

fn string(info: &plist::Dictionary, key: &str) -> Option<String> {
    info.get(key)?.as_string().map(str::to_owned)
}

/// The files Classic keeps for the bundle id `from`, each with its place for `to`.
fn data_files(support: &Path, from: &str, to: &str) -> io::Result<Vec<(PathBuf, PathBuf)>> {
    let shared = support.join("cmux");
    let mut files = Vec::new();
    for prefix in
        ["session-", "agent-journal-", "closed-item-history-", "notification-feed-history-"]
    {
        let stem = format!("{prefix}{from}");
        for name in names(&shared)? {
            let Some(rest) = name.strip_prefix(&stem) else { continue };
            // `com.cmuxterm.app.nightly`'s files start with `com.cmuxterm.app` too.
            let own = matches!(rest, ".json" | "-previous.json" | "-scrollback")
                || matches!(rest, ".sqlite3" | ".sqlite3-wal" | ".sqlite3-shm");
            if own {
                files.push((shared.join(&name), shared.join(format!("{prefix}{to}{rest}"))));
            }
        }
    }
    let history = shared.join("session-history");
    let stem = format!("session-{from}-");
    for name in names(&history)? {
        if let Some(rest) = name.strip_prefix(&stem) {
            files.push((history.join(&name), history.join(format!("session-{to}-{rest}"))));
        }
    }
    // NEXT keeps folders of its own here (Chromium, launch pictures), so only Classic's go.
    for name in ["config", "config.ghostty", "browser_history.json", "BrowserProfiles"] {
        let source = support.join(from).join(name);
        if source.symlink_metadata().is_ok() {
            files.push((source, support.join(to).join(name)));
        }
    }
    Ok(files)
}

/// The sorted names in `folder`; none when it does not exist.
fn names(folder: &Path) -> io::Result<Vec<String>> {
    let entries = match fs::read_dir(folder) {
        Ok(entries) => entries,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e),
    };
    let mut names = Vec::new();
    for entry in entries {
        names.extend(entry?.file_name().into_string().ok());
    }
    names.sort();
    Ok(names)
}

/// Copies Classic's files to its new id. Each lands whole (a copy beside it, then a rename), so a
/// copy that stopped part way goes on where it was.
fn copy_data(pair: &Pair) -> io::Result<Vec<String>> {
    let mut copied = Vec::new();
    if pair.copied() {
        return Ok(copied);
    }
    for (source, target) in data_files(&pair.support(), &pair.host_id, &pair.id)? {
        if target.symlink_metadata().is_ok() {
            continue;
        }
        let (Some(parent), Some(name)) = (target.parent(), target.file_name()) else { continue };
        fs::create_dir_all(parent)?;
        let name = name.to_string_lossy();
        let partial = parent.join(format!(".{name}.copying"));
        remove(&partial)?;
        if let Err(e) = copy_tree(&source, &partial) {
            let _ = remove(&partial);
            return Err(e);
        }
        fs::rename(&partial, &target)?;
        copied.push(name.into_owned());
    }
    Ok(copied)
}

fn copy_tree(source: &Path, target: &Path) -> io::Result<()> {
    let kind = source.symlink_metadata()?.file_type();
    if kind.is_symlink() {
        // A dotfiles setup links `config`: Classic reads the same file.
        let link = fs::canonicalize(source).or_else(|_| fs::read_link(source))?;
        return std::os::unix::fs::symlink(link, target);
    }
    if kind.is_dir() {
        fs::create_dir(target)?;
        for entry in fs::read_dir(source)? {
            let entry = entry?;
            copy_tree(&entry.path(), &target.join(entry.file_name()))?;
        }
        return fs::set_permissions(target, fs::metadata(source)?.permissions());
    }
    // Sockets and pipes hold no data, and opening a pipe would wait for its writer.
    if kind.is_file() { fs::copy(source, target).map(|_| ()) } else { Ok(()) }
}

fn remove(path: &Path) -> io::Result<()> {
    let gone = match path.symlink_metadata() {
        Ok(meta) if meta.is_dir() => fs::remove_dir_all(path),
        Ok(_) => fs::remove_file(path),
        Err(e) => Err(e),
    };
    gone.or_else(|e| if e.kind() == io::ErrorKind::NotFound { Ok(()) } else { Err(e) })
}

/// Which of the shared preferences `keys` are Classic's. NEXT wrote its own into the same domain
/// (both apps had one bundle id), and a few of Classic's name this Mac or this install.
fn preferences(keys: &[String]) -> Value {
    const OTHERS: &[&str] = &[
        "cmux.next.",
        "cmuxNext",
        // Sparkle: NEXT updates, Classic does not.
        "SU",
        "posthog.",
        // The Mac's identity for iPhones; NEXT answers to it.
        "mobileHost.",
        "mobile.iOSPairingHost.",
    ];
    let copy: Vec<&String> =
        keys.iter().filter(|key| !OTHERS.iter().any(|other| key.starts_with(other))).collect();
    json!({
        "copy": copy,
        "set": {
            // NEXT brought the same agent chats over: one resumed in both apps has two writers.
            "terminal.autoResumeAgentSessions": false,
            // One shortcut cannot show both apps.
            "systemWideHotkey.enabled": false,
        },
    })
}

fn finish_copy(pair: &Pair, items: &[String]) -> io::Result<()> {
    let folder = pair.folder();
    fs::create_dir_all(&folder)?;
    let written = folder.join(format!(".{RECORD}"));
    let record = json!({ "from": pair.host_id, "to": pair.id, "items": items });
    fs::write(&written, record.to_string())?;
    fs::rename(&written, folder.join(RECORD))
}

/// Classic's copy to launch. It runs from outside NEXT's bundle: an update replaces the bundle, and
/// a Classic running from inside it would lose its files. Made again when NEXT carries other
/// bytes; the caller never stages while Classic runs.
fn stage(pair: &Pair, tools: &Tools) -> Result<PathBuf, String> {
    let app = pair.app();
    if app.symlink_metadata().is_ok_and(|meta| meta.is_dir()) && same_code(&pair.nested, &app) {
        return Ok(app);
    }
    let folder = pair.folder();
    let partial = folder.join(".staging.app");
    let said = |e: io::Error| e.to_string();
    fs::create_dir_all(&folder).map_err(said)?;
    remove(&partial).map_err(said)?;
    let made = (tools.copy)(&pair.nested, &partial)
        .and_then(|()| (tools.check)(&partial, &pair.nested))
        .and_then(|()| {
            remove(&app).map_err(said)?;
            fs::rename(&partial, &app).map_err(said)
        });
    if made.is_err() {
        let _ = remove(&partial);
    }
    made.map(|()| app)
}

/// Whether two bundles hold the same sealed code: the seal lists every resource's digest, and the
/// executable's signature covers the seal.
fn same_code(a: &Path, b: &Path) -> bool {
    let executable = info(a).and_then(|info| string(&info, "CFBundleExecutable"));
    let Some(executable) = executable else { return false };
    let main = format!("Contents/MacOS/{executable}");
    ["Contents/Info.plist", "Contents/_CodeSignature/CodeResources", &main].iter().all(
        |part| matches!((fs::read(a.join(part)), fs::read(b.join(part))), (Ok(a), Ok(b)) if a == b),
    )
}

/// The macOS tools staging runs; tests pass their own.
struct Tools {
    copy: fn(&Path, &Path) -> Result<(), String>,
    /// `(copy, source)`: whether the copy is validly signed as its source is.
    check: fn(&Path, &Path) -> Result<(), String>,
}

const SYSTEM: Tools = Tools { copy: ditto, check: same_signature };

/// An APFS clone where the volume allows, without quarantine: NEXT itself was already let in.
fn ditto(source: &Path, copy: &Path) -> Result<(), String> {
    run("/usr/bin/ditto", |c| c.args(["--clone", "--noqtn"]).arg(source).arg(copy)).map(|_| ())
}

fn same_signature(copy: &Path, source: &Path) -> Result<(), String> {
    let said = run("/usr/bin/codesign", |c| c.args(["-d", "-r-"]).arg(source))?;
    let requirement = said
        .lines()
        .find_map(|line| line.trim_start_matches("# ").strip_prefix("designated => "))
        .ok_or("cmux Classic has no signature")?;
    run("/usr/bin/codesign", |c| {
        c.args(["--verify", "--deep", "--strict"]).arg(format!("-R={requirement}")).arg(copy)
    })
    .map(|_| ())
}

fn run(tool: &str, set: impl FnOnce(&mut Command) -> &mut Command) -> Result<String, String> {
    let mut command = Command::new(tool);
    let output =
        set(&mut command).stdin(Stdio::null()).output().map_err(|e| format!("{tool}: {e}"))?;
    let said = [output.stdout, output.stderr].concat();
    let said = String::from_utf8_lossy(&said).trim().to_owned();
    if output.status.success() { Ok(said) } else { Err(format!("{tool}: {said}")) }
}

pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    #[derive(Deserialize)]
    struct Keys {
        keys: Vec<String>,
    }
    #[derive(Deserialize)]
    struct Items {
        items: Vec<String>,
    }
    let pair = || {
        let Place { home, bundle } = de(request)?;
        Pair::read(&home, &bundle).ok_or_else(|| OpError::Invalid("no cmux Classic here".into()))
    };
    match op {
        "classic_app.inspect" => {
            let Place { home, bundle } = de(request)?;
            Ok(json!(Pair::read(&home, &bundle).map(|pair| json!({
                "bundleIdentifier": pair.id,
                "name": pair.name,
                "version": pair.version,
                "build": pair.build,
                "app": pair.app(),
                "copied": pair.copied(),
            }))))
        }
        "classic_app.copy_data" => Ok(match copy_data(&pair()?) {
            Ok(copied) => json!({ "ok": true, "copied": copied }),
            Err(e) => json!({ "ok": false, "error": e.to_string() }),
        }),
        "classic_app.preferences" => {
            let Keys { keys } = de(request)?;
            Ok(preferences(&keys))
        }
        "classic_app.finish_copy" => {
            let Items { items } = de(request)?;
            Ok(json!(finish_copy(&pair()?, &items).is_ok()))
        }
        "classic_app.stage" => Ok(match stage(&pair()?, &SYSTEM) {
            Ok(app) => json!({ "ok": true, "app": app }),
            Err(error) => json!({ "ok": false, "error": error }),
        }),
        _ => Err(OpError::Unknown),
    }
}

#[cfg(test)]
#[path = "classic_app_tests.rs"]
mod tests;
