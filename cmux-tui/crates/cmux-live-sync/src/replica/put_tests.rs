//! A save at each point between two steps of a write and of a delete, on each kind of disk. The save
//! is made by a hook at that point, so every case happens every time: nothing here waits or races.

use std::cell::RefCell;
use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};

use super::put::Gap;
use super::{Outcome, Replica, TMP_MARK, hash_of};
use crate::names::disk::{self, Kind};

type Hook = Box<dyn FnMut(Gap, &Path)>;

thread_local! {
    static HOOK: RefCell<Option<Hook>> = const { RefCell::new(None) };
}

pub(super) fn gap(at: Gap, path: &Path) {
    // Out of its place while it runs: a hook that saves must not meet itself.
    let hook = HOOK.with_borrow_mut(Option::take);
    if let Some(mut hook) = hook {
        hook(at, path);
        HOOK.set(Some(hook));
    }
}

const KINDS: [Kind; 3] = [Kind::Swaps, Kind::NoSwap, Kind::NoLinks];
const OLD: &[u8] = b"the synced text\n";
const REMOTE: &[u8] = b"the other side's edit\n";

fn state(bytes: &[u8]) -> String {
    hash_of(bytes, false, false)
}

/// An editor's save: a new file under the path's name.
fn save(path: &Path, text: &str) {
    let new = path.with_file_name("editor's own new file");
    fs::write(&new, text).unwrap();
    fs::rename(&new, path).unwrap();
}

struct Folder {
    dir: tempfile::TempDir,
    replica: Replica,
    file: PathBuf,
}

