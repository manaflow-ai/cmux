//! A chat's delivered launch credential, kept across a daemon that ends before an agent carries
//! it (a crash, a SIGKILL, a rollback's restart, a take-over before the chat's first start,
//! cmux#57418): `agent_credentials.rs` "Left open".
//!
//! The credential lives in memory only (`agent_credentials.rs`): a live agent carries it in its
//! env, which an adopting daemon reads back. A hibernated or not yet started chat has no agent, so before this the
//! credential sat in the ending daemon's memory alone and the chat's next start ran on no login
//! (Claude's "Not logged in"; the carrier chaos probe's agent daemon restart, cmuxterm-hq
//! `goals/cloud-resume-no-lost-output.md`). While it sleeps, it is also kept in the kernel's
//! per-user keyring (Linux `add_key(2)`): kernel memory, never a file, gone at reboot like the
//! daemon's own. Only this user's processes can read it, the same ones that can read a live
//! agent's `/proc/PID/environ`, the existing recovery source. It is kept whenever the chat comes
//! to hold one (its `session/new`, a refresh, a fork, a move, an adoption; again at each
//! hibernation, [`keep`]) until the chat closes, switches to the machine's login or its
//! credential is withdrawn ([`forget`]), with a kernel timeout ([`TIMEOUT_S`]) for one never
//! forgotten. A daemon that loads a chat the owner sent one (`owner_credential`) reads it back
//! ([`read`]) through the same checks as an agent's env
//! (`agent_credentials::recovered_from_launch`). Elsewhere (not Linux, or a sandbox without
//! keyrings) nothing is kept and a crash still loses it, as before. Names only are ever logged.

use crate::agent_credentials::AgentCredential;

/// A kept credential the kernel drops by itself: a chat closed or deleted while asleep.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) const TIMEOUT_S: u32 = 7 * 24 * 3600;

fn description(session: &str) -> String {
    format!("acpmux-launch-credential:{session}")
}

/// The env that names a test run's own keyring (debug builds only): `tests/support/daemon_env.rs`
/// gives each test's daemons one and drops it with the test's scratch folder.
pub const TEST_KEYRING_ENV: &str = "ACPMUX_TEST_KEYRING";

/// A test keyring the kernel drops by itself (a test process killed before its cleanup), with
/// every key in it. Each use pushes it back.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
const TEST_RING_TIMEOUT_S: u32 = 3600;

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
fn test_ring_description(name: &str) -> String {
    format!("acpmux-test-keyring:{name}")
}

/// The test keyring keys go to, in place of the user keyring itself; `None` in a product build.
/// Tests left kept credentials in the CI user's keyring for [`TIMEOUT_S`] (7 days): the per-user
/// key quota filled and `keep` was refused on one host and not another. A debug build reads
/// [`TEST_KEYRING_ENV`]; this crate's unit tests use one keyring per test process, dropped when
/// it exits.
fn test_ring() -> Option<String> {
    #[cfg(debug_assertions)] // dev-nightly: tests pick a keyring; release never reads it
    if let Some(name) = std::env::var(TEST_KEYRING_ENV).ok().filter(|n| !n.is_empty()) {
        return Some(name);
    }
    #[cfg(test)]
    return Some(unit_test_ring().to_owned());
    #[cfg(not(test))]
    None
}

#[cfg(test)]
fn unit_test_ring() -> &'static str {
    static NAME: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    NAME.get_or_init(|| {
        #[cfg(target_os = "linux")]
        {
            extern "C" fn at_exit() {
                forget_test_keyring(unit_test_ring());
            }
            // SAFETY: registers a plain `extern "C" fn` the C runtime calls at `exit`.
            unsafe { libc::atexit(at_exit) };
        }
        format!("unit-p{}-{}", std::process::id(), uuid::Uuid::now_v7())
    })
}

