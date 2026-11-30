use std::collections::HashMap;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};

use anyhow::Result;
use cmux_auto_session::chunks::name_of;
use cmux_sync::two_way::Tree;

use super::engine::Engine;
use super::file_key;
use super::remote::{Listing, Put, Remote};

/// A machine's folder that is a folder here.
struct DirRemote(PathBuf);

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
        walk(&self.0, &self.0, &mut names);
        let mut tree = Tree::new();
        for n in names {
            let b = std::fs::read(self.0.join(&n))?;
            let x = std::fs::metadata(self.0.join(&n))?.permissions().mode() & 0o100 != 0;
            tree.insert(n, file_key(&name_of(&b), x));
        }
        Ok(Listing { sig: format!("{tree:?}"), tree, missing: false, git: false })
    }
    async fn read(&self, paths: &[String]) -> Result<HashMap<String, Vec<u8>>> {
        Ok(paths
            .iter()
            .filter_map(|p| Some((p.clone(), std::fs::read(self.0.join(p)).ok()?)))
            .collect())
    }
    async fn apply(&self, ops: &[Put]) -> Result<()> {
        for op in ops {
            match op {
                Put::Write { path, bytes, executable } => {
                    let f = self.0.join(path);
                    std::fs::create_dir_all(f.parent().unwrap())?;
                    std::fs::write(&f, bytes)?;
                    std::fs::set_permissions(
                        &f,
                        std::fs::Permissions::from_mode(if *executable { 0o755 } else { 0o644 }),
                    )?;
                }
                Put::Delete { path } => {
                    let _ = std::fs::remove_file(self.0.join(path));
                }
            }
        }
        Ok(())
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
    let engine = Engine::new(&here, Some(state.clone()), DirRemote(there.clone()));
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
    let mut again = Engine::new(&p.here, Some(p.state.clone()), DirRemote(p.there.clone()));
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
