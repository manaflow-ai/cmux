use super::*;

#[test]
fn this_host_answers() {
    assert!(!hostname().is_empty());
    assert!(load1().is_some());
    let (total, avail) = mem_total_avail().expect("memory");
    assert!(total > 0 && avail <= total);
    let (busy, all) = cpu_ticks().expect("cpu ticks");
    assert!(busy <= all && all > 0);
    let me = std::process::id() as i32;
    let rows = procs();
    let mine = rows.iter().find(|(p, _)| *p == me).expect("this process listed");
    assert!(mine.1.len() >= 3, "state, parent, group: {:?}", mine.1);
    assert!(rss_kib(me as u32).is_some_and(|k| k > 0), "own rss");
    assert!(std::path::Path::new(TRUE_BIN).exists(), "{TRUE_BIN}");
    let st = std::process::Command::new("/bin/sh").args(["-c", LOAD_READ]).output().unwrap();
    assert!(st.status.success() && !st.stdout.is_empty(), "{LOAD_READ}");
}

#[test]
fn linux_only_legs_refused_elsewhere() {
    assert_eq!(refuses("rfd0050"), None);
    assert_eq!(refuses("disk").is_some(), cfg!(not(target_os = "linux")));
}
