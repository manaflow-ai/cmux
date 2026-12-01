use super::super::local::LocalSet;
use super::super::skips::Why;
use super::*;

fn listed(folder: &std::path::Path) -> LocalSet {
    let (set, _) =
        super::super::local::listed(folder, super::super::local::Rules::Copy, None).unwrap();
    set
}

#[test]
fn every_path_the_listing_left_out_is_named_with_why() {
    let folder = tempfile::tempdir().unwrap();
    std::fs::write(folder.path().join("kept.txt"), b"x").unwrap();
    std::fs::write(folder.path().join("new\nline.txt"), b"x").unwrap();
    std::os::unix::fs::symlink("/etc/hostname", folder.path().join("out")).unwrap();
    let mut set = listed(folder.path());
    let left = of(&mut set.skips, std::mem::take(&mut set.skipped));
    let paths: Vec<&str> = left["files"]
        .as_array()
        .unwrap()
        .iter()
        .map(|file| file["path"].as_str().unwrap())
        .collect();
    assert_eq!(paths, ["new\nline.txt", "out"], "{left}");
    assert_eq!(left["total"], 2);
    assert_eq!(left["counts"]["name"], 1);
    assert_eq!(left["counts"]["symlink"], 1);
    assert!(left["files"][0]["why"].as_str().unwrap().contains("control character"));
}

#[test]
fn skips_with_no_name_are_counted_too() {
    let folder = tempfile::tempdir().unwrap();
    let mut set = listed(folder.path());
    let left = of(&mut set.skips, 3);
    assert_eq!(left["total"], 3, "{left}");
    assert_eq!(left["counts"]["other"], 3);
}

#[test]
fn the_ready_answer_says_whether_the_whole_folder_was_listed() {
    let mut skips = Skips::new(std::path::Path::new("/nowhere"));
    skips.note("a\tb", Why::NameControl);
    let (files, counts) = skips.json();
    let left = json!({"total": skips.total(), "counts": counts, "files": files});
    let mut answer = json!({"ok": true, "data": {"mount_ms": 1}});
    stamp(&mut answer, &left, false);
    assert_eq!(answer["data"]["left_behind"]["whole"], false);
    assert_eq!(answer["data"]["left_behind"]["files"][0]["path"], "a\tb");
    assert_eq!(total(&[json!({"name": "p", "left": answer["data"]["left_behind"]})]), 1);
    assert_eq!(total(&[json!({"name": "p", "left": null})]), 0);
}
