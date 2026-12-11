#![cfg(target_os = "macos")]

use cmux_process::Command;
use std::fs;
use std::path::Path;
use std::process::Output;
use std::time::{Duration, Instant};

struct Broker(libc::pid_t);

impl Drop for Broker {
    fn drop(&mut self) {
        // SAFETY: this is the broker this test's first call just started.
        unsafe { libc::kill(self.0, libc::SIGTERM) };
    }
}

fn client(
    dir: &Path,
    session: &str,
    name: &str,
    script: &str,
    env: &str,
    sandboxed: bool,
) -> std::io::Result<Output> {
    let snapshot = dir.join(format!("{name}'s snapshot"));
    let log = dir.join(name);
    fs::write(&snapshot, "payload() { print -r -- \"from snapshot: $1\"; }\n")?;
    fs::write(&log, "")?;
    let bin = env!("CARGO_BIN_EXE_acpmux");
    let mut cmd = if sandboxed {
        let mut cmd = Command::new("/usr/bin/sandbox-exec");
        cmd.args(["-p", "(version 1)(allow default)", bin]);
        cmd
    } else {
        Command::new(bin)
    };
    cmd.args(["--warm-shell-call"])
        .arg(snapshot)
        .arg(script)
        .arg(log)
        .args(["30", "077"])
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("ACPMUX_WARM_SHELL", "1")
        .env("ACPMUX_SESSION_ID", session)
        .env("WARM_TEST", env)
        .current_dir(dir)
        .output()
}

fn completed(log: &Path) -> std::io::Result<String> {
    let end = Instant::now() + Duration::from_secs(5);
    loop {
        let output = fs::read_to_string(log)?;
        if output.contains("[exited with code ") {
            return Ok(output);
        }
        if Instant::now() >= end {
            return Err(std::io::Error::other(format!("incomplete warm shell output: {output}")));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn warm_shell_reuses_zsh_and_keeps_each_call_in_its_own_scope() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let session = format!("warm-test-{}", dir.path().display());
    let path = dir.path().canonicalize()?;
    let script = "zmodload zsh/system\nprint -r -- ${sysparams[ppid]}\npayload \"it's quoted\"";
    let first = client(
        &path,
        &session,
        "first",
        &format!("{script}\nexport WARM_TEST=changed\ncd /\nexit 3"),
        "initial",
        false,
    )?;
    assert!(first.status.success(), "{first:?}");
    let writer = String::from_utf8(first.stdout)?;
    let pid = writer.trim().parse::<libc::pid_t>()?;
    assert!(pid > 1);
    let _broker = Broker(pid);
    let first = completed(&path.join("first"))?;
    assert!(first.contains("from snapshot: it's quoted\n"), "{first}");
    assert!(first.contains("[exited with code 3]"), "{first}");
    let second = client(
        &path,
        &session,
        "second",
        &format!("{script}\nprint -r -- \"$PWD $WARM_TEST $(umask)\""),
        "initial",
        false,
    )?;
    assert!(second.status.success(), "{second:?}");
    let second = completed(&path.join("second"))?;
    assert_eq!(first.lines().next(), second.lines().next(), "{first}\n{second}");
    assert!(second.contains(&format!("{} initial 077", path.display())), "{second}");
    assert!(second.contains("[exited with code 0]"), "{second}");
    for (name, env, sandboxed) in [("env", "different", false), ("sandbox", "initial", true)] {
        let declined = client(&path, &session, name, "print wrong", env, sandboxed)?;
        assert_eq!(declined.status.code(), Some(75), "{declined:?}");
        assert!(fs::read_to_string(path.join(name))?.is_empty());
    }
    Ok(())
}
