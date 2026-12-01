use std::collections::HashMap;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use anyhow::Result;
use cmux_auto_session::chunks::name_of;
use cmux_sync::two_way::Tree;

use super::engine::Engine;
use super::file_key;
use super::local::key_of;
use super::remote::{Listing, Put, Remote};

/// Writes on either side while a round runs (the agent on the machine, the person on the laptop).
type Meddle = Arc<Mutex<dyn FnMut(&str) + Send>>;

/// A machine's folder that is a folder here.
struct DirRemote {
    dir: PathBuf,
    meddle: Option<Meddle>,
}

impl DirRemote {
    fn new(dir: PathBuf) -> Self {
        DirRemote { dir, meddle: None }
    }
    fn poke(&self, at: &str) {
        if let Some(m) = &self.meddle {
            (m.lock().unwrap_or_else(PoisonError::into_inner))(at);
        }
    }
}

fn walk(root: &Path, dir: &Path, out: &mut Vec<String>) {
    let Ok(read) = std::fs::read_dir(dir) else { return };
    for e in read.flatten() {
        let p = e.path();
        if p.is_dir() {
            walk(root, &p, out);
        } else if let Ok(rel) = p.strip_prefix(root) {
            out.push(rel.to_string_lossy().into_owned());
        }
    }
}

impl Remote for DirRemote {
    async fn list(&self) -> Result<Listing> {
        let mut names = Vec::new();
        walk(&self.dir, &self.dir, &mut names);
        let mut tree = Tree::new();
        for n in names {
            let b = std::fs::read(self.dir.join(&n))?;
            let x = std::fs::metadata(self.dir.join(&n))?.permissions().mode() & 0o100 != 0;
            tree.insert(n, file_key(&name_of(&b), x));
        }
        self.poke("list");
        Ok(Listing { sig: format!("{tree:?}"), tree, missing: false, git: false })
    }
    async fn read(&self, paths: &[String]) -> Result<HashMap<String, Vec<u8>>> {
        let out = paths
            .iter()
            .filter_map(|p| Some((p.clone(), std::fs::read(self.dir.join(p)).ok()?)))
            .collect();
        self.poke("read");
        Ok(out)
    }
    async fn apply(&self, ops: &[Put]) -> Result<Vec<String>> {
        self.poke("apply");
        let mut skipped = Vec::new();
        for op in ops {
            if key_of(&self.dir, op.path()).as_deref() != op.expect() {
                skipped.push(op.path().to_owned());
                continue;
            }
            match op {
                Put::Write { path, bytes, executable, .. } => {
                    let f = self.dir.join(path);
                    std::fs::create_dir_all(f.parent().unwrap())?;
                    std::fs::write(&f, bytes)?;
                    std::fs::set_permissions(
                        &f,
                        std::fs::Permissions::from_mode(if *executable { 0o755 } else { 0o644 }),
                    )?;
                }
                Put::Delete { path, .. } => {
                    let _ = std::fs::remove_file(self.dir.join(path));
                }
            }
        }
        Ok(skipped)
    }
    async fn wait(&self, _sig: &str, _secs: u64) -> Result<bool> {
        Ok(false)
    }
}

struct Pair {
    _a: tempfile::TempDir,
    _b: tempfile::TempDir,
    _s: tempfile::TempDir,
    here: PathBuf,
    there: PathBuf,
    state: PathBuf,
    engine: Engine<DirRemote>,
}