/// Drops the test keyring `name` and every credential kept in it.
#[doc(hidden)]
pub fn forget_test_keyring(name: &str) {
    sys::forget_ring(&test_ring_description(name));
}

/// The variables of `credential` as one `NAME=value` NUL-separated list (an env's own shape).
fn payload(credential: &AgentCredential) -> Vec<u8> {
    let mut out = Vec::new();
    for (name, value) in crate::agent_credentials::launch_pairs(credential) {
        out.extend_from_slice(name.as_bytes());
        out.push(b'=');
        out.extend_from_slice(value.as_bytes());
        out.push(0);
    }
    out
}

fn parse(bytes: &[u8]) -> Option<AgentCredential> {
    let pairs: Vec<(String, String)> = bytes
        .split(|b| *b == 0)
        .filter_map(|entry| {
            let (k, v) = std::str::from_utf8(entry).ok()?.split_once('=')?;
            Some((k.to_owned(), v.to_owned()))
        })
        .collect();
    crate::agent_credentials::recovered_from_launch(&pairs)
}

/// Keeps `credential` for `session` while its agent sleeps. Whether the kernel took it.
pub(crate) fn keep(session: &str, credential: &AgentCredential) -> bool {
    let mut bytes = payload(credential);
    let kept = sys::add(test_ring().as_deref(), &description(session), &bytes);
    bytes.fill(0);
    let names: Vec<&str> = credential.names().collect();
    match &kept {
        Ok(()) => tracing::info!(
            session,
            ?names,
            "a hibernated chat's launch credential is kept in the user keyring"
        ),
        Err(e) => {
            tracing::info!(session, ?names, error = %e, "the user keyring took no launch credential: a daemon that ends before an agent carries it loses it")
        }
    }
    kept.is_ok()
}

/// The credential [`keep`] kept for `session`, if any. It stays kept until [`forget`].
pub(crate) fn read(session: &str) -> Option<AgentCredential> {
    let mut bytes = sys::read(test_ring().as_deref(), &description(session)).ok()??;
    let credential = parse(&bytes);
    bytes.fill(0);
    credential
}

/// Drops what [`keep`] kept for `session`; none kept is no error.
pub(crate) fn forget(session: &str) {
    sys::forget(test_ring().as_deref(), &description(session));
}

#[cfg(target_os = "linux")]
mod sys {
    use std::ffi::CString;
    use std::io;

    const KEY_SPEC_SESSION_KEYRING: libc::c_long = -3;
    const KEY_SPEC_USER_KEYRING: libc::c_long = -4;
    const KEYCTL_LINK: libc::c_long = 8;
    const KEYCTL_SETPERM: libc::c_long = 5;
    const KEYCTL_UNLINK: libc::c_long = 9;
    const KEYCTL_SEARCH: libc::c_long = 10;
    const KEYCTL_READ: libc::c_long = 11;
    const KEYCTL_SET_TIMEOUT: libc::c_long = 15;
    const KEYCTL_INVALIDATE: libc::c_long = 21;
    /// Possessor: everything. The user (this uid's later daemon, whose session keyring may not
    /// possess the user keyring under a service manager): view, read, write, search, setattr.
    const PERM: libc::c_long = 0x3f00_0000 | 0x002f_0000;
    /// The largest payload: one credential (`agent_credentials` bounds a value to 16 KiB) and
    /// its endpoint.
    const MAX: usize = 64 * 1024;

    fn ok(n: libc::c_long) -> io::Result<libc::c_long> {
        if n < 0 { Err(io::Error::last_os_error()) } else { Ok(n) }
    }

