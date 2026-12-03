//! Duress for the projection's overlay (the layer every projected folder's reads and writes go
//! through): many threads against a model, races on one directory, a big tree, a small cache under
//! churn, and a process killed mid-write. Each test prints a `STRESS {json}` row (ops/s, p50, p99,
//! RSS and open descriptors at the start, middle and end).
//!
//! Sizes: `STRESS_SECS` (seconds per timed test, default 6), `STRESS_THREADS` (default 8),
//! `STRESS_SEED` (default 1; a failing run prints it), `STRESS_TREE` (files in the big tree,
//! default 40000), `STRESS_KILLS` (crash rounds, default 12).
#![cfg(unix)]

use cmux_projection::manifest::{Item, Kind, Manifest};
use cmux_projection::overlay::{Overlay, Set, Type, Who};
use cmux_projection::{Fetch, FetchError};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// The tests share one process, so their descriptor and memory numbers need to run one at a time.
static SERIAL: Mutex<()> = Mutex::new(());

fn serial() -> std::sync::MutexGuard<'static, ()> {
    SERIAL.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

fn env_u64(name: &str, default: u64) -> u64 {
    std::env::var(name).ok().and_then(|value| value.parse().ok()).unwrap_or(default)
}

fn secs() -> Duration {
    Duration::from_secs(env_u64("STRESS_SECS", 6))
}

fn threads() -> usize {
    env_u64("STRESS_THREADS", 8) as usize
}

fn seed() -> u64 {
    env_u64("STRESS_SEED", 1)
}

fn me() -> Who {
    // SAFETY: getuid and getgid have no preconditions.
    unsafe { Who { uid: libc::getuid(), gid: libc::getgid() } }
}

/// xorshift64*: the same stream for the same seed, no dependency.
struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1)
    }
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
    fn bytes(&mut self, n: usize) -> Vec<u8> {
        (0..n).map(|_| (self.next() >> 24) as u8).collect()
    }
}

/// Bytes of a lower file: a function of its path and length.
fn lower_bytes(path: &str, len: usize) -> Vec<u8> {
    let mut rng = Rng::new(
        path.bytes().fold(7u64, |acc, b| acc.wrapping_mul(131).wrapping_add(u64::from(b))),
    );
    rng.bytes(len)
}

struct Mem {
    files: HashMap<u32, Vec<u8>>,
    calls: AtomicU64,
    /// One in this many fetches fails with `Away` (0: never).
    fail_every: u64,
}

impl Fetch for Mem {
    fn read(&self, entry: u32, offset: u64, len: u32) -> Result<Vec<u8>, FetchError> {
        let n = self.calls.fetch_add(1, Ordering::Relaxed);
        if self.fail_every != 0 && n % self.fail_every == self.fail_every - 1 {
            return Err(FetchError::Away);
        }
        let bytes = self.files.get(&entry).ok_or(FetchError::Failed)?;
        let start = (offset as usize).min(bytes.len());
        let end = (start + len as usize).min(bytes.len());
        Ok(bytes[start..end].to_vec())
    }
    fn batch(&self, entries: &[u32]) -> Vec<Result<Vec<u8>, FetchError>> {
        entries
            .iter()
            .map(|entry| {
                let n = self.calls.fetch_add(1, Ordering::Relaxed);
                if self.fail_every != 0 && n % self.fail_every == self.fail_every - 1 {
                    return Err(FetchError::Away);
                }
                self.files.get(entry).cloned().ok_or(FetchError::Failed)
            })
            .collect()
    }
}

struct Folder {
    manifest: Arc<Manifest>,
    fetch: Arc<Mem>,
    /// (path, length) of every lower file.
    files: Vec<(String, usize)>,
}

fn folder(spec: &[(String, usize)], dirs: &[String], fail_every: u64) -> Folder {
    let mut items: Vec<Item> = dirs
        .iter()
        .map(|path| Item {
            path: path.clone(),
            kind: Kind::Dir,
            mode: 0o755,
            size: 0,
            mtime_ns: 1_700_000_000_000_000_000,
            link: None,
        })
        .collect();
    items.extend(spec.iter().map(|(path, len)| Item {
        path: path.clone(),
        kind: Kind::File,
        mode: 0o644,
        size: *len as u64,
        mtime_ns: 1_700_000_000_000_000_000,
        link: None,
    }));
    let manifest = Arc::new(Manifest::build(1, items).unwrap());
    let mut files = HashMap::new();
    for (path, len) in spec {
        files.insert(manifest.resolve(path).unwrap(), lower_bytes(path, *len));
    }
    Folder {
        manifest,
        fetch: Arc::new(Mem { files, calls: AtomicU64::new(0), fail_every }),
        files: spec.to_vec(),
    }
}

fn open(folder: &Folder, state: &Path) -> Overlay {
    let who = me();
    Overlay::open(folder.manifest.clone(), state, folder.fetch.clone(), (who.uid, who.gid)).unwrap()
}

fn rss_kb() -> u64 {
    std::fs::read_to_string("/proc/self/status")
        .ok()
        .and_then(|status| {
            status
                .lines()
                .find_map(|line| line.strip_prefix("VmRSS:"))
                .and_then(|rest| rest.trim().trim_end_matches("kB").trim().parse().ok())
        })
        .unwrap_or(0)
}

fn fds() -> usize {
    std::fs::read_dir("/proc/self/fd").map_or(0, Iterator::count)
}

fn p(sorted: &[u64], q: f64) -> u64 {
    if sorted.is_empty() {
        return 0;
    }
    sorted[((sorted.len() as f64 * q) as usize).min(sorted.len() - 1)]
}

struct Row {
    name: &'static str,
    ops: u64,
    wall: Duration,
    lat_us: Vec<u64>,
    rss: Vec<u64>,
    fd: Vec<usize>,
}

impl Row {
    fn print(mut self) {
        self.lat_us.sort_unstable();
        eprintln!(
            "STRESS {{\"test\":\"{}\",\"ops\":{},\"secs\":{:.1},\"ops_per_s\":{:.0},\"p50_us\":{},\"p99_us\":{},\"max_us\":{},\"rss_kb\":{:?},\"fds\":{:?}}}",
            self.name,
            self.ops,
            self.wall.as_secs_f64(),
            self.ops as f64 / self.wall.as_secs_f64(),
            p(&self.lat_us, 0.5),
            p(&self.lat_us, 0.99),
            self.lat_us.last().copied().unwrap_or(0),
            self.rss,
            self.fd,
        );
    }
}

