//! Partial vs full sync (RFD 0007 / 0065): for one tree and one modelled link, how long until the
//! working set is local ("working possible") against how long a full bulk copy takes, and where the
//! full copy stops on the default cache cap. Everything runs in one process, no FUSE: a stand-in
//! Mac (`Folder` source) behind a delay/bandwidth proxy (the one of `slice_bench link`), and an
//! `Overlay` on the machine side.
//!
//!     sync_bench TREE --rtt-ms N --mbps M [--runs 5] [--arms working,full,fullcap]
//!                [--exclude-regen] [--max-secs S] [--state-root DIR] [--label L] [--hot-files 64]
//!
//! Prints one JSON line per run and arm (also appended to `$OUT` when set). Arms:
//!   working  mount (connect, manifest, decode, open) + `warm` of the hot set the Mac picks
//!            (instruction files, READMEs, package manifests, git-changed, newest; 64 files / 8 MiB as
//!            `project_hot.rs`, the machine caps 256 / 32 MiB as `projection.warm`).
//!   full     mount + `bulk_copy` as shipped: into the content store, up to the disk's free room less
//!            the floor and reserve; stopped at --max-secs (then `complete:false` and `projected_s`
//!            extrapolates from the bytes moved).
//!   fullcap  mount + `bulk_copy` without the disk (`to_disk: false`) on the default cache cap
//!            (512 MiB, 75% fill): the old stop.

use std::collections::HashSet;
use std::io::{Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::os::unix::fs::{FileExt as _, MetadataExt as _};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, mpsc};
use std::time::{Duration, Instant};

use cmux_projection::link::{Link, Source, answer_asks};
use cmux_projection::manifest::{Item, Kind, Manifest};
use cmux_projection::overlay::Overlay;
use cmux_projection::overlay::bulk::BulkOptions;
use cmux_projection::wire::{self, Part};

const REGEN: [&str; 5] = ["node_modules", "target", ".build", "DerivedData", ".next"];
const MANIFESTS: [&str; 10] = [
    "package.json",
    "Cargo.toml",
    "Package.swift",
    "pyproject.toml",
    "go.mod",
    "Gemfile",
    "bun.lock",
    "tsconfig.json",
    "Makefile",
    "build.zig",
];
const INSTRUCTIONS: [&str; 5] = ["AGENTS.md", "CLAUDE.md", "README.md", ".claude", ".codex"];

fn mtime_ns(meta: &std::fs::Metadata) -> i64 {
    meta.mtime().saturating_mul(1_000_000_000).saturating_add(meta.mtime_nsec())
}

struct Served {
    path: PathBuf,
    size: u64,
    mtime_ns: i64,
}

struct Folder(Vec<Option<Served>>);

impl Source for Folder {
    fn read(&self, entry: u32, offset: u64, len: u32) -> Part {
        let Some(Some(served)) = self.0.get(entry as usize) else {
            return Part::status(wire::REFUSED);
        };
        let Ok(file) = std::fs::File::open(&served.path) else {
            return Part::status(wire::FAILED);
        };
        let Ok(meta) = file.metadata() else { return Part::status(wire::FAILED) };
        if meta.len() != served.size || mtime_ns(&meta) != served.mtime_ns {
            return Part::status(wire::CHANGED);
        }
        let want = u64::from(len).min(served.size.saturating_sub(offset));
        let mut bytes = vec![0u8; usize::try_from(want).unwrap_or(0)];
        match file.read_exact_at(&mut bytes, offset) {
            Ok(()) => Part::ok(bytes),
            Err(_) => Part::status(wire::FAILED),
        }
    }

    fn whole(&self, entry: u32) -> Part {
        let size =
            self.0.get(entry as usize).and_then(Option::as_ref).map_or(0, |served| served.size);
        match u32::try_from(size) {
            Ok(len) if len <= wire::MAX_READ => self.read(entry, 0, len),
            _ => Part::status(wire::FAILED),
        }
    }
}