    /// Links the user keyring into this process's session keyring, once, so this daemon
    /// possesses the keys it adds there. A daemon a service manager started (a systemd scope or
    /// unit with a private session keyring) does not otherwise: `add_key` makes the key with the
    /// default possessor-only permissions, and the `KEYCTL_SETPERM` that would let the user read
    /// it is refused (EACCES), as is the `KEYCTL_INVALIDATE` after it. That key then stays,
    /// view-only and with no timeout, and every later `add_key` of the chat (an update of it)
    /// is refused too: the credential is never kept, and each delivery says so again.
    /// Possessing it, this daemon also repairs such a key at its next keep.
    fn possess() {
        static LINKED: std::sync::Once = std::sync::Once::new();
        LINKED.call_once(|| {
            // SAFETY: `keyctl(KEYCTL_LINK, key, ring)` with two special keyring ids.
            let linked = unsafe {
                libc::syscall(
                    libc::SYS_keyctl,
                    KEYCTL_LINK,
                    KEY_SPEC_USER_KEYRING,
                    KEY_SPEC_SESSION_KEYRING,
                )
            };
            if linked < 0 {
                let e = io::Error::last_os_error();
                tracing::info!(error = %e, "the user keyring could not be linked into the session keyring: kept credentials may be refused");
            }
        });
    }

    fn search_in(
        ring: libc::c_long,
        kind: &std::ffi::CStr,
        desc: &CString,
    ) -> io::Result<libc::c_long> {
        // SAFETY: `keyctl(KEYCTL_SEARCH, ring, type, desc, dest)` with NUL-terminated strings.
        ok(unsafe {
            libc::syscall(
                libc::SYS_keyctl,
                KEYCTL_SEARCH,
                ring,
                kind.as_ptr(),
                desc.as_ptr(),
                0 as libc::c_long,
            )
        })
    }

    fn search(ring: libc::c_long, desc: &CString) -> io::Result<libc::c_long> {
        search_in(ring, c"user", desc)
    }

    /// Sets the permissions and timeout of `key`; on a refusal, drops it.
    fn settle(key: libc::c_long, timeout_s: u32) -> io::Result<()> {
        // SAFETY: `keyctl(KEYCTL_SETPERM, key, perm)` and `keyctl(KEYCTL_SET_TIMEOUT, key, s)`.
        let set = ok(unsafe { libc::syscall(libc::SYS_keyctl, KEYCTL_SETPERM, key, PERM) })
            .and_then(|_| {
                ok(unsafe {
                    libc::syscall(
                        libc::SYS_keyctl,
                        KEYCTL_SET_TIMEOUT,
                        key,
                        timeout_s as libc::c_long,
                    )
                })
            });
        if let Err(e) = set {
            // A key another daemon cannot read, or one with no end, is not kept.
            // SAFETY: `keyctl(KEYCTL_INVALIDATE, key)`.
            unsafe { libc::syscall(libc::SYS_keyctl, KEYCTL_INVALIDATE, key) };
            return Err(e);
        }
        Ok(())
    }

    /// The keyring keys go to: the user keyring, or the test keyring `name` in it (found, else
    /// made), its timeout pushed back. `make` false: none is made, and a missing one is ENOKEY.
    fn ring(name: Option<&str>, make: bool) -> io::Result<libc::c_long> {
        let Some(name) = name else { return Ok(KEY_SPEC_USER_KEYRING) };
        let desc = CString::new(super::test_ring_description(name)).map_err(io::Error::other)?;
        let ring = match search_in(KEY_SPEC_USER_KEYRING, c"keyring", &desc) {
            Ok(ring) => ring,
            Err(e) if !make || e.raw_os_error() != Some(libc::ENOKEY) => return Err(e),
            // SAFETY: `add_key("keyring", desc, NULL, 0, ring)`: a new empty keyring. Never one
            // that exists: a keyring is not updated, `add_key` replaces it with an empty one.
            Err(_) => ok(unsafe {
                libc::syscall(
                    libc::SYS_add_key,
                    c"keyring".as_ptr(),
                    desc.as_ptr(),
                    std::ptr::null::<libc::c_void>(),
                    0usize,
                    KEY_SPEC_USER_KEYRING,
                )
            })?,
        };
        settle(ring, super::TEST_RING_TIMEOUT_S)?;
        Ok(ring)
    }

