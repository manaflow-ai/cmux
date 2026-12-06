//! Linux remote chains enforce `sandbox/remote-chain.sb`, parsed by `rules`.
//! bwrap isolates mounts, PIDs and networking; seccomp and the user-notify
//! supervisor enforce persistence names and mutations. The proxy restricts
//! outbound ports and destinations; a dedicated forwarder allows only the
//! configured IPv4 loopback API port. Probe and session canary must both pass.

#![allow(clippy::too_many_arguments, clippy::type_complexity, clippy::result_large_err)]

/// The checked-in Seatbelt profile enforced on macOS (Seatbelt) and Linux (`rules`).
pub const PROFILE: &str = include_str!("../sandbox/remote-chain.sb");

/// The Linux sandbox source files hashed into the remote-sandbox identity.
#[cfg(target_os = "linux")]
pub const LINUX_IDENTITY_SOURCES: &[(&str, &str)] = &[
    ("bwrap.rs", include_str!("bwrap.rs")),
    ("bwrap/aliases.rs", include_str!("bwrap/aliases.rs")),
    ("bwrap/home.rs", include_str!("bwrap/home.rs")),
    ("keeper.rs", include_str!("keeper.rs")),
    ("init.rs", include_str!("init.rs")),
    ("seccomp.rs", include_str!("seccomp.rs")),
    ("proxy.rs", include_str!("proxy.rs")),
    ("supervisor.rs", include_str!("supervisor.rs")),
    ("supervisor/mutations.rs", include_str!("supervisor/mutations.rs")),
    ("supervisor/locking.rs", include_str!("supervisor/locking.rs")),
    ("lookup.rs", include_str!("lookup.rs")),
    ("rules.rs", include_str!("rules.rs")),
];

#[cfg(target_os = "linux")]
pub(crate) mod accept_errors {
    use std::io::ErrorKind::{ConnectionAborted, ConnectionReset, Interrupted, UnexpectedEof};
    use std::time::Duration;

    pub(crate) fn accept_retry_delay(error: &std::io::Error) -> Duration {
        match error.kind() {
            ConnectionAborted | ConnectionReset | Interrupted => Duration::ZERO,
            _ => Duration::from_millis(100),
        }
    }

    pub(crate) fn accept_ends_listener(error: &std::io::Error) -> bool {
        if matches!(error.raw_os_error(), Some(libc::EBADF | libc::EINVAL | libc::ENOTSOCK)) {
            return true;
        }
        error.kind() == UnexpectedEof
    }
}

#[cfg(target_os = "linux")]
pub mod bwrap;
#[cfg(target_os = "linux")]
pub mod init;
#[cfg(target_os = "linux")]
pub mod keeper;
#[cfg(target_os = "linux")]
pub mod lookup;
#[cfg(target_os = "linux")]
pub mod proxy;
#[cfg(target_os = "linux")]
pub mod rules;
#[cfg(target_os = "linux")]
pub mod seccomp;
#[cfg(target_os = "linux")]
pub mod supervisor;

/// glibc sysdeps/generic/unsecvars.h (including legacy MALLOC_CHECK_) plus
/// every LD_* control: none may reach an unsandboxed Linux exec.
#[cfg(target_os = "linux")]
pub fn loader_env_key(key: &str) -> bool {
    key.starts_with("LD_")
        || matches!(
            key,
            "GCONV_PATH"
                | "GETCONF_DIR"
                | "GLIBC_TUNABLES"
                | "HOSTALIASES"
                | "LOCALDOMAIN"
                | "LOCPATH"
                | "MALLOC_ARENA_MAX"
                | "MALLOC_ARENA_TEST"
                | "MALLOC_CHECK_"
                | "MALLOC_TCACHE_COUNT"
                | "MALLOC_TCACHE_MAX"
                | "MALLOC_TCACHE_UNSORTED_LIMIT"
                | "MALLOC_PERTURB_"
                | "MALLOC_TOP_PAD_"
                | "MALLOC_TRACE"
                | "MALLOC_MMAP_MAX_"
                | "MALLOC_MMAP_THRESHOLD_"
                | "MALLOC_TRIM_THRESHOLD_"
                | "NIS_PATH"
                | "NLSPATH"
                | "RESOLV_HOST_CONF"
                | "RES_OPTIONS"
                | "TMPDIR"
                | "TZDIR"
        )
}

/// Finite scan of inherited and explicitly merged keys; never mutates the daemon env.
#[cfg(target_os = "linux")]
pub fn scrub_loader_env(command: &mut tokio::process::Command) {
    let keys: Vec<_> = std::env::vars_os()
        .map(|(k, _)| k)
        .chain(command.as_std().get_envs().map(|(k, _)| k.to_owned()))
        .filter(|k| loader_env_key(&k.to_string_lossy()))
        .collect();
    for key in keys {
        command.env_remove(key);
    }
}
