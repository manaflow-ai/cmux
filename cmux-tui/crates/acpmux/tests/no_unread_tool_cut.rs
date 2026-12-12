//! A blocker's steer that sits unread never cuts or moves a running tool call. Claude Code reads a
//! steer at its next tool boundary, so the call's end delivers it anyway; the urgent-steer rule
//! that stopped the step (or, later, moved its call to the background) after 2 minutes reached
//! the agent as "[Request interrupted by user for tool use]" or "manually backgrounded by user",
//! which it read as the person. Leo, 2026-12-07: "why do we keep getting those interruptiosn
//! still. get rid of them". That rule is gone (#75529, whose `no_unread_step_stop.rs` keeps
//! `MUX_STEP_NOW` to Send now); this keeps the other half: only the paths named below move a
//! running call, and none of them is a timer on an unread steer.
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
fn no_unread_steer_moves_a_running_call() {
    let src = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files = Vec::new();
    walk(&src, &mut files);
    let mut movers: Vec<String> = files
        .iter()
        .filter(|p| !p.to_string_lossy().ends_with("_tests.rs"))
        .filter(|p| std::fs::read_to_string(p).unwrap_or_default().contains(".background_session("))
        .map(|p| p.file_name().unwrap().to_string_lossy().into_owned())
        .collect();
    movers.sort();
    // auto_background.rs: a long foreground shell, and the person's own waiting message;
    // processes.rs: the person's Ctrl-B.
    assert_eq!(
        movers,
        ["auto_background.rs", "processes.rs"],
        "a timer or watcher on an unread steer must not move or cut a running tool call"
    );
}
