use super::*;
use crate::mountinfo::parse;

fn req() -> SwapRequest {
    SwapRequest {
        mount: "/mnt/lane-data".into(),
        new: "/run/stage/new".into(),
        ..Default::default()
    }
}

const BASE: &str = "\
29 1 252:1 / / rw shared:1 - ext4 /dev/root rw
50 29 0:40 / /run/stage rw - tmpfs t rw
51 50 7:1 / /run/stage/new rw - xfs /dev/loop1 rw
";

fn table(extra: &str) -> Vec<Mount> {
    parse(&format!("{BASE}{extra}")).expect("parse")
}

fn yes(_: &Path) -> bool {
    true
}

#[test]
fn carries_direct_children_and_counts_nested_riders() {
    let t = table(
        "900 29 7:0 / /mnt/lane-data rw shared:4 - xfs /dev/loop0 rw
901 900 0:77 / /mnt/lane-data/a rw - fuse.cmux p rw
902 900 0:78 / /mnt/lane-data/b\\040c rw - fuse.cmux p rw
903 901 0:79 / /mnt/lane-data/a/inner rw - tmpfs t rw
904 903 0:80 / /mnt/lane-data/a/inner/deeper rw - tmpfs t rw
",
    );
    let p = plan(&t, &SwapRequest { allow_fstypes: vec!["fuse".into()], ..req() }, &yes);
    assert!(p.ok(), "{:?}", p.refusals);
    assert_eq!(p.carry.len(), 2);
    assert_eq!(p.carry[0].to, PathBuf::from("/run/stage/new/a"));
    assert_eq!(p.carry[0].riders, 2);
    assert_eq!(p.carry[1].to, PathBuf::from("/run/stage/new/b c"));
    assert!(p.restore_shared);
    assert_eq!(p.old_source, "/dev/loop0");
}

#[test]
fn refuses_wrong_source_wrong_fstype_and_missing_mountpoints() {
    let t = table(
        "900 29 7:0 / /mnt/lane-data rw - xfs /dev/loop9 rw
901 900 0:77 / /mnt/lane-data/a rw - ext4 /dev/sdb rw
",
    );
    let r = SwapRequest {
        expect_source: Some("/dev/loop0".into()),
        allow_fstypes: vec!["fuse".into()],
        ..req()
    };
    let p = plan(&t, &r, &|_| false);
    assert_eq!(p.refusals.len(), 3, "{:?}", p.refusals);
    assert_eq!(p.missing, vec![PathBuf::from("/run/stage/new/a")]);
    let p = plan(&t, &SwapRequest { create_mountpoints: true, ..req() }, &|_| false);
    assert!(p.ok(), "{:?}", p.refusals);
    assert_eq!(p.missing.len(), 1);
}

#[test]
fn refuses_a_shared_stage_and_a_nested_stage() {
    let t = parse(
        "29 1 252:1 / / rw shared:1 - ext4 /dev/root rw
51 29 7:1 / /mnt/lane-data/new rw shared:9 - xfs /dev/loop1 rw
900 29 7:0 / /mnt/lane-data rw - xfs /dev/loop0 rw
",
    )
    .expect("parse");
    let p = plan(&t, &SwapRequest { new: "/mnt/lane-data/new".into(), ..req() }, &yes);
    let all = p.refusals.join("\n");
    assert!(all.contains("nest"), "{all}");
    assert!(all.contains("make it private"), "{all}");
    assert!(all.contains("holding"), "{all}");
}

#[test]
fn nothing_mounted_is_a_refusal_not_a_panic() {
    let p = plan(&table(""), &req(), &yes);
    assert!(!p.ok());
    assert!(p.refusals[0].contains("nothing is mounted at /mnt/lane-data"));
}