fn walk(
    root: &Path,
    at: &Path,
    exclude: bool,
    items: &mut Vec<Item>,
    paths: &mut Vec<(String, PathBuf)>,
) {
    let Ok(read) = std::fs::read_dir(at) else { return };
    for entry in read.flatten() {
        let path = entry.path();
        let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
        let Ok(relative) = path.strip_prefix(root) else { continue };
        let Some(relative) = relative.to_str().map(str::to_owned) else { continue };
        if exclude && meta.is_dir() && REGEN.contains(&entry.file_name().to_string_lossy().as_ref())
        {
            continue;
        }
        let kind = if meta.is_dir() {
            Kind::Dir
        } else if meta.file_type().is_symlink() {
            Kind::Link
        } else if meta.is_file() {
            Kind::File
        } else {
            continue;
        };
        let link = (kind == Kind::Link).then(|| {
            std::fs::read_link(&path).map(|target| target.display().to_string()).unwrap_or_default()
        });
        items.push(Item {
            path: relative.clone(),
            kind,
            mode: meta.mode() & 0o7777,
            size: meta.len(),
            mtime_ns: mtime_ns(&meta),
            link,
        });
        match kind {
            Kind::Dir => walk(root, &path, exclude, items, paths),
            Kind::File => paths.push((relative, path)),
            Kind::Link => {}
        }
    }
}

// --- the modelled link (as slice_bench link) -----------------------------------------------------

struct Model {
    delay: Duration,
    rate: Option<f64>,
}

#[derive(Default)]
struct Counts {
    up: AtomicU64,
    down: AtomicU64,
    writes_up: AtomicU64,
}

fn relay(
    mut from: TcpStream,
    mut to: TcpStream,
    model: &Model,
    count: &AtomicU64,
    writes: Option<&AtomicU64>,
) {
    let (send, receive) = mpsc::sync_channel::<(Instant, Vec<u8>)>(1024);
    let writer = std::thread::spawn(move || {
        for (release, bytes) in receive {
            let now = Instant::now();
            if release > now {
                std::thread::sleep(release - now);
            }
            if to.write_all(&bytes).is_err() {
                break;
            }
        }
        let _ = to.shutdown(Shutdown::Write);
    });
    let chunk =
        model.rate.map_or(64 * 1024, |rate| ((rate * 0.005) as usize).clamp(1500, 64 * 1024));
    let mut buffer = vec![0u8; chunk];
    let mut sent_by = Instant::now();
    loop {
        let read = match from.read(&mut buffer) {
            Ok(0) | Err(_) => break,
            Ok(read) => read,
        };
        count.fetch_add(read as u64, Ordering::Relaxed);
        if let Some(writes) = writes {
            writes.fetch_add(1, Ordering::Relaxed);
        }
        let now = Instant::now();
        let leaves = match model.rate {
            Some(rate) => {
                sent_by = sent_by.max(now) + Duration::from_secs_f64(read as f64 / rate);
                sent_by
            }
            None => now,
        };
        if send.send((leaves + model.delay, buffer[..read].to_vec())).is_err() {
            break;
        }
        let now = Instant::now();
        if leaves > now {
            std::thread::sleep(leaves - now);
        }
    }
    drop(send);
    let _ = writer.join();
    let _ = from.shutdown(Shutdown::Read);
}

/// Starts the origin and the link for one run; returns the link's address and counters.
fn start_world(
    folder: Arc<Folder>,
    encoded: Arc<Vec<u8>>,
    model: Arc<Model>,
) -> anyhow::Result<(String, Arc<Counts>)> {
    let origin = TcpListener::bind("127.0.0.1:0")?;
    let origin_addr = origin.local_addr()?;
    std::thread::spawn(move || {
        for stream in origin.incoming() {
            let Ok(mut stream) = stream else { continue };
            let (folder, encoded) = (folder.clone(), encoded.clone());
            std::thread::spawn(move || {
                let _ = stream.set_nodelay(true);
                let sent = stream
                    .write_all(&(encoded.len() as u64).to_le_bytes())
                    .and_then(|()| stream.write_all(&encoded));
                if sent.is_err() {
                    return;
                }
                let Ok(reader) = stream.try_clone() else { return };
                let _ = answer_asks(reader, stream, folder.as_ref());
            });
        }
    });
    let front = TcpListener::bind("127.0.0.1:0")?;
    let front_addr = front.local_addr()?.to_string();
    let counts = Arc::new(Counts::default());
    let shared = counts.clone();
    std::thread::spawn(move || {
        for client in front.incoming() {
            let Ok(client) = client else { continue };
            let Ok(server) = TcpStream::connect(origin_addr) else { continue };
            let _ = client.set_nodelay(true);
            let _ = server.set_nodelay(true);
            let (Ok(client_read), Ok(server_read)) = (client.try_clone(), server.try_clone())
            else {
                continue;
            };
            let (up, down) = (shared.clone(), shared.clone());
            let (up_model, down_model) = (model.clone(), model.clone());
            std::thread::spawn(move || {
                relay(client_read, server, &up_model, &up.up, Some(&up.writes_up));
            });
            std::thread::spawn(move || relay(server_read, client, &down_model, &down.down, None));
        }
    });
    Ok((front_addr, counts))
}