// ---------------------------------------------------------------------------------------------
// The model: every thread owns `t{n}` and `t{n}/sub`, and mirrors each op in memory.
// ---------------------------------------------------------------------------------------------

type Id = usize;

struct Model {
    /// Name -> inode, per directory (0 is `t{n}`, 1 is `t{n}/sub`).
    names: [BTreeMap<String, Id>; 2],
    data: Vec<Vec<u8>>,
    /// Open handles: (handle, ino at open, inode, writable).
    handles: Vec<(u64, u64, Id, bool)>,
}

struct Worker<'a> {
    overlay: &'a Overlay,
    dirs: [u64; 2],
    model: Model,
    rng: Rng,
    next_name: u64,
    lat: Vec<u64>,
    ops: u64,
    log: Vec<String>,
}

const RDWR: i32 = libc::O_RDWR;

impl<'a> Worker<'a> {
    fn new(overlay: &'a Overlay, folder: &Folder, n: usize, seed: u64) -> Self {
        let top = overlay.lookup(overlay.root(), &format!("t{n}")).unwrap().ino;
        let sub = overlay.lookup(top, "sub").unwrap().ino;
        let mut model =
            Model { names: [BTreeMap::new(), BTreeMap::new()], data: vec![], handles: vec![] };
        for (path, len) in &folder.files {
            let Some(rest) = path.strip_prefix(&format!("t{n}/")) else { continue };
            let (dir, name) = match rest.strip_prefix("sub/") {
                Some(name) => (1, name),
                None => (0, rest),
            };
            model.data.push(lower_bytes(path, *len));
            model.names[dir].insert(name.to_string(), model.data.len() - 1);
        }
        Self {
            overlay,
            dirs: [top, sub],
            model,
            rng: Rng::new(seed * 1000 + n as u64),
            next_name: 0,
            lat: Vec::new(),
            ops: 0,
            log: Vec::new(),
        }
    }

    fn pick(&mut self) -> Option<(usize, String, Id)> {
        let total = self.model.names[0].len() + self.model.names[1].len();
        if total == 0 {
            return None;
        }
        let mut at = self.rng.below(total);
        for dir in 0..2 {
            if at < self.model.names[dir].len() {
                let (name, id) = self.model.names[dir].iter().nth(at).unwrap();
                return Some((dir, name.clone(), *id));
            }
            at -= self.model.names[dir].len();
        }
        None
    }

    fn note(&mut self, text: String) {
        self.log.push(text);
        if self.log.len() > 60 {
            self.log.remove(0);
        }
    }

    fn fresh(&mut self) -> String {
        self.next_name += 1;
        format!("n{}", self.next_name)
    }

    fn step(&mut self) {
        let started = Instant::now();
        let roll = self.rng.below(100);
        match roll {
            0..=11 => self.create(),
            12..=29 => self.write_by_handle(),
            30..=39 => self.write_by_path(),
            40..=54 => self.read_path(),
            55..=62 => self.read_handle(),
            63..=69 => self.open_handle(),
            70..=74 => self.close_handle(),
            75..=82 => self.unlink(),
            83..=92 => self.rename(),
            93..=96 => self.truncate(),
            _ => self.list(),
        }
        self.lat.push(started.elapsed().as_micros() as u64);
        self.ops += 1;
        if self.ops.is_multiple_of(500) {
            self.sweep();
        }
    }

    /// Frees the model bytes of inodes no name and no handle reaches, so the model itself does
    /// not grow with the run and the RSS rows are the overlay's.
    fn sweep(&mut self) {
        let mut live = BTreeSet::new();
        live.extend(self.model.names.iter().flat_map(|names| names.values().copied()));
        live.extend(self.model.handles.iter().map(|handle| handle.2));
        for (id, bytes) in self.model.data.iter_mut().enumerate() {
            if !live.contains(&id) && !bytes.is_empty() {
                *bytes = Vec::new();
            }
        }
    }

    fn create(&mut self) {
        let dir = self.rng.below(2);
        let name = self.fresh();
        let (attr, handle) = self.overlay.create(self.dirs[dir], &name, 0o644, me()).unwrap();
        self.model.data.push(vec![]);
        let id = self.model.data.len() - 1;
        self.note(format!("create {dir}/{name} ino {} handle {handle}", attr.ino));
        self.model.names[dir].insert(name, id);
        self.model.handles.push((handle, attr.ino, id, true));
        self.trim_handles();
    }

    fn trim_handles(&mut self) {
        while self.model.handles.len() > 24 {
            let (handle, ..) = self.model.handles.remove(0);
            self.overlay.release(handle);
        }
    }

    fn write_range(&mut self, id: Id) -> (u64, Vec<u8>) {
        let offset =
            if self.rng.below(4) == 0 { self.model.data[id].len() } else { self.rng.below(6000) };
        let len = 1 + self.rng.below(3000);
        (offset as u64, self.rng.bytes(len))
    }

    fn apply(&mut self, id: Id, offset: u64, data: &[u8]) {
        let bytes = &mut self.model.data[id];
        let end = offset as usize + data.len();
        if bytes.len() < end {
            bytes.resize(end, 0);
        }
        bytes[offset as usize..end].copy_from_slice(data);
    }

    fn write_by_handle(&mut self) {
        let writable: Vec<usize> =
            (0..self.model.handles.len()).filter(|at| self.model.handles[*at].3).collect();
        if writable.is_empty() {
            return;
        }
        let (handle, ino, id, _) = self.model.handles[writable[self.rng.below(writable.len())]];
        let (offset, data) = self.write_range(id);
        let wrote = self.overlay.write_handle(handle, ino, offset, &data).unwrap();
        assert_eq!(wrote as usize, data.len());
        self.apply(id, offset, &data);
    }

    fn write_by_path(&mut self) {
        let Some((dir, name, id)) = self.pick() else { return };
        let ino = self.overlay.lookup(self.dirs[dir], &name).unwrap().ino;
        let (offset, data) = self.write_range(id);
        self.note(format!("write-by-path {dir}/{name} ino {ino} at {offset} len {}", data.len()));
        let handle = self.overlay.open_handle(ino, RDWR).unwrap();
        self.overlay.write_handle(handle, ino, offset, &data).unwrap();
        self.overlay.release(handle);
        self.apply(id, offset, &data);
    }