/// A synced folder on a disk of `kind` whose `f` holds [`OLD`], with `saves` made at their points.
fn folder(kind: Kind, saves: &[(Gap, &'static str)]) -> Folder {
    disk::set(kind);
    let dir = tempfile::tempdir().unwrap();
    let mut replica = Replica::new(dir.path()).unwrap();
    let file = replica.root().join("f");
    fs::write(&file, OLD).unwrap();
    replica.full_scan();
    let saves = saves.to_vec();
    HOOK.set(Some(Box::new(move |at, path| {
        for (_, text) in saves.iter().filter(|(when, _)| *when == at) {
            save(path, text);
        }
    })));
    Folder { dir, replica, file }
}

impl Folder {
    fn write(&mut self) -> Outcome {
        self.replica.write("f", Some(&state(OLD)), &state(REMOTE), REMOTE)
    }

    fn text(&self) -> String {
        fs::read_to_string(&self.file).unwrap()
    }

    /// Every file's text in the folder but `f`'s: the conflict copies. No temporary file may be left.
    fn beside(&self) -> Vec<String> {
        let mut texts = vec![];
        for entry in fs::read_dir(self.dir.path()).unwrap() {
            let entry = entry.unwrap();
            let name = entry.file_name().into_string().unwrap();
            assert!(!name.starts_with(TMP_MARK), "left behind: {name}");
            if name != "f" {
                assert!(name.starts_with("f.cmux-sync-conflict"), "{name}");
                texts.push(fs::read_to_string(entry.path()).unwrap());
            }
        }
        texts.sort();
        texts
    }
}

fn changed_to(text: &str) -> Outcome {
    Outcome::Changed(Some(state(text.as_bytes())))
}

#[test]
fn a_write_nobody_disturbs_lands_and_leaves_nothing_behind() {
    for kind in KINDS {
        let mut f = folder(kind, &[]);
        assert_eq!(f.write(), Outcome::Done, "{kind:?}");
        assert_eq!(f.text().as_bytes(), REMOTE, "{kind:?}");
        assert!(f.beside().is_empty(), "{kind:?}");
        assert!(f.replica.full_scan().is_empty(), "{kind:?}");
        assert_eq!(f.replica.delete("f", &state(REMOTE)), Outcome::Done, "{kind:?}");
        assert!(!f.file.exists() && f.beside().is_empty(), "{kind:?}");
    }
}

#[test]
fn a_save_between_the_check_and_the_write_stays() {
    for kind in KINDS {
        let mut f = folder(kind, &[(Gap::Checked, "a save")]);
        assert_eq!(f.write(), changed_to("a save"), "{kind:?}");
        assert_eq!(f.text(), "a save", "{kind:?}");
        assert!(f.beside().is_empty(), "{kind:?}");
    }
}

/// The newer save gets the path, the one before it stays beside it as a conflict copy.
#[test]
fn a_second_save_while_the_first_goes_back_loses_neither() {
    for kind in KINDS {
        for second in [Gap::Taken, Gap::PutBack] {
            let mut f = folder(kind, &[(Gap::Checked, "first save"), (second, "second save")]);
            assert_eq!(f.write(), changed_to("second save"), "{kind:?} {second:?}");
            assert_eq!(f.text(), "second save", "{kind:?} {second:?}");
            assert_eq!(f.beside(), ["first save"], "{kind:?} {second:?}");
        }
    }
}

#[test]
fn a_save_after_the_old_file_was_taken_out_stays() {
    for kind in KINDS {
        let mut f = folder(kind, &[(Gap::Taken, "a save")]);
        let out = f.write();
        // With a swap the round's file was at the path already and the save came after it; without
        // one the save took the free name first. Either way it is what the path holds.
        let want = if kind == Kind::Swaps { Outcome::Done } else { changed_to("a save") };
        assert_eq!(out, want, "{kind:?}");
        assert_eq!(f.text(), "a save", "{kind:?}");
        assert!(f.beside().is_empty(), "{kind:?}");
        f.replica.full_scan();
        assert_eq!(f.replica.get("f"), Some(&state(b"a save")), "{kind:?}");
    }
}

#[test]
fn a_save_before_the_stat_is_not_taken_for_the_rounds_own_file() {
    for kind in KINDS {
        let mut f = folder(kind, &[(Gap::Landed, "a save")]);
        assert_eq!(f.write(), Outcome::Done, "{kind:?}");
        assert!(f.replica.full_scan().contains("f"), "{kind:?}: the save goes unreported");
        assert_eq!(f.replica.get("f"), Some(&state(b"a save")), "{kind:?}");
        // The other side's next edit does not know of the save: it must not go over it.
        let next = f.replica.write("f", Some(&state(REMOTE)), &state(b"next"), b"next");
        assert_eq!(next, changed_to("a save"), "{kind:?}");
        assert_eq!(f.text(), "a save", "{kind:?}");
    }
}

#[test]
fn a_save_at_any_point_of_a_delete_stays() {
    for kind in KINDS {
        for at in [Gap::Checked, Gap::Taken] {
            let mut f = folder(kind, &[(at, "a save")]);
            let out = f.replica.delete("f", &state(OLD));
            let want = if at == Gap::Checked { changed_to("a save") } else { Outcome::Done };
            assert_eq!(out, want, "{kind:?} {at:?}");
            assert_eq!(f.text(), "a save", "{kind:?} {at:?}");
            assert!(f.beside().is_empty(), "{kind:?} {at:?}");
            f.replica.full_scan();
            assert_eq!(f.replica.get("f"), Some(&state(b"a save")), "{kind:?} {at:?}");
        }
        for second in [Gap::Taken, Gap::PutBack] {
            let mut f = folder(kind, &[(Gap::Checked, "first save"), (second, "second save")]);
            let out = f.replica.delete("f", &state(OLD));
            assert_eq!(out, changed_to("second save"), "{kind:?} {second:?}");
            assert_eq!(f.text(), "second save", "{kind:?} {second:?}");
            assert_eq!(f.beside(), ["first save"], "{kind:?} {second:?}");
        }
    }
}

#[test]
fn a_new_file_never_goes_over_one_made_meanwhile() {
    for kind in KINDS {
        let mut f = folder(kind, &[(Gap::Checked, "a save")]);
        fs::remove_file(&f.file).unwrap();
        let out = f.replica.write("f", None, &state(REMOTE), REMOTE);
        assert_eq!(out, changed_to("a save"), "{kind:?}");
        assert_eq!(f.text(), "a save", "{kind:?}");
        assert!(f.beside().is_empty(), "{kind:?}");
        fs::remove_file(&f.file).unwrap();
        fs::create_dir(&f.file).unwrap();
        HOOK.set(None);
        let out = f.replica.write("f", None, &state(REMOTE), REMOTE);
        assert!(matches!(out, Outcome::Failed(_)), "{kind:?}: {out:?}");
        assert!(f.file.is_dir() && f.beside().is_empty(), "{kind:?}");
    }
}

#[test]
fn a_file_deleted_meanwhile_is_not_made_again() {
    for kind in KINDS {
        let mut f = folder(kind, &[]);
        HOOK.set(Some(Box::new(|at, path| {
            if at == Gap::Checked {
                fs::remove_file(path).unwrap();
            }
        })));
        assert_eq!(f.write(), Outcome::Changed(None), "{kind:?}");
        assert!(!f.file.exists() && f.beside().is_empty(), "{kind:?}");
    }
}

/// A program that writes into the file itself, half of it before the file is taken out and half
/// after: the bytes follow the file back to its path.
#[test]
fn a_save_into_the_file_itself_arrives_whole() {
    for kind in KINDS {
        let mut f = folder(kind, &[]);
        let mut open = None;
        HOOK.set(Some(Box::new(move |at, path| match at {
            Gap::Checked => {
                let mut file = fs::File::create(path).unwrap();
                file.write_all(b"half, ").unwrap();
                open = Some(file);
            }
            Gap::Taken => open.take().unwrap().write_all(b"whole").unwrap(),
            Gap::PutBack | Gap::Landed => {}
        })));
        assert_eq!(f.write(), changed_to("half, whole"), "{kind:?}");
        assert_eq!(f.text(), "half, whole", "{kind:?}");
        assert!(f.beside().is_empty(), "{kind:?}");
    }
}

#[cfg(unix)]
#[test]
fn mode_owner_and_links_stay_as_a_rename_leaves_them() {
    use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _, symlink};
    for kind in KINDS {
        let mut f = folder(kind, &[]);
        // A private script with a second name elsewhere: the round's file is a new one with the round's
        // mode, and the second name keeps the old file.
        fs::set_permissions(&f.file, fs::Permissions::from_mode(0o700)).unwrap();
        fs::hard_link(&f.file, f.dir.path().join("f.cmux-sync-conflict second name")).unwrap();
        let old = fs::metadata(&f.file).unwrap();
        f.replica.full_scan();
        let exec = hash_of(REMOTE, false, true);
        let was = hash_of(OLD, false, true);
        assert_eq!(f.replica.write("f", Some(&was), &exec, REMOTE), Outcome::Done, "{kind:?}");
        let new = fs::metadata(&f.file).unwrap();
        assert_eq!(new.mode() & 0o7777, 0o755, "{kind:?}");
        assert_eq!((new.uid(), new.nlink()), (old.uid(), 1), "{kind:?}");
        assert_eq!(f.beside(), [String::from_utf8_lossy(OLD)], "{kind:?}");

        // A save that goes back is the same file: its private mode and its second name stay.
        let second = f.dir.path().join("f.cmux-sync-conflict second name");
        fs::remove_file(&f.file).unwrap();
        fs::hard_link(&second, &f.file).unwrap();
        f.replica.full_scan();
        HOOK.set(Some(Box::new(|at, path| {
            if at == Gap::Checked {
                fs::write(path, "a save").unwrap();
            }
        })));
        let out = f.replica.write("f", Some(&was), &exec, REMOTE);
        assert_eq!(out, Outcome::Changed(Some(hash_of(b"a save", false, true))), "{kind:?}");
        let back = fs::metadata(&f.file).unwrap();
        assert_eq!(back.mode() & 0o7777, 0o700, "{kind:?}");
        if kind != Kind::NoLinks {
            assert_eq!((back.ino(), back.nlink()), (old.ino(), 2), "{kind:?}");
        }

        // A symlink is replaced as a link: what it points to is left alone.
        let mut f = folder(kind, &[]);
        let target = f.dir.path().join("f.cmux-sync-conflict target");
        fs::write(&target, "pointed to").unwrap();
        symlink(&target, f.replica.root().join("l")).unwrap();
        f.replica.full_scan();
        let to = f.replica.get("l").unwrap().clone();
        let new = hash_of(b"f", true, false);
        assert_eq!(f.replica.write("l", Some(&to), &new, b"f"), Outcome::Done, "{kind:?}");
        assert_eq!(fs::read_link(f.replica.root().join("l")).unwrap(), Path::new("f"), "{kind:?}");
        fs::remove_file(f.replica.root().join("l")).unwrap();
        assert_eq!(f.beside(), ["pointed to"], "{kind:?}");
    }
}

/// The process dies right after the swap or the delete's rename, with someone's save still under the
/// temporary name. While it runs nobody touches that file; the first scan after it died offers it.
#[cfg(unix)]
#[test]
fn a_save_left_by_a_sync_that_died_is_offered_as_a_conflict_copy() {
    for deleting in [false, true] {
        let mut f = folder(Kind::Swaps, &[]);
        HOOK.set(Some(Box::new(|at, path| match at {
            Gap::Checked => save(path, "a save"),
            Gap::Taken => std::panic::panic_any("died here"),
            _ => {}
        })));
        if deleting {
            // A delete has no check of its own to save behind: the save is made first.
            save(&f.file, "a save");
        }
        let died = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| match deleting {
            false => f.write(),
            true => Outcome::Failed(f.replica.remove(&f.file, &state(OLD)).unwrap().to_string()),
        }));
        assert!(died.is_err());
        HOOK.set(None);

        let mut next = Replica::new(f.dir.path()).unwrap();
        next.full_scan();
        let left = leftover(&f).expect("its process runs: the file stays as it is");
        assert_eq!(fs::read_to_string(&left).unwrap(), "a save");

        let mut child = std::process::Command::new("true").spawn().unwrap();
        child.wait().unwrap();
        let name = left.file_name().unwrap().to_str().unwrap();
        let own = format!("{TMP_MARK}{}-", std::process::id());
        let dead = name.replace(&own, &format!("{TMP_MARK}{}-", child.id()));
        assert_ne!(name, dead);
        fs::rename(&left, left.with_file_name(dead)).unwrap();

        let mut next = Replica::new(f.dir.path()).unwrap();
        assert!(next.full_scan().contains("f.cmux-sync-conflict"), "deleting: {deleting}");
        assert_eq!(next.get("f.cmux-sync-conflict"), Some(&state(b"a save")));
        assert_eq!(f.beside(), ["a save"], "deleting: {deleting}");
    }
}

/// One that says what its path holds has nothing to offer: it goes, read first.
#[cfg(unix)]
#[test]
fn a_leftover_that_says_what_its_path_holds_goes() {
    let mut f = folder(Kind::Swaps, &[]);
    let mut child = std::process::Command::new("true").spawn().unwrap();
    child.wait().unwrap();
    fs::write(f.dir.path().join(format!("{TMP_MARK}{}-0-f", child.id())), OLD).unwrap();
    assert!(f.replica.full_scan().is_empty());
    assert!(f.beside().is_empty());
}

fn leftover(f: &Folder) -> Option<PathBuf> {
    let mut names = fs::read_dir(f.dir.path()).unwrap().map(|e| e.unwrap().path());
    names.find(|p| p.file_name().unwrap().to_str().unwrap().starts_with(TMP_MARK))
}