// --- the hot set the Mac picks -------------------------------------------------------------------

/// Paths (relative) of the hot set, in order: instruction files and package manifests at the folder's
/// top and one folder down (the repos of a Projects folder), the git-changed files of every repo
/// (newest first), then the newest files; at most `max_files` files and 8 MiB.
fn pick(root: &Path, manifest: &Manifest, max_files: usize) -> Vec<String> {
    const MAX_BYTES: u64 = 8 * 1024 * 1024;
    let mut picked: Vec<String> = Vec::new();
    let mut seen: HashSet<u32> = HashSet::new();
    let mut bytes = 0u64;
    let mut add = |index: u32, picked: &mut Vec<String>| {
        let Some(entry) = manifest.entry(index) else { return };
        if picked.len() >= max_files
            || entry.kind != Kind::File
            || bytes.saturating_add(entry.size) > MAX_BYTES
            || !seen.insert(index)
        {
            return;
        }
        bytes += entry.size;
        picked.push(manifest.path_of(index));
    };
    // Top-level and one-down names.
    let mut tops: Vec<u32> = Vec::new();
    let top_entry = |dir: Option<u32>| -> Vec<u32> {
        let (first, count) = match dir {
            None => manifest.entry(0).map_or((0, 0), |e| (e.first_child, e.children)),
            Some(d) => manifest.entry(d).map_or((0, 0), |e| (e.first_child, e.children)),
        };
        (first..first.saturating_add(count)).collect()
    };
    let mut level: Vec<Option<u32>> = vec![None];
    for index in top_entry(None) {
        if manifest.entry(index).is_some_and(|e| e.kind == Kind::Dir) {
            level.push(Some(index));
        }
    }
    for dir in &level {
        for index in top_entry(*dir) {
            tops.push(index);
        }
    }
    for want in INSTRUCTIONS.iter().chain(MANIFESTS.iter()) {
        for &index in &tops {
            let path = manifest.path_of(index);
            let name = path.rsplit('/').next().unwrap_or("");
            if name == *want {
                match manifest.entry(index) {
                    Some(e) if e.kind == Kind::File => add(index, &mut picked),
                    Some(e) if e.kind == Kind::Dir => {
                        for child in e.first_child..e.first_child + e.children {
                            add(child, &mut picked);
                        }
                    }
                    _ => {}
                }
            }
        }
    }
    // git-changed: `git status` in the root and each top-level repo.
    let mut repos = vec![root.to_path_buf()];
    if let Ok(read) = std::fs::read_dir(root) {
        repos.extend(read.flatten().map(|e| e.path()).filter(|p| p.join(".git").exists()));
    }
    let mut changed: Vec<(i64, u32)> = Vec::new();
    for repo in repos {
        if !repo.join(".git").exists() {
            continue;
        }
        let Ok(out) = std::process::Command::new("git")
            .args(["status", "--porcelain", "-uall", "--no-renames"])
            .current_dir(&repo)
            .output()
        else {
            continue;
        };
        for line in String::from_utf8_lossy(&out.stdout).lines().take(500) {
            let Some(rel) = line.get(3..) else { continue };
            let Ok(prefix) = repo.strip_prefix(root) else { continue };
            let full = prefix.join(rel.trim_matches('"')).display().to_string();
            if let Some(index) = manifest.resolve(&full) {
                changed.push((manifest.entry(index).map_or(0, |e| e.mtime_ns), index));
            }
        }
    }
    changed.sort_by_key(|&(m, _)| std::cmp::Reverse(m));
    for (_, index) in changed {
        add(index, &mut picked);
    }
    if picked.len() < max_files {
        let mut files: Vec<u32> = (0..manifest.len() as u32)
            .filter(|&i| manifest.entry(i).is_some_and(|e| e.kind == Kind::File))
            .collect();
        files.sort_by_key(|&i| (std::cmp::Reverse(manifest.entry(i).map_or(0, |e| e.mtime_ns)), i));
        for index in files.into_iter().take(max_files * 4) {
            add(index, &mut picked);
        }
    }
    picked
}

