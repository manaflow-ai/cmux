//! Inode numbers stay resolvable through churn: every name a listing hands out answers
//! `getattr`, and every folder it lists opens and lists (a stale number made `scripts/ci` list
//! but fail opendir with ENOENT, so git saw its 1264 files deleted).

use super::tests::Fake;
use super::*;
use crate::manifest::Item;

fn me() -> Who {
    // SAFETY: getuid and getgid have no preconditions.
    unsafe { Who { uid: libc::getuid(), gid: libc::getgid() } }
}

fn manifest() -> (Arc<Manifest>, Arc<Fake>) {
    let paths = ["a/x.py", "a/y.py", "a/sub/z.py", "b/w.py", "top.txt"];
    let items = paths
        .iter()
        .map(|path| Item {
            path: (*path).into(),
            kind: Kind::File,
            mode: 0o644,
            size: 3,
            mtime_ns: 1_700_000_000_000_000_000,
            link: None,
        })
        .collect();
    let manifest = Arc::new(Manifest::build(1, items).unwrap());
    let mut fake = Fake::default();
    for path in paths {
        fake.bytes.insert(manifest.resolve(path).unwrap(), b"abc".to_vec());
    }
    (manifest, Arc::new(fake))
}

/// Walks the tree: every listed name answers getattr, every folder opens and lists.
fn check(overlay: &Overlay, step: &str) {
    let mut folders = vec![(overlay.root(), String::new())];
    while let Some((ino, path)) = folders.pop() {
        let handle = overlay
            .open_handle(ino, libc::O_RDONLY | libc::O_DIRECTORY)
            .unwrap_or_else(|errno| panic!("after {step}: opendir {path:?} (ino {ino}): {errno}"));
        overlay.release(handle);
        let listed = overlay
            .readdir(ino)
            .unwrap_or_else(|errno| panic!("after {step}: readdir {path:?}: {errno}"));
        for (child, kind, name) in listed {
            let at = if path.is_empty() { name.clone() } else { format!("{path}/{name}") };
            let looked = overlay
                .lookup(ino, &name)
                .unwrap_or_else(|errno| panic!("after {step}: lookup {at:?}: {errno}"));
            assert_eq!(looked.ino, child, "after {step}: {at:?} lists one number, looks up another");
            overlay
                .getattr(child)
                .unwrap_or_else(|errno| panic!("after {step}: getattr {at:?} (ino {child}): {errno}"));
            if kind == Type::Dir {
                folders.push((child, at));
            }
        }
    }
}

fn ino_of_path(overlay: &Overlay, path: &str) -> Result<u64, i32> {
    let mut ino = overlay.root();
    for name in path.split('/').filter(|name| !name.is_empty()) {
        ino = overlay.lookup(ino, name)?.ino;
    }
    Ok(ino)
}

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }

    fn pick<'a>(&mut self, from: &[&'a str]) -> &'a str {
        from[(self.next() % from.len() as u64) as usize]
    }
}

const FOLDERS: [&str; 6] = ["", "a", "a/sub", "b", "a/__pycache__", "new"];
const NAMES: [&str; 6] = ["x.py", "y.py", "t1", "t2", "z.py", "__pycache__"];

/// One random operation; errors are fine (EEXIST, ENOTEMPTY, ...), broken numbers are not.
fn step(overlay: &Overlay, rng: &mut Rng) -> String {
    let folder = rng.pick(&FOLDERS);
    let name = rng.pick(&NAMES);
    let path = if folder.is_empty() { name.to_owned() } else { format!("{folder}/{name}") };
    let Ok(parent) = ino_of_path(overlay, folder) else { return format!("skip {path}") };
    match rng.next() % 7 {
        0 => {
            if let Ok((attr, handle)) = overlay.create(parent, name, 0o644, me()) {
                let _ = overlay.write_handle(handle, attr.ino, 0, b"new");
                overlay.release(handle);
            }
            format!("create {path}")
        }
        1 => {
            let _ = overlay.mkdir(parent, name, 0o755, me());
            format!("mkdir {path}")
        }
        2 => {
            let _ = overlay.unlink(parent, name);
            format!("unlink {path}")
        }
        3 => {
            let _ = overlay.rmdir(parent, name);
            format!("rmdir {path}")
        }
        4 | 5 => {
            // A pyc-style write: a temporary name renamed over the target.
            let to = rng.pick(&FOLDERS);
            let to_name = rng.pick(&NAMES);
            let Ok(to_parent) = ino_of_path(overlay, to) else { return format!("skip {to}") };
            let _ = overlay.rename(parent, name, to_parent, to_name, 0);
            format!("rename {path} -> {to}/{to_name}")
        }
        _ => {
            let to = rng.pick(&FOLDERS);
            let to_name = rng.pick(&NAMES);
            let (Ok(ino), Ok(to_parent)) = (ino_of_path(overlay, &path), ino_of_path(overlay, to))
            else {
                return format!("skip link {path}");
            };
            let _ = overlay.link(ino, to_parent, to_name);
            format!("link {path} -> {to}/{to_name}")
        }
    }
}

#[test]
fn numbers_stay_resolvable_through_random_churn() {
    for seed in 1..=200u64 {
        let (manifest, fake) = manifest();
        let dir = tempfile::tempdir().unwrap();
        let overlay =
            Overlay::open(manifest.clone(), dir.path(), fake.clone(), (me().uid, me().gid)).unwrap();
        let mut rng = Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
        let mut log = Vec::new();
        for _ in 0..300 {
            log.push(step(&overlay, &mut rng));
            let tail = log[log.len().saturating_sub(12)..].join("; ");
            check(&overlay, &format!("seed {seed}: ...{tail}"));
        }
    }
}