    pub(super) fn add(name: Option<&str>, desc: &str, payload: &[u8]) -> io::Result<()> {
        possess();
        let ring = ring(name, true)?;
        let desc = CString::new(desc).map_err(io::Error::other)?;
        // SAFETY: `add_key(type, desc, payload, len, ring)`; the payload outlives the call.
        let key = ok(unsafe {
            libc::syscall(
                libc::SYS_add_key,
                c"user".as_ptr(),
                desc.as_ptr(),
                payload.as_ptr().cast::<libc::c_void>(),
                payload.len(),
                ring,
            )
        })?;
        settle(key, super::TIMEOUT_S)
    }

    fn absent(e: &io::Error) -> bool {
        matches!(e.raw_os_error(), Some(libc::ENOKEY | libc::EKEYEXPIRED | libc::EKEYREVOKED))
    }

    pub(super) fn read(name: Option<&str>, desc: &str) -> io::Result<Option<Vec<u8>>> {
        possess();
        let ring = match ring(name, false) {
            Ok(ring) => ring,
            Err(e) if absent(&e) => return Ok(None),
            Err(e) => return Err(e),
        };
        let desc = CString::new(desc).map_err(io::Error::other)?;
        let key = match search(ring, &desc) {
            Ok(key) => key,
            Err(e) if absent(&e) => return Ok(None),
            Err(e) => return Err(e),
        };
        let mut buf = vec![0u8; MAX];
        // SAFETY: `keyctl(KEYCTL_READ, key, buf, len)` writes at most `len` bytes into `buf`.
        let n = ok(unsafe {
            libc::syscall(
                libc::SYS_keyctl,
                KEYCTL_READ,
                key,
                buf.as_mut_ptr().cast::<libc::c_void>(),
                buf.len(),
            )
        })? as usize;
        if n > buf.len() {
            buf.fill(0);
            return Ok(None);
        }
        buf.truncate(n);
        Ok(Some(buf))
    }

    pub(super) fn forget(name: Option<&str>, desc: &str) {
        possess();
        let Ok(ring) = ring(name, false) else { return };
        let Ok(desc) = CString::new(desc) else { return };
        drop_all(ring, c"user", &desc);
    }

    /// Drops every key `kind`/`desc` `ring` reaches: invalidated, else unlinked from `ring`.
    fn drop_all(ring: libc::c_long, kind: &std::ffi::CStr, desc: &CString) {
        while let Ok(key) = search_in(ring, kind, desc) {
            // SAFETY: `keyctl(KEYCTL_INVALIDATE, key)`, else `keyctl(KEYCTL_UNLINK, key, ring)`.
            let gone = unsafe { libc::syscall(libc::SYS_keyctl, KEYCTL_INVALIDATE, key) } == 0
                || unsafe { libc::syscall(libc::SYS_keyctl, KEYCTL_UNLINK, key, ring) } == 0;
            if !gone {
                return;
            }
        }
    }

    /// Drops the test keyring `desc`; the kernel drops the keys only it held.
    pub(super) fn forget_ring(desc: &str) {
        possess();
        let Ok(desc) = CString::new(desc) else { return };
        drop_all(KEY_SPEC_USER_KEYRING, c"keyring", &desc);
    }
}

#[cfg(not(target_os = "linux"))]
mod sys {
    use std::io;

    pub(super) fn add(_ring: Option<&str>, _desc: &str, _payload: &[u8]) -> io::Result<()> {
        Err(io::Error::new(io::ErrorKind::Unsupported, "no kernel keyring here"))
    }

    pub(super) fn read(_ring: Option<&str>, _desc: &str) -> io::Result<Option<Vec<u8>>> {
        Ok(None)
    }

    pub(super) fn forget(_ring: Option<&str>, _desc: &str) {}

    pub(super) fn forget_ring(_desc: &str) {}
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "kept_credential_tests.rs"]
mod tests;