// --- the run -------------------------------------------------------------------------------------

struct Args {
    tree: PathBuf,
    rtt_ms: f64,
    mbps: Option<f64>,
    runs: usize,
    arms: Vec<String>,
    exclude: bool,
    max_secs: f64,
    state_root: PathBuf,
    label: String,
    hot_files: usize,
}

fn parse() -> anyhow::Result<Args> {
    let raw: Vec<String> = std::env::args().skip(1).collect();
    let mut a = Args {
        tree: PathBuf::new(),
        rtt_ms: 50.0,
        mbps: None,
        runs: 5,
        arms: vec!["working".into(), "full".into(), "fullcap".into()],
        exclude: false,
        max_secs: 1e9,
        state_root: std::env::temp_dir().join("sync-bench-state"),
        label: String::new(),
        hot_files: 64,
    };
    let mut it = raw.iter();
    while let Some(arg) = it.next() {
        let mut val = || it.next().cloned().ok_or_else(|| anyhow::anyhow!("{arg} needs a value"));
        match arg.as_str() {
            "--rtt-ms" => a.rtt_ms = val()?.parse()?,
            "--mbps" => a.mbps = Some(val()?.parse()?),
            "--runs" => a.runs = val()?.parse()?,
            "--arms" => a.arms = val()?.split(',').map(str::to_owned).collect(),
            "--exclude-regen" => a.exclude = true,
            "--max-secs" => a.max_secs = val()?.parse()?,
            "--state-root" => a.state_root = val()?.into(),
            "--label" => a.label = val()?,
            "--hot-files" => a.hot_files = val()?.parse()?,
            _ => a.tree = arg.into(),
        }
    }
    anyhow::ensure!(a.tree.is_dir(), "usage: sync_bench TREE --rtt-ms N --mbps M ...");
    Ok(a)
}