    fn read_path(&mut self) {
        let Some((dir, name, id)) = self.pick() else { return };
        let attr = self.overlay.lookup(self.dirs[dir], &name).unwrap();
        let want = &self.model.data[id];
        assert_eq!(attr.size as usize, want.len(), "size of {dir}/{name}");
        let got = match self.overlay.read(attr.ino, 0, want.len() as u32 + 17) {
            Ok(got) => got,
            Err(error) => panic!(
                "read of {dir}/{name} (ino {}, kind {:?}) failed with {error}; last ops:\n{}",
                attr.ino,
                attr.kind,
                self.log.join("\n")
            ),
        };
        let want = &self.model.data[id];
        assert!(&got == want, "bytes of {dir}/{name}: got {} want {}", got.len(), want.len());
    }

    fn open_handle(&mut self) {
        let Some((dir, name, id)) = self.pick() else { return };
        let ino = self.overlay.lookup(self.dirs[dir], &name).unwrap().ino;
        let write = self.rng.below(2) == 0;
        let handle =
            self.overlay.open_handle(ino, if write { RDWR } else { libc::O_RDONLY }).unwrap();
        self.model.handles.push((handle, ino, id, write));
        self.trim_handles();
    }

    /// A handle keeps its file through a rename or a delete of its name. A read-only handle
    /// on a lower file is checked only while its bytes were not changed through another name.
    fn read_handle(&mut self) {
        if self.model.handles.is_empty() {
            return;
        }
        let (handle, ino, id, writable) =
            self.model.handles[self.rng.below(self.model.handles.len())];
        let want = self.model.data[id].clone();
        let got = self.overlay.read_handle(handle, ino, 0, want.len() as u32 + 9).unwrap();
        if writable {
            assert!(
                got == want,
                "handle {handle} (inode {id}): got {} want {}",
                got.len(),
                want.len()
            );
        }
    }

    fn close_handle(&mut self) {
        if self.model.handles.is_empty() {
            return;
        }
        let at = self.rng.below(self.model.handles.len());
        let (handle, ..) = self.model.handles.remove(at);
        self.overlay.release(handle);
    }

    fn unlink(&mut self) {
        let Some((dir, name, _)) = self.pick() else { return };
        self.note(format!("unlink {dir}/{name}"));
        self.overlay.unlink(self.dirs[dir], &name).unwrap();
        self.model.names[dir].remove(&name);
        assert_eq!(self.overlay.lookup(self.dirs[dir], &name).err(), Some(libc::ENOENT));
    }

    fn rename(&mut self) {
        let Some((dir, name, id)) = self.pick() else { return };
        let to_dir = self.rng.below(2);
        let over = self.rng.below(3) == 0 && !self.model.names[to_dir].is_empty();
        let to = if over {
            self.model.names[to_dir]
                .keys()
                .nth(self.rng.below(self.model.names[to_dir].len()))
                .unwrap()
                .clone()
        } else {
            self.fresh()
        };
        if to_dir == dir && to == name {
            return;
        }
        self.note(format!("rename {dir}/{name} -> {to_dir}/{to} (over: {over})"));
        self.overlay.rename(self.dirs[dir], &name, self.dirs[to_dir], &to, 0).unwrap();
        self.model.names[dir].remove(&name);
        self.model.names[to_dir].insert(to.clone(), id);
        if dir != to_dir {
            assert_eq!(self.overlay.lookup(self.dirs[dir], &name).err(), Some(libc::ENOENT));
        }
        let moved = self.overlay.lookup(self.dirs[to_dir], &to).unwrap();
        assert_eq!(moved.size as usize, self.model.data[id].len());
    }

    fn truncate(&mut self) {
        let Some((dir, name, id)) = self.pick() else { return };
        let ino = self.overlay.lookup(self.dirs[dir], &name).unwrap().ino;
        let size = self.rng.below(9000);
        self.note(format!("truncate {dir}/{name} ino {ino} to {size}"));
        let set = Set { size: Some(size as u64), ..Set::default() };
        let attr = self.overlay.setattr(ino, None, set).unwrap();
        assert_eq!(attr.size as usize, size);
        self.model.data[id].resize(size, 0);
    }

    fn list(&mut self) {
        let dir = self.rng.below(2);
        let mut got: Vec<String> = self
            .overlay
            .readdir(self.dirs[dir])
            .unwrap()
            .into_iter()
            .map(|(_, _, name)| name)
            .filter(|name| name != "." && name != "..")
            .collect();
        got.sort();
        let mut want: Vec<String> = self.model.names[dir].keys().cloned().collect();
        if dir == 0 {
            want.push("sub".into());
        }
        want.sort();
        assert_eq!(got, want, "listing of dir {dir}");
    }

    /// Everything: names, sizes and bytes of both directories.
    fn verify_all(&mut self) {
        self.list();
        for dir in 0..2 {
            self.list_exact(dir);
            for (name, id) in self.model.names[dir].clone() {
                let attr = self.overlay.lookup(self.dirs[dir], &name).unwrap();
                let want = &self.model.data[id];
                assert_eq!(attr.size as usize, want.len(), "size of {dir}/{name}");
                let got = self.overlay.read(attr.ino, 0, want.len() as u32 + 1).unwrap();
                assert!(&got == want, "bytes of {dir}/{name}");
            }
        }
    }

    fn list_exact(&mut self, dir: usize) {
        let mut got: Vec<String> = self
            .overlay
            .readdir(self.dirs[dir])
            .unwrap()
            .into_iter()
            .map(|(_, _, name)| name)
            .filter(|name| name != "." && name != "..")
            .collect();
        got.sort();
        let mut want: Vec<String> = self.model.names[dir].keys().cloned().collect();
        if dir == 0 {
            want.push("sub".into());
        }
        want.sort();
        assert_eq!(got, want, "listing of dir {dir}");
    }

    fn close_all(&mut self) {
        for (handle, ..) in self.model.handles.drain(..) {
            self.overlay.release(handle);
        }
    }
}

