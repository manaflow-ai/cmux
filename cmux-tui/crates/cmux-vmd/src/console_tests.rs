use super::*;

fn tmp(name: &str) -> std::path::PathBuf {
    let d = std::env::temp_dir().join(format!("cmux-vmd-console-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d.join("console.log")
}

#[test]
fn a_log_past_its_cap_keeps_only_its_end_and_writes_keep_appending() {
    let p = tmp("cap");
    let mut fc = open(&p).unwrap();
    let line = b"0123456789abcdef";
    for _ in 0..200 {
        fc.write_all(line).unwrap();
    }
    fc.write_all(b"LAST").unwrap();
    assert!(trim(&p, 1024, 100).unwrap());
    let after = std::fs::read(&p).unwrap();
    assert_eq!(after.len(), 100);
    assert!(after.ends_with(b"LAST"));
    // The writer's next byte lands at the new end, not at its old offset.
    fc.write_all(b"NEXT").unwrap();
    let after = std::fs::read(&p).unwrap();
    assert_eq!(after.len(), 104);
    assert!(after.ends_with(b"LASTNEXT"));
    assert_eq!(tail(&p, 8), "LASTNEXT");
    assert!(!trim(&p, 1024, 100).unwrap(), "under the cap: untouched");
    assert!(!trim(&p.with_file_name("missing.log"), 1, 1).unwrap());
    assert_eq!(tail(&p.with_file_name("missing.log"), 8), "");
}
