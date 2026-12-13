//! REMOTE-SANDBOX: a Mach lookup the remote-chain profile denies fails at
//! once, also for a binary that is not Apple's own (Claude Code, a tool its
//! Bash runs). On macOS 27.2.1 launchd never answered a *reported* denied
//! lookup from such a binary, so getpwuid (opendirectoryd) and a keychain
//! query (securityd) slept forever and every remote chain failed its 60 s
//! start bound. This test's own executable is such a binary: it runs itself
//! under `sandbox-exec` with the checked-in profile and must come back within
//! seconds, with both lookups denied.
#![cfg(target_os = "macos")]

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const PROFILE: &str = include_str!("../sandbox/remote-chain.sb");
const CHILD_ENV: &str = "ACPMUX_MACH_LOOKUP_PROBE_CHILD";
const BOUND: Duration = Duration::from_secs(20);

unsafe extern "C" {
    // Security.framework: a keychain query goes to securityd over XPC.
    fn SecItemCopyMatching(
        query: *const std::ffi::c_void,
        result: *mut *const std::ffi::c_void,
    ) -> i32;
    fn CFDictionaryCreate(
        allocator: *const std::ffi::c_void,
        keys: *const *const std::ffi::c_void,
        values: *const *const std::ffi::c_void,
        count: isize,
        key_callbacks: *const std::ffi::c_void,
        value_callbacks: *const std::ffi::c_void,
    ) -> *const std::ffi::c_void;
    static kSecClass: *const std::ffi::c_void;
    static kSecClassGenericPassword: *const std::ffi::c_void;
    static kCFTypeDictionaryKeyCallBacks: u8;
    static kCFTypeDictionaryValueCallBacks: u8;
}

#[link(name = "Security", kind = "framework")]
unsafe extern "C" {}
#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {}

/// The child half: runs only under the parent's `sandbox-exec`. Prints what
/// each lookup gave; it returns (rather than hangs) only if both denials
/// answered.
#[test]
fn mach_lookup_probe_child() {
    if std::env::var_os(CHILD_ENV).is_none() {
        return;
    }
    // SAFETY: getpwuid with this process's uid; the result is only tested for null.
    let account = unsafe { libc::getpwuid(libc::getuid()) };
    println!("probe getpwuid={}", if account.is_null() { "denied" } else { "found" });
    // SAFETY: a one-entry CF dictionary of static CF constants, released by the process exit.
    let status = unsafe {
        let keys = [kSecClass];
        let values = [kSecClassGenericPassword];
        let query = CFDictionaryCreate(
            std::ptr::null(),
            keys.as_ptr(),
            values.as_ptr(),
            1,
            (&raw const kCFTypeDictionaryKeyCallBacks).cast(),
            (&raw const kCFTypeDictionaryValueCallBacks).cast(),
        );
        SecItemCopyMatching(query, std::ptr::null_mut())
    };
    println!("probe keychain={status}");
}

fn canonical_dir(path: PathBuf) -> PathBuf {
    std::fs::create_dir_all(&path).unwrap();
    std::fs::canonicalize(path).unwrap()
}

#[test]
fn a_denied_mach_lookup_answers_at_once_for_a_non_apple_binary() {
    if std::env::var_os(CHILD_ENV).is_some() {
        return;
    }
    let root = canonical_dir(
        std::env::temp_dir().join(format!("acpmux-mach-lookup-{}", std::process::id())),
    );
    let cwd = canonical_dir(root.join("work"));
    let tmp = canonical_dir(root.join("tmp"));
    let claude_tmp = canonical_dir(root.join("claude-tmp"));
    let claude_project = canonical_dir(root.join("claude-project"));
    let home = std::fs::canonicalize(std::env::var("HOME").expect("HOME")).unwrap();
    let param = |k: &str, v: &Path| format!("{k}={}", v.display());
    let mut child = Command::new("/usr/bin/sandbox-exec")
        .arg("-p")
        .arg(PROFILE)
        .args(["-D", &param("CWD", &cwd)])
        .args(["-D", &param("TMPDIR", &tmp)])
        .args(["-D", &param("HOME", &home)])
        .args(["-D", &param("CLAUDE_TMP_PROJECT", &claude_tmp)])
        .args(["-D", &param("CLAUDE_PROJECT", &claude_project)])
        .arg(std::env::current_exe().unwrap())
        .args(["--exact", "mach_lookup_probe_child", "--nocapture", "--test-threads=1"])
        .env(CHILD_ENV, "1")
        // CoreFoundation reads the account (getpwuid) when this is unset, as
        // in a remote chain's scrubbed environment.
        .env_remove("__CF_USER_TEXT_ENCODING")
        .env("TMPDIR", &tmp)
        .current_dir(&cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let started = Instant::now();
    while child.try_wait().unwrap().is_none() {
        if started.elapsed() > BOUND {
            let _ = child.kill();
            let _ = child.wait();
            let _ = std::fs::remove_dir_all(&root);
            panic!(
                "a denied Mach lookup under remote-chain.sb did not answer within {BOUND:?}: \
                 the sandboxed binary hung (a reported denial on macOS 27.2.1)"
            );
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let out = child.wait_with_output().unwrap();
    let _ = std::fs::remove_dir_all(&root);
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(out.status.success(), "probe failed: {stdout}\n{stderr}");
    // Both still denied: the fix answers the denial, it allows nothing.
    assert!(stdout.contains("probe getpwuid=denied"), "{stdout}\n{stderr}");
    let keychain = stdout
        .lines()
        .find_map(|l| l.strip_prefix("probe keychain="))
        .unwrap_or_else(|| panic!("no keychain line: {stdout}\n{stderr}"));
    assert_ne!(keychain.trim(), "0", "the sandbox let a keychain query succeed: {stdout}");
}