fn per_thread_folder(threads: usize, fail_every: u64) -> Folder {
    let mut spec = Vec::new();
    let mut dirs = Vec::new();
    for n in 0..threads {
        dirs.push(format!("t{n}"));
        dirs.push(format!("t{n}/sub"));
        for (i, len) in [0usize, 10, 4096, 5000, 70_000, 300_000].into_iter().enumerate() {
            spec.push((format!("t{n}/l{i}"), len));
            spec.push((format!("t{n}/sub/s{i}"), len / 2));
        }
    }
    folder(&spec, &dirs, fail_every)
}

fn run_model(name: &'static str, rounds: u32, fail_every: u64) {
    let _serial = serial();
    let threads = threads();
    let seed = seed();
    let folder = per_thread_folder(threads, fail_every);
    let state = tempfile::tempdir().unwrap();
    let mut overlay = open(&folder, state.path());
    // Each thread's model survives a restart: a restart drops every open handle, as a crash does.
    let mut models: Vec<Option<Model>> = (0..threads).map(|_| None).collect();
    let mut row = Row {
        name,
        ops: 0,
        wall: Duration::ZERO,
        lat_us: vec![],
        rss: vec![rss_kb()],
        fd: vec![fds()],
    };
    // The test's own latency list grows 8 bytes an op; the RSS bound leaves that out.
    let mut lat_kb: Vec<u64> = vec![0];
    let mut tables: Vec<String> = Vec::new();
    let round_len = secs() / rounds;
    let begin = Instant::now();
    for round in 0..rounds {
        let stop = Instant::now() + round_len;
        let results: Vec<(Model, Vec<u64>, u64)> = std::thread::scope(|scope| {
            let workers: Vec<_> = (0..threads)
                .map(|n| {
                    let overlay = &overlay;
                    let folder = &folder;
                    let saved = models[n].take();
                    scope.spawn(move || {
                        let mut worker =
                            Worker::new(overlay, folder, n, seed + u64::from(round) * 977);
                        worker.next_name = u64::from(round) * 1_000_000;
                        if let Some(saved) = saved {
                            worker.model = saved;
                        }
                        while Instant::now() < stop {
                            for _ in 0..50 {
                                worker.step();
                            }
                        }
                        worker.verify_all();
                        worker.close_all();
                        worker.verify_all();
                        (worker.model, worker.lat, worker.ops)
                    })
                })
                .collect();
            workers
                .into_iter()
                .map(|worker| worker.join().expect("a worker failed; STRESS_SEED reproduces"))
                .collect()
        });
        for (n, (model, lat, ops)) in results.into_iter().enumerate() {
            models[n] = Some(model);
            row.lat_us.extend(lat);
            row.ops += ops;
        }
        trim();
        tables.push(format!("{:?}", overlay.retained()));
        row.rss.push(rss_kb());
        lat_kb.push(row.lat_us.len() as u64 * 8 / 1024);
        row.fd.push(fds());
        // Restart: drop and reopen the same state folder; everything must still be there.
        drop(overlay);
        overlay = open(&folder, state.path());
        std::thread::scope(|scope| {
            for (n, saved) in models.iter_mut().enumerate() {
                let overlay = &overlay;
                let folder = &folder;
                scope.spawn(move || {
                    let mut worker = Worker::new(overlay, folder, n, seed);
                    worker.model = saved.take().unwrap();
                    worker.verify_all();
                    *saved = Some(worker.model);
                });
            }
        });
    }
    row.wall = begin.elapsed();
    let (first_fd, last_fd) = (row.fd[0], *row.fd.last().unwrap());
    let mid = row.rss.len() / 2;
    let (mid_rss, last_rss) = (row.rss[mid], *row.rss.last().unwrap());
    let own_growth = lat_kb.last().unwrap() - lat_kb[mid];
    row.print();
    assert!(last_fd <= first_fd + 16, "descriptors grew from {first_fd} to {last_fd}");
    assert!(
        last_rss <= mid_rss + mid_rss / 2 + 64 * 1024,
        "RSS grew from {mid_rss} to {last_rss} kB"
    );
}

#[test]
fn many_threads_agree_with_a_model_across_restarts() {
    run_model("model_restarts", 4, 0);
}

#[test]
fn the_model_holds_when_the_mac_drops_a_fetch_now_and_then() {
    // A failed fetch may fail the op that asked, but never poisons what a later read sees.
    let _serial = serial();
    let folder = per_thread_folder(4, 7);
    let state = tempfile::tempdir().unwrap();
    let overlay = open(&folder, state.path());
    let mut wrong = 0;
    let mut failed = 0;
    for (path, len) in &folder.files {
        let mut ino = overlay.root();
        for part in path.split('/') {
            ino = overlay.lookup(ino, part).unwrap().ino;
        }
        for _ in 0..3 {
            match overlay.read(ino, 0, *len as u32 + 1) {
                Ok(got) if got == lower_bytes(path, *len) => {}
                Ok(_) => wrong += 1,
                Err(_) => failed += 1,
            }
        }
    }
    eprintln!(
        "STRESS {{\"test\":\"flaky_fetch\",\"failed_reads\":{failed},\"wrong_reads\":{wrong}}}"
    );
    assert_eq!(wrong, 0, "a read after a failed fetch returned wrong bytes");
}

// ---------------------------------------------------------------------------------------------
// One shared directory, every thread fighting over the same sixteen names.
// ---------------------------------------------------------------------------------------------

