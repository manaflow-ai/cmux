use super::*;
use std::cell::Cell;

#[test]
fn a_script_is_stopped_when_the_disk_fills() {
    let base = tempfile::tempdir().unwrap();
    let mark = base.path().join("mark");
    let script =
        format!("git -c alias.slow='!exec sleep 30' slow; echo late >'{}'", mark.display());
    let script = quiet::alone(&script);
    for (first, then) in [(100 << 30, 89 << 30), (2 << 30, 1 << 20)] {
        let asked = Cell::new(false);
        let free = || Some(if asked.replace(true) { then } else { first });
        let started = std::time::Instant::now();
        let why = run_with(&script, b"", &free).expect_err("it went on").to_string();
        assert!(why.contains("the disk was filling"), "{why}");
        assert!(started.elapsed() < Duration::from_secs(20), "its program went on");
    }
    assert!(!mark.exists());
}

#[test]
fn a_script_with_room_answers_as_usual() {
    let input = vec![b'x'; 1 << 20];
    // Other programs write too.
    let asked = Cell::new(100u64 << 30);
    let free = || Some(asked.replace(asked.get() - (1 << 20)));
    let out = run_with("cat; printf 'a\\033[2Jb\\n' >&2; exit 3", &input, &free).unwrap();
    assert_eq!((out.ok, out.stdout.len()), (false, 1 << 20));
    assert_eq!(out.stderr, "a\\u{1b}[2Jb\n");
    // One that reads nothing.
    assert!(run_with("exit 0", &input, &|| None).unwrap().ok);
}
