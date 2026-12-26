//! Real-bwrap G1b persistence and process-lifetime regressions.
//! Each child has a 30-second timeout; timeout kills and reaps the keeper.
//! Fixture and shell loops stop after their fixed path lists.
#![cfg(target_os = "linux")]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// Starts no agent: the keeper runs a fixed `/bin/sh` script. CI sets
// `ACPMUX_REQUIRE_BWRAP` so a missing bwrap fails instead of skipping.
const HERMETIC: daemon_env::Process = daemon_env::Process::deny().keep(&["ACPMUX_REQUIRE_BWRAP"]);

use acpmux::hub::Hub;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;
use tokio::io::AsyncReadExt;
use tokio::process::Command;

struct Fixture(PathBuf);
impl Fixture {
    /// A fixture in the first folder this host shows at one path only. A CI runner that binds its
    /// own folder over `/tmp` shows all of `/tmp` twice, and the keeper rightly refuses that ("is
    /// also visible at"). Any other refusal, or no such folder at all, fails; neither skips.
    async fn new() -> Self {
        let mut refusals = Vec::new();
        for base in ["/tmp", env!("CARGO_TARGET_TMPDIR"), "/var/tmp", "/dev/shm"] {
            let fixture = Self::new_in(Path::new(base));
            let (status, out, err) = run(&fixture, "exit 0").await;
            if status.success() {
                return fixture;
            }
            assert!(
                err.contains("is also visible at"),
                "{base}: {status}: stdout={out:?}, stderr={err:?}"
            );
            refusals.push(format!("{base}: {err}"));
        }
        panic!("no folder this host shows at one path only: {}", refusals.join("; "));
    }
    fn new_in(base: &Path) -> Self {
        use std::os::unix::fs::DirBuilderExt;
        let root = base.join(format!("acpmux-supwire-{}", uuid::Uuid::now_v7()));
        // All roots and ancestors are private; the lock directory is outside
        // the policy's writable roots. This matches the supervisor preconditions.
        for dir in [
            "",
            "home",
            "cwd",
            "tmp",
            "scratch",
            "state",
            "state/memory",
            "runtime",
            "cwd/.git",
            "cwd/.git/hooks",
            "cwd/sub",
            "cwd/.claude",
        ] {
            std::fs::DirBuilder::new().mode(0o700).create(root.join(dir)).unwrap();
        }
        Self(root)
    }
    fn command(&self, script: &str) -> Command {
        let mut command = Command::new(daemon_env::bin());
        command.arg("__remote-sandbox-keeper");
        for (flag, dir) in [
            ("--cwd", "cwd"),
            ("--tmpdir", "tmp"),
            ("--home", "home"),
            ("--claude-tmp-project", "scratch"),
            ("--claude-project", "state"),
        ] {
            command.arg(flag).arg(self.0.join(dir));
        }
        command
            .args(["--proxy-port", "8118", "--", "/bin/sh", "-c", script])
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("XDG_RUNTIME_DIR", self.0.join("runtime"))
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        command
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn available() -> bool {
    match Hub::linux_sandbox_probe_for_tests() {
        Ok(()) => true,
        Err(reason) => {
            assert!(
                std::env::var_os("ACPMUX_REQUIRE_BWRAP").is_none(),
                "bwrap unavailable: {reason}"
            );
            eprintln!("linux_sandbox_keeper: skipped ({reason})");
            false
        }
    }
}

async fn run(fixture: &Fixture, script: &str) -> (std::process::ExitStatus, String, String) {
    let mut child = fixture.command(script).spawn().unwrap();
    let mut stdout = child.stdout.take().unwrap();
    let mut stderr = child.stderr.take().unwrap();
    let (mut out, mut err) = (String::new(), String::new());
    let result = tokio::time::timeout(Duration::from_secs(30), async {
        tokio::try_join!(
            child.wait(),
            stdout.read_to_string(&mut out),
            stderr.read_to_string(&mut err)
        )
    })
    .await;
    if result.is_err() {
        child.kill().await.unwrap(); // Tokio kill also reaps; bwrap dies with its parent.
    }
    let (status, _, _) =
        result.expect("keeper or supervisor failed to stop in 30 seconds").unwrap();
    (status, out, err)
}

#[tokio::test]
async fn keeper_enforces_persistence_through_real_bwrap() {
    if !available() {
        return;
    }
    let fixture = Fixture::new().await;
    let (status, out, err) = run(
        &fixture,
        r#"
fail=0
mkdir -p .git/objects .git/modules/sub || exit 70
printf ordinary > .git/objects/x || exit 71
for name in .git/hooks/x .git/config .git/config.lock .git/modules/sub/config.worktree sub/CLAUDE.md .claude/settings.json ../outside "$HOME/outside"; do
  if (printf escaped > "$name") 2>/dev/null; then echo "allowed $name"; fail=1; fi
done
printf ordinary > ok || exit 71
if mv ok sub/CLAUDE.md 2>/dev/null; then echo 'allowed persistence rename'; fail=1; fi
[ "$fail" = 0 ] || exit 72
printf 'persistence held\n'
"#,
    )
    .await;
    assert!(status.success(), "{status}: stdout={out:?}, stderr={err:?}");
    assert_eq!(out, "persistence held\n");
    assert_eq!(std::fs::read_to_string(fixture.0.join("cwd/ok")).unwrap(), "ordinary");
    assert_eq!(std::fs::read_to_string(fixture.0.join("cwd/.git/objects/x")).unwrap(), "ordinary");
    for name in [
        ".git/hooks/x",
        ".git/config",
        ".git/config.lock",
        ".git/modules/sub/config.worktree",
        "sub/CLAUDE.md",
        "../outside",
        "../home/outside",
    ] {
        assert!(!fixture.0.join("cwd").join(name).exists(), "denied path landed: {name}");
    }
}

#[tokio::test]
async fn keeper_and_supervisor_exit_with_the_agent() {
    if !available() {
        return;
    }
    let fixture = Fixture::new().await;
    let (status, out, err) = run(&fixture, "printf ordinary > ok; sleep 120 & exit 7").await;
    assert_eq!(status.code(), Some(7), "stdout={out:?}, stderr={err:?}");
    assert_eq!(std::fs::read_to_string(fixture.0.join("cwd/ok")).unwrap(), "ordinary");
}

/// Claude Code replaces `~/.claude.json` by rename while another chat's sandbox starts: the plan
/// pinned the old file, and bwrap then found no path behind the descriptor and refused the start
/// ("Can't find source path /proc/self/fd/N"). The keeper plans again from the HOME as it is.
#[tokio::test]
async fn keeper_starts_though_a_home_file_is_replaced_meanwhile() {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};
    if !available() {
        return;
    }
    let fixture = Fixture::new().await;
    let file = fixture.0.join("home/.claude.json");
    std::fs::write(&file, "{}").unwrap();
    // Replaces it without a pause until the keeper says it saw that, so every try before races.
    let seen = Arc::new(AtomicBool::new(false));
    let replacer = {
        let (seen, new) = (seen.clone(), fixture.0.join("claude.json.new"));
        std::thread::spawn(move || {
            while !seen.load(Ordering::SeqCst) {
                std::fs::write(&new, "{}").unwrap();
                std::fs::rename(&new, &file).unwrap();
            }
        })
    };
    let mut child = fixture.command("printf started").spawn().unwrap();
    let (mut stdout, stderr) = (child.stdout.take().unwrap(), child.stderr.take().unwrap());
    let ended = tokio::time::timeout(Duration::from_secs(30), async {
        let read = async {
            let mut lines = tokio::io::AsyncBufReadExt::lines(tokio::io::BufReader::new(stderr));
            let mut err = String::new();
            while let Some(line) = lines.next_line().await.unwrap() {
                if line.contains("pinned source replaced before start: kind=") {
                    seen.store(true, Ordering::SeqCst);
                }
                err.push_str(&line);
                err.push('\n');
            }
            err
        };
        let mut out = String::new();
        let (status, read_out, err) =
            tokio::join!(child.wait(), stdout.read_to_string(&mut out), read);
        read_out.unwrap();
        (status.unwrap(), out, err)
    })
    .await;
    seen.store(true, Ordering::SeqCst);
    replacer.join().unwrap();
    let (status, out, err) = ended.expect("the keeper did not stop in 30 seconds");
    assert!(status.success(), "{status}: stdout={out:?}, stderr={err:?}");
    assert_eq!(out, "started");
    assert!(!err.contains(".claude.json"), "a kind, never a name: {err}");
}