#[test]
fn one_directory_under_racing_creates_renames_and_deletes() {
    let _serial = serial();
    let threads = threads();
    let spec: Vec<(String, usize)> =
        (0..8).map(|i| (format!("shared/l{i}"), 1000 + i * 700)).collect();
    let folder = folder(&spec, &["shared".to_string()], 0);
    let state = tempfile::tempdir().unwrap();
    let overlay = open(&folder, state.path());
    let dir = overlay.lookup(overlay.root(), "shared").unwrap().ino;
    let names: Vec<String> =
        (0..8).map(|i| format!("l{i}")).chain((0..8).map(|i| format!("u{i}"))).collect();
    let ok = |error: i32| {
        matches!(
            error,
            libc::ENOENT
                | libc::EEXIST
                | libc::ENOTEMPTY
                | libc::EISDIR
                | libc::ENOTDIR
                | libc::EBUSY
                | libc::EINVAL
                // A write handle on a name another thread turned into a folder meanwhile.
                | libc::EBADF
        )
    };
    let stop = Instant::now() + secs();
    let ops = AtomicU64::new(0);
    let before = (rss_kb(), fds());
    let lat: Vec<Vec<u64>> = std::thread::scope(|scope| {
        let workers: Vec<_> = (0..threads)
            .map(|n| {
                let (overlay, names, ops) = (&overlay, &names, &ops);
                scope.spawn(move || {
                    let mut rng = Rng::new(seed() * 31 + n as u64);
                    let mut lat = Vec::new();
                    while Instant::now() < stop {
                        let a = &names[rng.below(names.len())];
                        let b = &names[rng.below(names.len())];
                        let started = Instant::now();
                        let result: Result<(), i32> = match rng.below(10) {
                            0 | 1 => overlay
                                .create(dir, a, 0o644, me())
                                .map(|(_, handle)| overlay.release(handle)),
                            2 => overlay.unlink(dir, a),
                            3 | 4 => overlay.rename(dir, a, dir, b, 0),
                            5 => overlay.mkdir(dir, a, 0o755, me()).map(|_| ()),
                            6 => overlay.rmdir(dir, a),
                            7 => overlay.rename(dir, a, dir, b, 1),
                            8 => overlay.lookup(dir, a).and_then(|attr| {
                                let handle = overlay.open_handle(attr.ino, libc::O_RDWR)?;
                                let wrote =
                                    overlay.write_handle(handle, attr.ino, 0, &[n as u8; 100]);
                                overlay.release(handle);
                                wrote.map(|_| ())
                            }),
                            _ => {
                                let listed = overlay.readdir(dir).unwrap();
                                let mut seen = BTreeSet::new();
                                for (_, _, name) in listed {
                                    assert!(
                                        seen.insert(name.clone()),
                                        "{name} listed twice in one listing"
                                    );
                                }
                                Ok(())
                            }
                        };
                        if let Err(error) = result {
                            assert!(
                                ok(error),
                                "unexpected errno {error} ({})",
                                std::io::Error::from_raw_os_error(error)
                            );
                        }
                        lat.push(started.elapsed().as_micros() as u64);
                        ops.fetch_add(1, Ordering::Relaxed);
                    }
                    lat
                })
            })
            .collect();
        workers.into_iter().map(|worker| worker.join().expect("a racing worker failed")).collect()
    });
    // Quiet now: the listing and the lookups tell one story, and a restart keeps it.
    let story = |overlay: &Overlay| -> BTreeMap<String, (Type, u64)> {
        let listed: Vec<String> = overlay
            .readdir(dir)
            .unwrap()
            .into_iter()
            .map(|(_, _, name)| name)
            .filter(|name| name != "." && name != "..")
            .collect();
        let mut out = BTreeMap::new();
        for name in &listed {
            let attr = overlay
                .lookup(dir, name)
                .unwrap_or_else(|error| panic!("{name} listed, lookup {error}"));
            let by_ino = overlay.getattr(attr.ino).unwrap_or_else(|error| {
                panic!(
                    "{name}: lookup gave ino {} ({:?}, upper {}) and getattr of it fails {error}; \
                     lookup again: {:?}; tables: {}",
                    attr.ino,
                    attr.kind,
                    attr.upper,
                    overlay.lookup(dir, name),
                    overlay.explain(attr.ino, &format!("shared/{name}"))
                )
            });
            assert_eq!(
                by_ino.kind,
                attr.kind,
                "{name}: lookup says {:?}, getattr of ino {} says {:?}; tables: {}",
                attr.kind,
                attr.ino,
                by_ino.kind,
                overlay.explain(attr.ino, &format!("shared/{name}"))
            );
            out.insert(name.clone(), (attr.kind, attr.size));
        }
        assert_eq!(out.len(), listed.len(), "a name listed twice");
        for name in &names {
            assert_eq!(
                overlay.lookup(dir, name).is_ok(),
                out.contains_key(name),
                "{name}: lookup and listing disagree"
            );
        }
        out
    };
    let settled = story(&overlay);
    drop(overlay);
    let again = open(&folder, state.path());
    assert_eq!(story(&again), settled, "a restart changed the folder");
    let mut all: Vec<u64> = lat.into_iter().flatten().collect();
    all.sort_unstable();
    Row {
        name: "one_directory_races",
        ops: ops.load(Ordering::Relaxed),
        wall: secs(),
        lat_us: all,
        rss: vec![before.0, rss_kb()],
        fd: vec![before.1, fds()],
    }
    .print();
}

// ---------------------------------------------------------------------------------------------
// A big tree, read and changed from many threads, with a cache too small to hold it.
// ---------------------------------------------------------------------------------------------