// ovh-3, 2026-12-01: 80 fuse.cmux checkouts and 104 wt-overlay overlays whose upper and work dirs are
// on the volume itself.
#[test]
fn overlays_with_dirs_on_the_old_volume_are_carried_pinned_or_refused_by_name() {
    let t = table(
        "900 29 7:0 / /mnt/lane-data rw - xfs /dev/loop0 rw
901 900 0:77 / /mnt/lane-data/checkouts/cmux/a rw - fuse.cmux p rw
902 900 0:78 / /mnt/lane-data/checkouts/cmux/b rw - overlay overlay rw,lowerdir=/home/cmux/src/cmux,upperdir=/mnt/lane-data/checkouts/cmux/.wt-overlay/b/u,workdir=/mnt/lane-data/checkouts/cmux/.wt-overlay/b/w
903 900 0:79 / /mnt/lane-data/checkouts/cmux/c rw - overlay overlay rw,lowerdir=/mnt/lane-data/seed,upperdir=/tmp/u,workdir=/tmp/w
",
    );
    let p = plan(&t, &req(), &yes);
    assert!(p.ok(), "{:?}", p.refusals);
    assert_eq!(p.carry.len(), 3);
    assert_eq!(
        p.pinned,
        vec![
            PathBuf::from("/mnt/lane-data/checkouts/cmux/b"),
            PathBuf::from("/mnt/lane-data/checkouts/cmux/c")
        ]
    );
    assert!(!p.carry[0].pins_old_fs && p.carry[1].pins_old_fs && p.carry[2].pins_old_fs);
    // The pre-copy skips every mount point and the pinned upper/work dirs, never a lower dir.
    assert!(p.copy_skip.contains(&PathBuf::from("/mnt/lane-data/checkouts/cmux/.wt-overlay/b/u")));
    assert!(p.copy_skip.contains(&PathBuf::from("/mnt/lane-data/checkouts/cmux/.wt-overlay/b/w")));
    assert!(!p.copy_skip.contains(&PathBuf::from("/mnt/lane-data/seed")));
    assert_eq!(p.copy_skip.len(), 5);

    let p = plan(&t, &SwapRequest { refuse_pinned: true, ..req() }, &yes);
    assert_eq!(p.refusals.len(), 2, "{:?}", p.refusals);
    assert!(p.refusals[0].contains("/mnt/lane-data/checkouts/cmux/b"));
}

// ovh-3, 2026-12-01: a read-only mount stacked under the live read-write one at /mnt/lane-data.
#[test]
fn stacked_mounts_at_the_volume_use_the_topmost_as_the_parent() {
    let t = table(
        "880 29 7:0 / /mnt/lane-data ro - xfs /dev/loop0 ro
881 880 0:70 / /mnt/lane-data/hidden rw - fuse.cmux p rw
900 880 7:0 / /mnt/lane-data rw shared:4 - xfs /dev/loop0 rw
901 900 0:77 / /mnt/lane-data/a rw - fuse.cmux p rw
902 901 0:78 / /mnt/lane-data/a/n rw - tmpfs t rw
",
    );
    let p = plan(&t, &req(), &yes);
    assert!(p.ok(), "{:?}", p.refusals);
    assert_eq!(p.stacked_under, 1);
    assert_eq!(p.carry.len(), 1);
    assert_eq!(p.carry[0].from, PathBuf::from("/mnt/lane-data/a"));
    assert_eq!(p.carry[0].riders, 1);
    assert_eq!(p.shadowed, vec![PathBuf::from("/mnt/lane-data/hidden")]);
    assert!(p.restore_shared);
}

#[test]
fn stacked_children_at_one_path_are_refused() {
    let t = table(
        "900 29 7:0 / /mnt/lane-data rw - xfs /dev/loop0 rw
901 900 0:77 / /mnt/lane-data/a rw - fuse.cmux p rw
902 900 0:78 / /mnt/lane-data/a rw - fuse.cmux p rw
",
    );
    let p = plan(&t, &req(), &yes);
    assert!(
        p.refusals.iter().any(|r| r.contains("stacked at /mnt/lane-data/a")),
        "{:?}",
        p.refusals
    );
}
