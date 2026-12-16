//! Whether the kernel's user keyring kept a chat's launch credential, for the credential tests.
//! A module of its own so `durable_agents.rs`, over its godfile budget, does not grow.

/// Whether the kernel's user keyring keeps `session`'s launch credential (`kept_credential.rs`).
/// A daemon that loads a chat the owner sent one holds it again at once, before any agent host is
/// adopted. Never on macOS; on Linux only where the keyring takes the key (not a sandbox without
/// keyrings, nor a user keyring over its quota), so a test reads it rather than assuming either.
pub(super) fn keyring_keeps(session: &str) -> bool {
    #[cfg(target_os = "linux")]
    {
        const KEY_SPEC_SESSION_KEYRING: libc::c_long = -3;
        const KEY_SPEC_USER_KEYRING: libc::c_long = -4;
        const KEYCTL_LINK: libc::c_long = 8;
        const KEYCTL_SEARCH: libc::c_long = 10;
        let desc = std::ffi::CString::new(format!("acpmux-launch-credential:{session}")).unwrap();
        // SAFETY: `keyctl(KEYCTL_LINK, user, session)`, as the daemon links it to possess its
        // keys, then `keyctl(KEYCTL_SEARCH, user, "user", desc, 0)` with NUL-terminated strings.
        unsafe {
            libc::syscall(
                libc::SYS_keyctl,
                KEYCTL_LINK,
                KEY_SPEC_USER_KEYRING,
                KEY_SPEC_SESSION_KEYRING,
            );
            libc::syscall(
                libc::SYS_keyctl,
                KEYCTL_SEARCH,
                KEY_SPEC_USER_KEYRING,
                c"user".as_ptr(),
                desc.as_ptr(),
                0 as libc::c_long,
            ) >= 0
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = session;
        false
    }
}
