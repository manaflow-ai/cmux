//! Live count, before and after an update moves a running wrapper's file (#76031): orphaned
//! hosts whose harness is a native wrapper (`wrap fakeagent ARGS`, as `sr2 claude ARGS`) that
//! runs its agent by absolute path. sr2's own update renames the running binary (it then runs as
//! `sr2.prev`, Leo's Mac, 2026-12-06); the idle census must still know it as the wrapper, or each
//! idle host stays up for good. macOS only: the kernel's exec path (`KERN_PROCARGS2`).
#![cfg(target_os = "macos")]

use super::*;

const HOSTS: usize = 4;
const IDLE: Duration = Duration::from_millis(3000);

const WRAP_C: &str = r#"
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (argc < 2) return 2;
    static char path[4096];
    snprintf(path, sizeof path, "%s/%s", getenv("AGENT_DIR"), argv[1]);
    argv[1] = path;
    pid_t child = fork();
    if (child == 0) { execv(path, argv + 1); _exit(127); }
    int status;
    waitpid(child, &status, 0);
    return 0;
}
"#;

fn live_hosts(dir: &Path, records: &[HostRecord]) -> usize {
    records
        .iter()
        .filter(|r| {
            agent_host::liveness(&dir.join("hosts"), &r.session_id, &r.start_nonce)
                == Liveness::Live
        })
        .count()
}

#[tokio::test]
async fn idle_hosts_whose_wrapper_an_update_renamed_still_end() {
    let dir = scratch("mvwrap");
    let bin = dir.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let source = dir.join("wrap.c");
    std::fs::write(&source, WRAP_C).unwrap();
    let wrap = bin.join("wrap");
    let built = std::process::Command::new("/usr/bin/xcrun")
        .args(["clang", "-O1", "-o"])
        .arg(&wrap)
        .arg(&source)
        .status()
        .expect("clang runs");
    assert!(built.success(), "the wrapper did not build");
    // The agent: a native program that idles (a copy of sleep), run by absolute path.
    std::fs::copy("/bin/sleep", bin.join("fakeagent")).unwrap();
    let mut records = Vec::new();
    for n in 0..HOSTS {
        let mut launch = spec(&dir, &format!("s-mvwrap-{n}"));
        launch.program = wrap.to_string_lossy().into_owned();
        launch.args = vec!["fakeagent".into(), "1000".into()];
        launch.env.push(("AGENT_DIR".into(), bin.to_string_lossy().into_owned()));
        launch.orphan_exit = Some(agent_host::OrphanExit {
            idle_ms: IDLE.as_millis() as u64,
            servers: Vec::new(),
            path: bin.to_string_lossy().into_owned(),
            cwd: dir.clone(),
        });
        records.push(link::spawn(&launcher(), &launch).await.unwrap());
    }
    tokio::time::sleep(Duration::from_millis(800)).await;
    let before = live_hosts(&dir, &records);
    // The update: the running wrapper's file is renamed and a new one takes its name.
    std::fs::rename(&wrap, bin.join("wrap.prev")).unwrap();
    std::fs::copy(bin.join("wrap.prev"), &wrap).unwrap();
    let deadline = std::time::Instant::now() + IDLE + Duration::from_secs(15);
    let mut after = live_hosts(&dir, &records);
    while after > 0 && std::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(200)).await;
        after = live_hosts(&dir, &records);
    }
    eprintln!("LIVE-COUNT hosts={HOSTS} before={before} after={after}");
    // Whatever stays up is ended here, not left to run on the test Mac.
    for record in &records {
        if let Some(pid) = record.harness_pid {
            // SAFETY: the harness group this test started.
            unsafe { libc::killpg(pid as i32, libc::SIGKILL) };
        }
        // SAFETY: the host this test started.
        unsafe { libc::kill(record.host_pid as i32, libc::SIGKILL) };
    }
    assert_eq!(before, HOSTS, "not every host started");
    assert_eq!(after, 0, "{after} of {HOSTS} idle hosts stayed up after the wrapper moved");
    let _ = std::fs::remove_dir_all(&dir);
}
