//! Nothing but a person's or sender's own Send now stops a running step. A steer that sits unread is
//! delivered at the next tool boundary, never by stopping the step (Leo, 2026-12-06: "acpmux defo
//! needs to not do that bullshit"; 7 of 8 stopped steps on one coordinator, 12-04 to 12-05, were a
//! blocker's steer unread for 120 s, and Claude Code showed each as "The user doesn't want to proceed").
use std::path::Path;

fn walk(dir: &Path, out: &mut Vec<std::path::PathBuf>) {
    for entry in std::fs::read_dir(dir).expect("read dir").flatten() {
        let path = entry.path();
        if path.is_dir() {
            walk(&path, out);
        } else if path.extension().is_some_and(|e| e == "rs") {
            out.push(path);
        }
    }
}

#[test]
fn only_send_now_asks_the_agent_to_stop_its_step() {
    let hub = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/hub");
    let mut files = Vec::new();
    walk(&hub, &mut files);
    let askers: Vec<String> = files
        .iter()
        .filter(|p| !p.to_string_lossy().ends_with("_tests.rs"))
        .filter(|p| std::fs::read_to_string(p).unwrap_or_default().contains("method::MUX_STEP_NOW"))
        .map(|p| p.file_name().unwrap().to_string_lossy().into_owned())
        .collect();
    assert_eq!(
        askers,
        ["queue_edit.rs"],
        "a timer or watcher must not stop a running step for an unread steer"
    );
}