fn main() -> anyhow::Result<()> {
    let a = parse()?;
    let root = std::fs::canonicalize(&a.tree)?;
    let walking = Instant::now();
    let (mut items, mut paths) = (Vec::new(), Vec::new());
    walk(&root, &root, a.exclude, &mut items, &mut paths);
    let files = items.iter().filter(|i| i.kind == Kind::File).count();
    let bytes: u64 = items.iter().filter(|i| i.kind == Kind::File).map(|i| i.size).sum();
    let top = std::fs::read_dir(&root)?.count();
    let entries = items.len();
    let manifest = Manifest::build(mtime_ns(&std::fs::metadata(&root)?), items)?;
    let mut served: Vec<Option<Served>> = Vec::new();
    served.resize_with(manifest.len(), || None);
    for (relative, path) in paths {
        let Ok(meta) = std::fs::metadata(&path) else { continue };
        if let Some(slot) = manifest.resolve(&relative).and_then(|i| served.get_mut(i as usize)) {
            *slot = Some(Served { path, size: meta.len(), mtime_ns: mtime_ns(&meta) });
        }
    }
    let walk_ms = walking.elapsed().as_secs_f64() * 1000.0;
    let encoded = Arc::new(manifest.encode()?);
    let hot = pick(&root, &manifest, a.hot_files);
    let hot_bytes: u64 = hot
        .iter()
        .filter_map(|p| manifest.resolve(p).and_then(|i| manifest.entry(i)).map(|e| e.size))
        .sum();
    eprintln!(
        "tree {} top={top} entries={entries} files={files} bytes={bytes} walk_ms={walk_ms:.0} manifest={} hot={} files {} B",
        root.display(),
        encoded.len(),
        hot.len(),
        hot_bytes
    );
    let folder = Arc::new(Folder(served));
    let model = Arc::new(Model {
        delay: Duration::from_secs_f64(a.rtt_ms / 2000.0),
        rate: a.mbps.filter(|m| *m > 0.0).map(|m| m * 1e6 / 8.0),
    });
    let out_path = std::env::var_os("OUT");
    for arm in &a.arms {
        for run in 0..a.runs {
            let (addr, counts) = start_world(folder.clone(), encoded.clone(), model.clone())?;
            let state = a.state_root.join(format!("{}-{arm}-{run}", std::process::id()));
            let _ = std::fs::remove_dir_all(&state);
            std::fs::create_dir_all(&state)?;
            let started = Instant::now();
            let mut stream = TcpStream::connect(addr.as_str())?;
            stream.set_nodelay(true)?;
            let mut length = [0u8; 8];
            stream.read_exact(&mut length)?;
            let mut buf = vec![0u8; usize::try_from(u64::from_le_bytes(length))?];
            stream.read_exact(&mut buf)?;
            let m = Arc::new(Manifest::decode(&buf)?);
            let link = Arc::new(Link::default());
            let serving = link.clone();
            let reader = stream.try_clone()?;
            std::thread::spawn(move || serving.serve(reader, stream));
            let overlay = Overlay::open(m, &state, link, (0, 0))?;
            let options = BulkOptions { to_disk: arm != "fullcap", ..BulkOptions::default() };
            let mount_s = started.elapsed().as_secs_f64();
            let fields;
            let moved_files;
            let moved_bytes;
            match arm.as_str() {
                "working" => {
                    let r = overlay.warm(&hot, 256, 32 * 1024 * 1024);
                    moved_files = r.files;
                    moved_bytes = r.fetched_bytes;
                    fields = format!(",\"failed\":{}", r.failed);
                }
                "full" | "fullcap" => {
                    let stop = Arc::new(AtomicBool::new(false));
                    let flag = stop.clone();
                    let max = a.max_secs;
                    let began = Instant::now();
                    std::thread::spawn(move || {
                        std::thread::sleep(Duration::from_secs_f64(max));
                        flag.store(true, Ordering::Relaxed);
                    });
                    let r = overlay.bulk_copy(&options, &stop);
                    let copy_s = began.elapsed().as_secs_f64();
                    moved_files = r.files;
                    moved_bytes = r.bytes;
                    let stopped = !r.complete && !r.full && !r.away;
                    let projected = if stopped && r.bytes > 0 {
                        mount_s + copy_s * (bytes as f64 / r.bytes as f64)
                    } else {
                        mount_s + copy_s
                    };
                    fields = format!(
                        ",\"complete\":{},\"full\":{},\"away\":{},\"timed_out\":{stopped},\"requests\":{},\"projected_s\":{projected:.1},\"cache_bytes\":{},\"content_bytes\":{},\"copy_s\":{copy_s:.3}",
                        r.complete,
                        r.full,
                        r.away,
                        r.requests,
                        overlay.cache_bytes(),
                        overlay.content_bytes()
                    );
                }
                other => anyhow::bail!("unknown arm {other}"),
            }
            let total_s = started.elapsed().as_secs_f64();
            let line = format!(
                "{{\"label\":\"{}\",\"tree\":\"{}\",\"top\":{top},\"files\":{files},\"tree_bytes\":{bytes},\"regen_excluded\":{},\"rtt_ms\":{},\"mbps\":{},\"arm\":\"{arm}\",\"run\":{run},\"mount_s\":{mount_s:.3},\"total_s\":{total_s:.3},\"moved_files\":{moved_files},\"moved_bytes\":{moved_bytes},\"link_down\":{},\"link_up\":{},\"asks_up\":{},\"walk_ms\":{walk_ms:.0},\"manifest_bytes\":{}{fields}}}",
                a.label,
                root.display(),
                a.exclude,
                a.rtt_ms,
                a.mbps.map_or("null".to_owned(), |m| m.to_string()),
                counts.down.load(Ordering::Relaxed),
                counts.up.load(Ordering::Relaxed),
                counts.writes_up.load(Ordering::Relaxed),
                encoded.len()
            );
            println!("{line}");
            if let Some(path) = &out_path {
                let mut f = std::fs::OpenOptions::new().create(true).append(true).open(path)?;
                writeln!(f, "{line}")?;
            }
            drop(overlay);
            let _ = std::fs::remove_dir_all(&state);
        }
    }
    Ok(())
}
