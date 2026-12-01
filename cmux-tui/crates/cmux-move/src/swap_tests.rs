use super::*;
use crate::mountinfo::parse;
use crate::plan::{SwapRequest, plan};
use std::path::PathBuf;

#[derive(Default)]
struct Fake {
    calls: Vec<String>,
    fail_at: Option<usize>,
}

impl Fake {
    fn step(&mut self, s: String) -> io::Result<()> {
        let n = self.calls.len();
        self.calls.push(s);
        if self.fail_at == Some(n) { Err(io::Error::from_raw_os_error(22)) } else { Ok(()) }
    }
}

impl MountSys for Fake {
    fn make_private(&mut self, at: &Path) -> io::Result<()> {
        self.step(format!("private {}", at.display()))
    }
    fn make_shared(&mut self, at: &Path) -> io::Result<()> {
        self.step(format!("shared {}", at.display()))
    }
    fn move_mount(&mut self, from: &Path, to: &Path) -> io::Result<()> {
        self.step(format!("move {} {}", from.display(), to.display()))
    }
    fn detach(&mut self, at: &Path) -> io::Result<()> {
        self.step(format!("detach {}", at.display()))
    }
    fn mkdir_all(&mut self, at: &Path) -> io::Result<()> {
        self.step(format!("mkdir {}", at.display()))
    }
}

fn the_plan() -> Plan {
    let t = parse(
        "29 1 252:1 / / rw shared:1 - ext4 /dev/root rw
50 29 0:40 / /s rw - tmpfs t rw
51 50 7:1 / /s/new rw - xfs /dev/loop1 rw
900 29 7:0 / /m rw shared:4 - xfs /dev/loop0 rw
901 900 0:77 / /m/a rw - fuse.cmux p rw
902 900 0:78 / /m/b rw - fuse.cmux p rw
",
    )
    .expect("parse");
    let r = SwapRequest {
        mount: "/m".into(),
        new: "/s/new".into(),
        create_mountpoints: true,
        ..Default::default()
    };
    plan(&t, &r, &|p| p != PathBuf::from("/s/new/b"))
}

#[test]
fn the_happy_path_in_order() {
    let mut f = Fake::default();
    let o = apply(&the_plan(), &mut f);
    assert_eq!(o.error, None);
    assert_eq!(o.carried, 2);
    assert_eq!(
        f.calls,
        [
            "mkdir /s/new/b",
            "private /m",
            "move /m/a /s/new/a",
            "move /m/b /s/new/b",
            "detach /m",
            "move /s/new /m",
            "shared /m"
        ]
    );
}

#[test]
fn a_failed_carry_rolls_every_moved_mount_back() {
    let mut f = Fake { fail_at: Some(3), ..Default::default() };
    let o = apply(&the_plan(), &mut f);
    assert!(o.rolled_back);
    assert_eq!(o.carried, 1);
    assert!(o.error.as_deref().is_some_and(|e| e.contains("rolled back")), "{o:?}");
    assert_eq!(&f.calls[3..], ["move /m/b /s/new/b", "move /s/new/a /m/a", "shared /m"]);
}

#[test]
fn a_failed_detach_rolls_back_all() {
    let mut f = Fake { fail_at: Some(4), ..Default::default() };
    let o = apply(&the_plan(), &mut f);
    assert!(o.rolled_back);
    assert_eq!(&f.calls[5..], ["move /s/new/a /m/a", "move /s/new/b /m/b", "shared /m"]);
}

#[test]
fn a_failed_final_move_names_the_call_that_finishes_it() {
    let mut f = Fake { fail_at: Some(5), ..Default::default() };
    let o = apply(&the_plan(), &mut f);
    assert!(!o.rolled_back);
    assert!(o.error.as_deref().is_some_and(|e| e.contains("mount --move /s/new /m")), "{o:?}");
}

#[test]
fn a_refused_plan_touches_nothing() {
    let mut p = the_plan();
    p.refusals.push("no".into());
    let mut f = Fake::default();
    let o = apply(&p, &mut f);
    assert!(f.calls.is_empty());
    assert!(o.error.is_some());
}