fn pair() -> Pair {
    let (a, b, s) =
        (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (here, there) = (a.path().to_owned(), b.path().to_owned());
    let state = s.path().join("synced.json");
    let engine = Engine::new(&here, Some(state.clone()), DirRemote::new(there.clone()));
    Pair { _a: a, _b: b, _s: s, here, there, state, engine }
}

fn put(root: &Path, rel: &str, text: &str) {
    let f = root.join(rel);
    std::fs::create_dir_all(f.parent().unwrap()).unwrap();
    std::fs::write(f, text).unwrap();
}

fn get(root: &Path, rel: &str) -> Option<String> {
    std::fs::read_to_string(root.join(rel)).ok()
}

#[tokio::test]
async fn an_edit_on_either_side_reaches_the_other() {
    let mut p = pair();
    put(&p.here, "a.txt", "one");
    put(&p.there, "b.txt", "two");
    let out = p.engine.round().await.unwrap();
    assert_eq!((out.pulled, out.pushed), (1, 1));
    assert_eq!(get(&p.there, "a.txt").as_deref(), Some("one"));
    assert_eq!(get(&p.here, "b.txt").as_deref(), Some("two"));
    // Nothing more to do.
    assert!(!p.engine.round().await.unwrap().moved());
    put(&p.there, "b.txt", "three");
    put(&p.here, "sub/dir/c.txt", "four");
    p.engine.round().await.unwrap();
    assert_eq!(get(&p.here, "b.txt").as_deref(), Some("three"));
    assert_eq!(get(&p.there, "sub/dir/c.txt").as_deref(), Some("four"));
}

#[tokio::test]
async fn a_delete_reaches_the_other_side() {
    let mut p = pair();
    put(&p.here, "a.txt", "one");
    p.engine.round().await.unwrap();
    std::fs::remove_file(p.here.join("a.txt")).unwrap();
    put(&p.here, "keep.txt", "k");
    p.engine.round().await.unwrap();
    assert_eq!(get(&p.there, "a.txt"), None);
    assert_eq!(get(&p.there, "keep.txt").as_deref(), Some("k"));
}

#[tokio::test]
async fn two_edits_keep_both() {
    let mut p = pair();
    put(&p.here, "a.txt", "base");
    p.engine.round().await.unwrap();
    put(&p.here, "a.txt", "mine");
    put(&p.there, "a.txt", "theirs");
    let out = p.engine.round().await.unwrap();
    assert_eq!(out.conflicts, vec!["a.txt".to_owned()]);
    for root in [&p.here, &p.there] {
        assert_eq!(get(root, "a.txt").as_deref(), Some("theirs"));
        assert_eq!(get(root, "a.txt.cmux-sync-conflict").as_deref(), Some("mine"));
    }
}

#[tokio::test]
async fn an_edit_beats_a_delete() {
    let mut p = pair();
    put(&p.here, "a.txt", "base");
    p.engine.round().await.unwrap();
    std::fs::remove_file(p.here.join("a.txt")).unwrap();
    put(&p.here, "other.txt", "x");
    put(&p.there, "a.txt", "edited");
    p.engine.round().await.unwrap();
    assert_eq!(get(&p.here, "a.txt").as_deref(), Some("edited"));
    assert_eq!(get(&p.there, "a.txt").as_deref(), Some("edited"));
}

#[tokio::test]
async fn a_wiped_side_deletes_nothing() {
    let mut p = pair();
    put(&p.here, "a.txt", "one");
    put(&p.here, "b.txt", "two");
    p.engine.round().await.unwrap();
    std::fs::remove_file(p.there.join("a.txt")).unwrap();
    std::fs::remove_file(p.there.join("b.txt")).unwrap();
    assert!(p.engine.round().await.is_err());
    assert_eq!(get(&p.here, "a.txt").as_deref(), Some("one"));
}

#[tokio::test]
async fn the_exec_bit_moves() {
    let mut p = pair();
    put(&p.here, "run.sh", "#!/bin/sh\n");
    std::fs::set_permissions(p.here.join("run.sh"), std::fs::Permissions::from_mode(0o755))
        .unwrap();
    p.engine.round().await.unwrap();
    let mode = std::fs::metadata(p.there.join("run.sh")).unwrap().permissions().mode();
    assert_ne!(mode & 0o100, 0);
}

#[tokio::test]
async fn the_agreed_tree_survives_a_restart() {
    let mut p = pair();
    put(&p.here, "a.txt", "one");
    p.engine.round().await.unwrap();
    assert!(p.state.exists());
    // A new engine knows a.txt was agreed: its removal on the machine is a delete here, not a
    // conflict file.
    let mut again = Engine::new(&p.here, Some(p.state.clone()), DirRemote::new(p.there.clone()));
    std::fs::remove_file(p.there.join("a.txt")).unwrap();
    put(&p.there, "z.txt", "z");
    again.round().await.unwrap();
    assert_eq!(get(&p.here, "a.txt"), None);
    assert_eq!(get(&p.here, "z.txt").as_deref(), Some("z"));
}

#[tokio::test]
async fn a_lost_base_makes_conflict_files_never_a_loss() {
    let mut p = pair();
    put(&p.here, "a.txt", "mine");
    put(&p.there, "a.txt", "theirs");
    p.engine.round().await.unwrap();
    let mut seen =
        vec![get(&p.here, "a.txt").unwrap(), get(&p.here, "a.txt.cmux-sync-conflict").unwrap()];
    seen.sort();
    assert_eq!(seen, vec!["mine".to_owned(), "theirs".to_owned()]);
}

#[test]
fn paths_that_leave_the_folder_are_refused() {
    let root = Path::new("/tmp/x");
    for bad in ["../x", "/etc/passwd", "a/../b", ".git/config", "a/.git/hooks/x", "", "a//b"] {
        assert!(!super::local::keep_path(root, bad, false), "{bad}");
    }
    assert!(super::local::keep_path(root, "src/main.rs", false));
}

#[test]
fn the_machine_scripts_parse_what_they_print() {
    use super::remote::{parse_list, parse_read, shq};
    let out = "@@t 1700000000.5\n@@git\n@@sig abc\n@@stat\n81a4 3 1700000000.000000000 a b.txt\n41ed 4096 1.0 dir\n@@hash\n\
               2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e886266e7ae  a b.txt\n@@ok\n";
    let p = parse_list(out);
    assert!(p.ok && p.git && !p.missing);
    assert_eq!(p.sig, "abc");
    assert_eq!(p.stats.len(), 2);
    assert_eq!(p.stats[0].3, "a b.txt");
    assert_eq!(p.hashes.len(), 1);
    assert!(parse_list("@@nodir\n").missing);
    assert_eq!(parse_read("a.txt\taGk=\n@@ok\n").unwrap().get("a.txt").unwrap(), b"hi");
    assert_eq!(shq("it's"), "'it'\\''s'");
}

#[tokio::test]
async fn a_second_conflict_keeps_the_first_copy() {
    let mut p = pair();
    put(&p.here, "a.txt", "base");
    p.engine.round().await.unwrap();
    put(&p.here, "a.txt", "mine 1");
    put(&p.there, "a.txt", "theirs 1");
    p.engine.round().await.unwrap();
    put(&p.here, "a.txt", "mine 2");
    put(&p.there, "a.txt", "theirs 2");
    p.engine.round().await.unwrap();
    for root in [&p.here, &p.there] {
        assert_eq!(get(root, "a.txt").as_deref(), Some("theirs 2"));
        assert_eq!(get(root, "a.txt.cmux-sync-conflict").as_deref(), Some("mine 1"));
        assert_eq!(get(root, "a.txt.cmux-sync-conflict-2").as_deref(), Some("mine 2"));
    }
}

#[tokio::test]
async fn a_machine_write_during_the_round_is_not_written_over() {
    let mut p = pair();
    put(&p.here, "a.txt", "base");
    p.engine.round().await.unwrap();
    put(&p.here, "a.txt", "laptop");
    let there = p.there.clone();
    let once = Arc::new(Mutex::new(false));
    p.engine.remote.meddle = Some(Arc::new(Mutex::new(move |at: &str| {
        let mut done = once.lock().unwrap_or_else(PoisonError::into_inner);
        if at == "apply" && !*done {
            *done = true;
            put(&there, "a.txt", "agent");
        }
    })));
    let out = p.engine.round().await.unwrap();
    assert_eq!(out.deferred, 1);
    assert_eq!(get(&p.there, "a.txt").as_deref(), Some("agent"));
    p.engine.remote.meddle = None;
    p.engine.round().await.unwrap();
    for root in [&p.here, &p.there] {
        assert_eq!(get(root, "a.txt").as_deref(), Some("agent"));
        assert_eq!(get(root, "a.txt.cmux-sync-conflict").as_deref(), Some("laptop"));
    }
}

#[test]
fn a_laptop_write_during_the_round_is_not_written_over() {
    let dir = tempfile::tempdir().unwrap();
    put(dir.path(), "a.txt", "seen");
    let seen = key_of(dir.path(), "a.txt");
    put(dir.path(), "a.txt", "typed meanwhile");
    assert!(super::local::write(dir.path(), "a.txt", b"synced", false, seen.as_deref()).is_err());
    assert!(super::local::remove(dir.path(), "a.txt", seen.as_deref()).is_err());
    assert_eq!(get(dir.path(), "a.txt").as_deref(), Some("typed meanwhile"));
    // No temporary file is left behind.
    let mut names = Vec::new();
    walk(dir.path(), dir.path(), &mut names);
    assert_eq!(names, vec!["a.txt".to_owned()]);
}

/// Every version either writer made and nobody wrote over by hand is somewhere in the end.
struct Writers {
    seed: u64,
    n: u64,
    here: PathBuf,
    there: PathBuf,
    /// Each version written, and whether a writer later wrote over it (having seen it).
    versions: HashMap<String, bool>,
}

impl Writers {
    fn next(&mut self) -> u64 {
        self.seed = self.seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        self.seed >> 33
    }
    fn write(&mut self) {
        const PATHS: [&str; 3] = ["a.txt", "b.txt", "d/c.txt"];
        let laptop = self.next() % 2 == 0;
        let path = PATHS[(self.next() % 3) as usize];
        let root = if laptop { self.here.clone() } else { self.there.clone() };
        if let Some(old) = get(&root, path) {
            self.versions.insert(old, true);
        }
        self.n += 1;
        let text = format!(
            "{}{}{}",
            if laptop { "L" } else { "M" },
            self.n,
            "~".repeat((self.next() % 5) as usize)
        );
        put(&root, path, &text);
        self.versions.insert(text, false);
    }
}

#[tokio::test]
async fn two_writers_at_random_lose_nothing() {
    for seed in 0..150u64 {
        let mut p = pair();
        let writers = Arc::new(Mutex::new(Writers {
            seed,
            n: 0,
            here: p.here.clone(),
            there: p.there.clone(),
            versions: HashMap::new(),
        }));
        let w = writers.clone();
        p.engine.remote.meddle = Some(Arc::new(Mutex::new(move |_: &str| {
            let mut w = w.lock().unwrap_or_else(PoisonError::into_inner);
            if w.next() % 3 == 0 {
                w.write();
            }
        })));
        for _ in 0..25 {
            let burst = writers.lock().unwrap_or_else(PoisonError::into_inner).next() % 3;
            for _ in 0..burst {
                writers.lock().unwrap_or_else(PoisonError::into_inner).write();
            }
            p.engine.round().await.unwrap();
        }
        p.engine.remote.meddle = None;
        let mut quiet = false;
        for _ in 0..20 {
            if !p.engine.round().await.unwrap().moved() {
                quiet = true;
                break;
            }
        }
        assert!(quiet, "seed {seed}: the sides never settled");
        let (mut a, mut b) = (Vec::new(), Vec::new());
        walk(&p.here, &p.here, &mut a);
        walk(&p.there, &p.there, &mut b);
        a.sort();
        b.sort();
        assert_eq!(a, b, "seed {seed}");
        let have: Vec<String> = a.iter().map(|n| get(&p.here, n).unwrap()).collect();
        for n in &a {
            assert_eq!(get(&p.here, n), get(&p.there, n), "seed {seed}: {n}");
        }
        for (text, over) in &writers.lock().unwrap_or_else(PoisonError::into_inner).versions {
            assert!(*over || have.contains(text), "seed {seed}: lost {text}; have {have:?}");
        }
    }
}