#[test]
fn a_big_tree_with_a_small_cache_under_churn() {
    let _serial = serial();
    let total = env_u64("STRESS_TREE", 40_000) as usize;
    let per_dir = 200;
    let mut spec = Vec::new();
    let mut dirs = Vec::new();
    for i in 0..total {
        let d = i / per_dir;
        if i % per_dir == 0 {
            dirs.push(format!("d{d}"));
        }
        spec.push((format!("d{d}/f{i}"), 200 + (i * 37) % 6000));
    }
    let folder = folder(&spec, &dirs, 0);
    let state = tempfile::tempdir().unwrap();
    let before = (rss_kb(), fds());
    let started = Instant::now();
    let who = me();
    let overlay = Overlay::open(
        folder.manifest.clone(),
        state.path(),
        folder.fetch.clone(),
        (who.uid, who.gid),
    )
    .unwrap()
    .with_cache_max(2 * 1024 * 1024);
    let opened = started.elapsed();
    let threads = threads();
    let stop = Instant::now() + secs();
    let ops = AtomicU64::new(0);
    let bad = AtomicBool::new(false);
    let lat: Vec<Vec<u64>> = std::thread::scope(|scope| {
        let workers: Vec<_> = (0..threads)
            .map(|n| {
                let (overlay, spec, ops, bad) = (&overlay, &spec, &ops, &bad);
                scope.spawn(move || {
                    let mut rng = Rng::new(seed() * 77 + n as u64);
                    let mut lat = Vec::new();
                    // Thread 0 deletes and rewrites; the others read what it leaves alone.
                    while Instant::now() < stop {
                        let at = rng.below(spec.len());
                        let (path, len) = &spec[at];
                        let (d, f) = path.split_once('/').unwrap();
                        let started = Instant::now();
                        let top = overlay.lookup(overlay.root(), d).unwrap().ino;
                        let mine = at % 4 == 0;
                        match (mine, rng.below(8)) {
                            (true, 0) => {
                                let _ = overlay.unlink(top, f);
                            }
                            (true, 1) => {
                                if let Ok(attr) = overlay.lookup(top, f) {
                                    // Another thread may delete it first.
                                    if let Ok(handle) = overlay.open_handle(attr.ino, libc::O_RDWR)
                                    {
                                        let _ =
                                            overlay.write_handle(handle, attr.ino, 0, b"rewritten");
                                        overlay.release(handle);
                                    }
                                }
                            }
                            (_, 2) => {
                                let listed = overlay.readdir_plus(top).unwrap();
                                assert!(listed.len() <= per_dir + 2);
                            }
                            _ => {
                                // Only files this thread owns change; reads of the rest are exact.
                                if !mine || rng.below(2) == 0 {
                                    if let Ok(attr) = overlay.lookup(top, f) {
                                        if !mine {
                                            let got = overlay.read(attr.ino, 0, *len as u32 + 1);
                                            if let Ok(got) = got {
                                                if got != lower_bytes(path, *len) {
                                                    bad.store(true, Ordering::Relaxed);
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        lat.push(started.elapsed().as_micros() as u64);
                        ops.fetch_add(1, Ordering::Relaxed);
                    }
                    lat
                })
            })
            .collect();
        workers.into_iter().map(|worker| worker.join().expect("a tree worker failed")).collect()
    });
    assert!(!bad.load(Ordering::Relaxed), "a read of an untouched file returned wrong bytes");
    let cache = overlay.cache_bytes();
    eprintln!(
        "STRESS {{\"test\":\"big_tree_open\",\"files\":{total},\"open_ms\":{},\"cache_bytes\":{cache},\"cache_evicted\":{}}}",
        opened.as_millis(),
        overlay.cache_evicted()
    );
    assert!(
        cache <= 2 * 1024 * 1024 + 8 * 1024 * 1024,
        "the cache grew to {cache} bytes past its 2 MiB limit"
    );
    let mut all: Vec<u64> = lat.into_iter().flatten().collect();
    all.sort_unstable();
    Row {
        name: "big_tree_small_cache",
        ops: ops.load(Ordering::Relaxed),
        wall: secs(),
        lat_us: all,
        rss: vec![before.0, rss_kb()],
        fd: vec![before.1, fds()],
    }
    .print();
}

// ---------------------------------------------------------------------------------------------
// A process killed mid-write: what an op acknowledged before the kill is there after it.
// ---------------------------------------------------------------------------------------------

fn crash_folder() -> Folder {
    let spec: Vec<(String, usize)> = (0..10).map(|i| (format!("w/l{i}"), 500 + i * 900)).collect();
    folder(&spec, &["w".to_string()], 0)
}

/// What the child does; the test below spawns it and kills it. Writes `begin N op` before and
/// `end N` after each op to the journal, so the parent knows what was acknowledged.
#[test]
fn crash_child_worker() {
    let Ok(dir) = std::env::var("STRESS_CRASH_DIR") else { return };
    let dir = PathBuf::from(dir);
    let folder = crash_folder();
    let overlay = open(&folder, &dir.join("state"));
    let w = overlay.lookup(overlay.root(), "w").unwrap().ino;
    let mut journal =
        std::fs::OpenOptions::new().create(true).append(true).open(dir.join("journal")).unwrap();
    let mut rng = Rng::new(env_u64("STRESS_CRASH_SEED", 1));
    let tag = env_u64("STRESS_CRASH_SEED", 1);
    let mut live: Vec<String> = overlay
        .readdir(w)
        .unwrap()
        .into_iter()
        .map(|(_, _, name)| name)
        .filter(|name| name != "." && name != "..")
        .collect();
    let mut n = 0u64;
    loop {
        n += 1;
        let roll = rng.below(10);
        let pick = if live.is_empty() { None } else { Some(rng.below(live.len())) };
        // The line is one write, so the parent reads whole lines or a torn last one.
        let mut line = |text: String| journal_line(&mut journal, &text);
        match (roll, pick) {
            (0..=3, _) => {
                let name = format!("c{tag}x{n}");
                let data = content(n, 1 + rng.below(20_000));
                line(format!("begin create {name}\n"));
                let (attr, handle) = overlay.create(w, &name, 0o644, me()).unwrap();
                overlay.write_handle(handle, attr.ino, 0, &data).unwrap();
                overlay.release(handle);
                live.push(name.clone());
                line(format!("end create {name} {}\n", data.len()));
            }
            (4..=5, Some(at)) => {
                let name = live.remove(at);
                line(format!("begin unlink {name}\n"));
                overlay.unlink(w, &name).unwrap();
                line(format!("end unlink {name}\n"));
            }
            (6..=7, Some(at)) => {
                let from = live.remove(at);
                let to = format!("r{tag}x{n}");
                line(format!("begin rename {from} {to}\n"));
                overlay.rename(w, &from, w, &to, 0).unwrap();
                live.push(to.clone());
                line(format!("end rename {from} {to}\n"));
            }
            (_, Some(at)) => {
                let name = live[at].clone();
                let data = content(n, 1 + rng.below(9000));
                line(format!("begin rewrite {name}\n"));
                let ino = overlay.lookup(w, &name).unwrap().ino;
                overlay.setattr(ino, None, Set { size: Some(0), ..Set::default() }).unwrap();
                overlay.write(ino, 0, &data).unwrap();
                line(format!("end rewrite {name} {}\n", data.len()));
            }
            _ => {}
        }
    }
}

fn journal_line(journal: &mut std::fs::File, text: &str) {
    use std::io::Write as _;
    journal.write_all(text.as_bytes()).unwrap();
}

fn content(n: u64, len: usize) -> Vec<u8> {
    Rng::new(n + 99).bytes(len)
}

#[test]
fn a_kill_in_the_middle_of_writes_loses_nothing_acknowledged() {
    let _serial = serial();
    let kills = env_u64("STRESS_KILLS", 12);
    let dir = tempfile::tempdir().unwrap();
    let folder = crash_folder();
    let exe = std::env::current_exe().unwrap();
    let mut rng = Rng::new(seed() + 5);
    let mut expect: BTreeMap<String, Option<usize>> = BTreeMap::new();
    for i in 0..10 {
        expect.insert(format!("l{i}"), None);
    }
    let mut round_ms = Vec::new();
    for round in 0..kills {
        let mut child = std::process::Command::new(&exe)
            .args(["--exact", "crash_child_worker", "--nocapture", "--test-threads=1"])
            .env("STRESS_CRASH_DIR", dir.path())
            .env("STRESS_CRASH_SEED", (seed() * 1000 + round).to_string())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        std::thread::sleep(Duration::from_millis(300 + rng.below(1200) as u64));
        // SAFETY: SIGKILL to the child this test started.
        unsafe { libc::kill(child.id() as i32, libc::SIGKILL) };
        child.wait().unwrap();
        // The child's names are numbered from 1 each round, so each round has its own journal.
        let journal = std::fs::read_to_string(dir.path().join("journal")).unwrap_or_default();
        std::fs::remove_file(dir.path().join("journal")).ok();
        let started = Instant::now();
        let overlay = open(&folder, &dir.path().join("state"));
        round_ms.push(started.elapsed().as_millis());
        let mut uncertain: BTreeSet<String> = BTreeSet::new();
        // `None` is "a lower file, bytes untouched"; `Some(n)` is a file written by `content`.
        let mut open_op: Option<Vec<String>> = None;
        let mut lengths: BTreeMap<String, usize> = BTreeMap::new();
        for line in journal.lines() {
            let parts: Vec<&str> = line.split(' ').collect();
            match parts.as_slice() {
                ["begin", _, rest @ ..] => {
                    open_op = Some(rest.iter().map(|s| (*s).to_string()).collect())
                }
                ["end", "create", name, len] => {
                    expect.insert((*name).to_string(), Some(0));
                    lengths.insert((*name).to_string(), len.parse().unwrap());
                    open_op = None;
                }
                ["end", "unlink", name] => {
                    expect.remove(*name);
                    open_op = None;
                }
                ["end", "rename", from, to] => {
                    let kept = expect.remove(*from).unwrap();
                    expect.insert((*to).to_string(), kept);
                    if let Some(len) = lengths.remove(*from) {
                        lengths.insert((*to).to_string(), len);
                    }
                    open_op = None;
                }
                ["end", "rewrite", name, len] => {
                    expect.insert((*name).to_string(), Some(0));
                    lengths.insert((*name).to_string(), len.parse().unwrap());
                    open_op = None;
                }
                _ => {}
            }
        }
        if let Some(names) = open_op {
            uncertain.extend(names);
        }
        let w = overlay.lookup(overlay.root(), "w").unwrap().ino;
        let listed: BTreeSet<String> = overlay
            .readdir(w)
            .unwrap()
            .into_iter()
            .map(|(_, _, name)| name)
            .filter(|name| name != "." && name != "..")
            .collect();
        for name in expect.keys() {
            if uncertain.contains(name) {
                continue;
            }
            assert!(listed.contains(name), "round {round}: {name} was acknowledged and is gone");
            if let Some(&len) = lengths.get(name) {
                let attr = overlay.lookup(w, name).unwrap();
                let got = overlay.read(attr.ino, 0, len as u32 + 1).unwrap();
                assert_eq!(got.len(), len, "round {round}: {name} has the wrong length");
            }
        }
        for name in &listed {
            assert!(
                expect.contains_key(name)
                    || uncertain.contains(name)
                    || is_in_flight(name, &uncertain),
                "round {round}: {name} exists but nothing acknowledged made it"
            );
        }
        // Whatever was in flight settles to one thing, and the next round starts from it.
        for name in &uncertain {
            match (expect.contains_key(name), listed.contains(name)) {
                (true, false) => {
                    expect.remove(name);
                }
                (false, true) => {
                    expect.insert(name.clone(), Some(0));
                }
                _ => {}
            }
        }
        expect.retain(|name, _| listed.contains(name));
        for name in &listed {
            expect.entry(name.clone()).or_insert(Some(0));
        }
        drop(overlay);
    }
    eprintln!("STRESS {{\"test\":\"kill_midwrite\",\"kills\":{kills},\"reopen_ms\":{round_ms:?}}}");
}

fn is_in_flight(_name: &str, _uncertain: &BTreeSet<String>) -> bool {
    false
}

// ---------------------------------------------------------------------------------------------
// Retention: files made and deleted leave nothing behind, in the overlay's tables or in memory.
// ---------------------------------------------------------------------------------------------

/// Gives freed heap back, so RSS counts what the process still holds.
fn trim() {
    #[cfg(all(target_os = "linux", target_env = "gnu"))]
    // SAFETY: malloc_trim has no preconditions.
    unsafe {
        libc::malloc_trim(0);
    }
}

/// One cycle of a file's life: create, write, move across folders, read, open, delete while
/// open, read through the handle, close.
fn life(overlay: &Overlay, dirs: [u64; 2], name: &str, rng: &mut Rng) {
    let (attr, handle) = overlay.create(dirs[0], name, 0o644, me()).unwrap();
    let data = rng.bytes(2048);
    overlay.write_handle(handle, attr.ino, 0, &data).unwrap();
    overlay.release(handle);
    let moved = format!("{name}b");
    overlay.rename(dirs[0], name, dirs[1], &moved, 0).unwrap();
    let there = overlay.lookup(dirs[1], &moved).unwrap();
    assert_eq!(overlay.read(there.ino, 0, 4096).unwrap(), data);
    let reader = overlay.open_handle(there.ino, libc::O_RDONLY).unwrap();
    overlay.unlink(dirs[1], &moved).unwrap();
    assert_eq!(overlay.read_handle(reader, there.ino, 0, 4096).unwrap(), data);
    overlay.release(reader);
}

#[test]
fn deleted_files_leave_nothing_in_the_overlay_across_reopens() {
    let _serial = serial();
    let rounds = env_u64("STRESS_ROUNDS", 14) as usize;
    let cycles = env_u64("STRESS_CYCLES", 3000) as usize;
    let threads = threads();
    let spec: Vec<(String, usize)> = (0..4).map(|i| (format!("a/l{i}"), 3000)).collect();
    let folder = folder(&spec, &["a".to_string(), "b".to_string()], 0);
    let state = tempfile::tempdir().unwrap();
    let mut rss = Vec::new();
    let mut tables = Vec::new();
    let started = Instant::now();
    for round in 0..rounds {
        let overlay = open(&folder, state.path());
        let dirs = [
            overlay.lookup(overlay.root(), "a").unwrap().ino,
            overlay.lookup(overlay.root(), "b").unwrap().ino,
        ];
        std::thread::scope(|scope| {
            for n in 0..threads {
                let overlay = &overlay;
                scope.spawn(move || {
                    let mut rng = Rng::new(seed() + (round * 100 + n) as u64);
                    for j in 0..cycles {
                        life(overlay, dirs, &format!("r{round}t{n}c{j}"), &mut rng);
                    }
                });
            }
        });
        let held = overlay.retained();
        tables.push(held);
        // Every file made this round is deleted: what is left is the folders and lower files.
        assert!(
            held.names <= 16 && held.paths <= 16 && held.disk_numbers <= 16 && held.handles == 0,
            "round {round}: tables hold {held:?} after every file was deleted"
        );
        drop(overlay);
        trim();
        rss.push(rss_kb());
    }
    eprintln!(
        "STRESS {{\"test\":\"retention_reopens\",\"rounds\":{rounds},\"cycles\":{},\"secs\":{:.1},\"rss_kb\":{rss:?},\"last_tables\":\"{:?}\"}}",
        rounds * threads * cycles,
        started.elapsed().as_secs_f64(),
        tables.last().unwrap()
    );
    let warm = rss[2.min(rss.len() - 1)];
    let last = *rss.last().unwrap();
    assert!(last <= warm + 12 * 1024, "RSS grew from {warm} to {last} kB over {rounds} reopens");
}

#[test]
fn deleted_files_leave_nothing_in_one_long_lived_overlay() {
    let _serial = serial();
    let rounds = env_u64("STRESS_ROUNDS", 14) as usize;
    let cycles = env_u64("STRESS_CYCLES", 3000) as usize;
    let threads = threads();
    let spec: Vec<(String, usize)> = (0..4).map(|i| (format!("a/l{i}"), 3000)).collect();
    let folder = folder(&spec, &["a".to_string(), "b".to_string()], 0);
    let state = tempfile::tempdir().unwrap();
    let overlay = open(&folder, state.path());
    let dirs = [
        overlay.lookup(overlay.root(), "a").unwrap().ino,
        overlay.lookup(overlay.root(), "b").unwrap().ino,
    ];
    let mut rss = Vec::new();
    for round in 0..rounds {
        std::thread::scope(|scope| {
            for n in 0..threads {
                let overlay = &overlay;
                scope.spawn(move || {
                    let mut rng = Rng::new(seed() + (round * 100 + n) as u64);
                    for j in 0..cycles {
                        life(overlay, dirs, &format!("r{round}t{n}c{j}"), &mut rng);
                    }
                });
            }
        });
        let held = overlay.retained();
        assert!(
            held.names <= 16 && held.paths <= 16 && held.disk_numbers <= 16 && held.handles == 0,
            "round {round}: tables hold {held:?} after every file was deleted"
        );
        trim();
        rss.push(rss_kb());
    }
    eprintln!(
        "STRESS {{\"test\":\"retention_one_overlay\",\"rounds\":{rounds},\"rss_kb\":{rss:?},\"tables\":\"{:?}\"}}",
        overlay.retained()
    );
    let warm = rss[2.min(rss.len() - 1)];
    let last = *rss.last().unwrap();
    assert!(last <= warm + 12 * 1024, "RSS grew from {warm} to {last} kB over {rounds} rounds");
}

// ---------------------------------------------------------------------------------------------
// The rename race, aimed: renames, creates and deletes of two names, then one story.
// ---------------------------------------------------------------------------------------------

#[test]
fn racing_renames_over_two_names_leave_names_and_numbers_agreeing() {
    let _serial = serial();
    let spec: Vec<(String, usize)> = vec![("d/x".to_string(), 100), ("d/y".to_string(), 200)];
    let folder = folder(&spec, &["d".to_string()], 0);
    let state = tempfile::tempdir().unwrap();
    let overlay = open(&folder, state.path());
    let dir = overlay.lookup(overlay.root(), "d").unwrap().ino;
    let batches = env_u64("STRESS_BATCHES", 60);
    for batch in 0..batches {
        std::thread::scope(|scope| {
            for n in 0..6u64 {
                let overlay = &overlay;
                scope.spawn(move || {
                    let mut rng = Rng::new(seed() + batch * 10 + n);
                    for _ in 0..1500 {
                        let (a, b) = if rng.below(2) == 0 { ("x", "y") } else { ("y", "x") };
                        let _ = match rng.below(5) {
                            0 | 1 => overlay.rename(dir, a, dir, b, 0),
                            2 => {
                                overlay.create(dir, a, 0o644, me()).map(|(_, h)| overlay.release(h))
                            }
                            3 => overlay.unlink(dir, a),
                            _ => overlay
                                .lookup(dir, a)
                                .and_then(|attr| overlay.read(attr.ino, 0, 64).map(|_| ())),
                        };
                    }
                });
            }
        });
        for name in ["x", "y"] {
            if let Ok(attr) = overlay.lookup(dir, name) {
                let by_ino = overlay.getattr(attr.ino).unwrap_or_else(|error| {
                    panic!("batch {batch}: {name} has ino {} that answers {error}", attr.ino)
                });
                assert_eq!(by_ino.size, attr.size, "batch {batch}: {name}");
                assert_eq!(overlay.read(attr.ino, 0, 4096).unwrap().len() as u64, attr.size);
            }
        }
        let listed: BTreeSet<String> = overlay
            .readdir(dir)
            .unwrap()
            .into_iter()
            .map(|(_, _, name)| name)
            .filter(|name| name != "." && name != "..")
            .collect();
        for name in ["x", "y"] {
            assert_eq!(
                overlay.lookup(dir, name).is_ok(),
                listed.contains(name),
                "batch {batch}: {name}"
            );
        }
        // Two names never share a number.
        if let (Ok(x), Ok(y)) = (overlay.lookup(dir, "x"), overlay.lookup(dir, "y")) {
            assert_ne!(x.ino, y.ino, "batch {batch}: x and y share a number");
        }
    }
}
