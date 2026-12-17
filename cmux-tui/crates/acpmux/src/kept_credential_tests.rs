use super::*;

fn credential() -> AgentCredential {
    AgentCredential::parse(&serde_json::json!({
        "env": {"CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-kept-credential-test-token"}
    }))
    .unwrap()
}

#[test]
fn payload_reads_back_as_the_same_credential() {
    let credential = credential();
    assert_eq!(parse(&payload(&credential)).as_ref(), Some(&credential));
}

/// Kept, read back by a later reader, and forgotten. A kernel or sandbox without keyrings
/// (`keep` false) keeps nothing, and then nothing reads back.
#[test]
fn kept_credential_reads_back_until_forgotten() {
    let session = format!("kept-test-{}", uuid::Uuid::now_v7());
    let credential = credential();
    let kept = keep(&session, &credential);
    if cfg!(target_os = "linux") && !kept {
        eprintln!("no user keyring in this sandbox: keep refused, nothing is kept");
    }
    assert_eq!(read(&session).as_ref(), kept.then_some(&credential));
    forget(&session);
    assert!(read(&session).is_none());
}

/// The keys of the user keyring itself (not those of keyrings in it) whose description is `desc`.
#[cfg(target_os = "linux")]
fn user_keyring_keys(desc: &str) -> Vec<i32> {
    const KEY_SPEC_USER_KEYRING: libc::c_long = -4;
    const KEYCTL_DESCRIBE: libc::c_long = 6;
    const KEYCTL_READ: libc::c_long = 11;
    let mut ids = vec![0i32; 4096];
    // SAFETY: `keyctl(KEYCTL_READ, ring, buf, len)` writes at most `len` bytes into `buf`.
    let n = unsafe {
        libc::syscall(
            libc::SYS_keyctl,
            KEYCTL_READ,
            KEY_SPEC_USER_KEYRING,
            ids.as_mut_ptr().cast::<libc::c_void>(),
            ids.len() * 4,
        )
    };
    assert!(n >= 0, "the user keyring reads: {}", std::io::Error::last_os_error());
    ids.truncate((n as usize).min(ids.len() * 4) / 4);
    ids.into_iter()
        .filter(|id| {
            let mut buf = vec![0u8; 8192];
            // SAFETY: `keyctl(KEYCTL_DESCRIBE, key, buf, len)`: `type;uid;gid;perm;description`.
            let n = unsafe {
                libc::syscall(
                    libc::SYS_keyctl,
                    KEYCTL_DESCRIBE,
                    *id as libc::c_long,
                    buf.as_mut_ptr().cast::<libc::c_void>(),
                    buf.len(),
                )
            };
            if n <= 0 {
                return false;
            }
            buf.truncate((n as usize).min(buf.len()));
            let text = String::from_utf8_lossy(&buf);
            text.trim_end_matches('\0').rsplit(';').next() == Some(desc)
        })
        .collect()
}

/// A credential a test keeps and never forgets (a failed assertion, a panic) is not left in the
/// user's keyring for `TIMEOUT_S` (7 days): left keys filled the CI user's key quota, and `keep`
/// was refused on one host and not on another. It is kept in the test run's own keyring.
#[cfg(target_os = "linux")]
#[test]
fn a_test_credential_never_forgotten_is_not_left_in_the_user_keyring() {
    let session = format!("kept-leak-test-{}", uuid::Uuid::now_v7());
    if !keep(&session, &credential()) {
        eprintln!("no user keyring in this sandbox: keep refused, nothing is kept");
        return;
    }
    let left = user_keyring_keys(&description(&session));
    forget(&session);
    assert!(left.is_empty(), "a test's kept credential is a key of the user keyring: {left:?}");
}

/// A test keyring dropped (a test's scratch folder gone, its process exiting) drops every
/// credential kept in it: none of them stays for `TIMEOUT_S`.
#[cfg(target_os = "linux")]
#[test]
fn a_dropped_test_keyring_drops_its_credentials() {
    let ring = format!("drop-test-{}", uuid::Uuid::now_v7());
    let desc = description(&format!("kept-drop-test-{}", uuid::Uuid::now_v7()));
    if sys::add(Some(&ring), &desc, &payload(&credential())).is_err() {
        eprintln!("no user keyring in this sandbox: keep refused, nothing is kept");
        return;
    }
    assert!(sys::read(Some(&ring), &desc).unwrap().is_some());
    forget_test_keyring(&ring);
    assert_eq!(sys::read(Some(&ring), &desc).unwrap(), None);
    assert!(user_keyring_keys(&test_ring_description(&ring)).is_empty());
}
