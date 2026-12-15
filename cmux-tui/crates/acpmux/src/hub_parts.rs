//! Pieces of the hub, server and peer layers that base code calls (RFD 0280): they live here, below
//! the hub, so `acpmux-base` can be cut without reaching up, and each old home re-exports them
//! (`hub/file_uploads.rs`, `hub/register.rs`, `hub/prefetch.rs`, `hub/auto_resume.rs`,
//! `server/outbound.rs`, `server/peer_status.rs`, `peer.rs`). Like `daemon_parts`.

use std::path::PathBuf;

/// Installed RAM in bytes: macOS `hw.memsize`, Linux `/proc/meminfo` `MemTotal`.
#[cfg(target_os = "macos")]
pub(crate) fn ram_total() -> Option<u64> {
    let mut bytes = 0u64;
    let mut len = std::mem::size_of::<u64>();
    // SAFETY: a NUL-terminated name and a writable u64 with its length.
    let rc = unsafe {
        libc::sysctlbyname(
            c"hw.memsize".as_ptr(),
            (&mut bytes as *mut u64).cast(),
            &mut len,
            std::ptr::null_mut(),
            0,
        )
    };
    (rc == 0 && bytes > 0).then_some(bytes)
}

#[cfg(target_os = "linux")]
pub(crate) fn ram_total() -> Option<u64> {
    let text = std::fs::read_to_string("/proc/meminfo").ok()?;
    let kb: u64 = text
        .lines()
        .find_map(|l| l.strip_prefix("MemTotal:"))?
        .split_whitespace()
        .next()?
        .parse()
        .ok()?;
    (kb > 0).then_some(kb.saturating_mul(1024))
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub(crate) fn ram_total() -> Option<u64> {
    None
}

/// The uploads root (`hub/file_uploads.rs`).
pub(crate) fn uploads_root() -> PathBuf {
    crate::config::home().join("uploads")
}

/// The folder of session `id`'s uploads; none for an id that is not a plain name.
pub(crate) fn upload_session_dir(id: &str) -> Option<PathBuf> {
    let plain =
        !id.is_empty() && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    plain.then(|| uploads_root().join(id))
}

/// The nearest of `ancestry` that `live` lists, with `socket` its inbox when one is given.
pub(crate) fn nearest_claude(
    ancestry: &[u32],
    live: &[crate::claude_peers::Peer],
    socket: Option<&std::path::Path>,
) -> Option<crate::claude_peers::Peer> {
    ancestry.iter().find_map(|pid| {
        live.iter()
            .find(|p| p.pid == *pid && socket.is_none_or(|s| p.socket.as_deref() == Some(s)))
            .cloned()
    })
}

/// `ancestry` (the caller first) up to, not including, this daemon's own pid.
pub(crate) fn below_daemon(mut ancestry: Vec<u32>) -> Vec<u32> {
    let me = std::process::id();
    if let Some(at) = ancestry.iter().position(|p| *p == me) {
        ancestry.truncate(at);
    }
    ancestry
}

/// Git's blob id of `bytes` (SHA-1 of `blob <len>\0<bytes>`), as `git hash-object` gives it.
pub fn blob_hash(bytes: &[u8]) -> String {
    use sha1::{Digest, Sha1};
    let mut h = Sha1::new();
    h.update(format!("blob {}\0", bytes.len()).as_bytes());
    h.update(bytes);
    h.finalize().iter().map(|b| format!("{b:02x}")).collect()
}

/// Whether the answer to `method` goes in the read lane ([module docs](self)).
pub(crate) fn is_cheap_read(method: &str) -> bool {
    use crate::rpc::method;
    matches!(
        method,
        method::INITIALIZE
            | method::SESSION_LIST
            | method::MUX_SESSIONS
            | method::MUX_STATUS
            | method::MUX_HARNESS_HEALTH
            | "_acpmux/host_health"
            // The agent pane's liveness probe (webviews `direct.ts` `probeDaemon`): the pane gives
            // its socket up when this goes unanswered for 15 s, so behind a huge chat's replay a
            // busy but alive daemon had every pane cut and reattach at once.
            | "_acpmux/peers"
    )
}

/// An `ssh://` peer's URL checks (`peer.rs` re-exports them).
pub(crate) mod ssh {
    /// The default WebSocket port of an `ssh://` peer.
    pub const SSH_PEER_PORT: u16 = 47811;

    /// An `ssh://` peer's ssh destination (`[user@]host`) and remote port.
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub struct SshTarget {
        pub destination: String,
        pub port: u16,
    }

    /// Parse and check `ssh://[user@]host[:port]`. Every part reaches an ssh or
    /// scp argv, and a peer URL can come from any WebSocket token holder
    /// (`_acpmux/peer_add`), so a part that ssh could read as an option or that
    /// carries anything but a name is refused: an empty user or host, one that
    /// starts with `-` (`-oProxyCommand=...`, `-F...`), whitespace or a control
    /// character, an `@` in the host, and a port that is not a plain number in
    /// 1..=65535. The reason never quotes the value (it may hold a secret).
    pub fn ssh_target(url: &str) -> Result<SshTarget, &'static str> {
        let rest = url.strip_prefix("ssh://").ok_or("not an ssh:// url")?;
        let rest = rest.strip_suffix('/').unwrap_or(rest);
        let (user, hostport) = match rest.split_once('@') {
            Some((user, hostport)) => (Some(user), hostport),
            None => (None, rest),
        };
        let bracketed = hostport.starts_with('[') && hostport.ends_with(']');
        let (host, port) = match hostport.rsplit_once(':') {
            Some((host, port)) if !bracketed => {
                let plain = !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit());
                let port = port.parse::<u16>().ok().filter(|p| plain && *p > 0);
                (host, port.ok_or("the port is not a plain number")?)
            }
            _ => (hostport, SSH_PEER_PORT),
        };
        check_ssh_part(host, "host")?;
        if host.contains('@') {
            return Err("the host has an @");
        }
        let destination = match user {
            Some(user) => {
                check_ssh_part(user, "user")?;
                format!("{user}@{host}")
            }
            None => host.to_owned(),
        };
        Ok(SshTarget { destination, port })
    }

    pub(crate) fn check_ssh_part(part: &str, what: &'static str) -> Result<(), &'static str> {
        let host = what == "host";
        if part.is_empty() {
            return Err(if host { "the host is empty" } else { "the user is empty" });
        }
        if part.starts_with('-') {
            return Err(if host {
                "the host starts with - (an ssh option)"
            } else {
                "the user starts with - (an ssh option)"
            });
        }
        // Names only: a user's ssh_config may put %h or %r into a shell command
        // (ProxyCommand, Match exec), and scp reads `/` and `:` itself.
        let name = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-');
        let plain = if let Some(inner) = part.strip_prefix('[').and_then(|p| p.strip_suffix(']')) {
            // A bracketed IPv6 address (scp strips the brackets).
            host && !inner.is_empty()
                && inner.bytes().all(|b| b.is_ascii_hexdigit() || matches!(b, b':' | b'.' | b'%'))
        } else {
            part.bytes().all(name)
        };
        if !plain {
            return Err(if host {
                "the host is not a plain name or [IPv6] address"
            } else {
                "the user is not a plain name"
            });
        }
        Ok(())
    }
}

/// `autoResumeDelaysMs`'s bounds and its checked read from the config (`hub/auto_resume.rs`).
pub(crate) mod auto_resume_delays {
    use serde_json::Value;

    /// Most attempts `autoResumeDelaysMs` may set. The default's four span about 26 minutes, which a
    /// capacity outage outlives; twelve entries of up to an hour each let a configured loop ride one
    /// out, and still bound the attempt a prompt id's suffix carries and what one cut turn writes to
    /// the log. Never a floor on the default, which stays four.
    pub const MAX_CONFIGURED_ATTEMPTS: usize = 12;

    /// Shortest and longest configured wait, in milliseconds.
    pub(crate) const MIN_DELAY_MS: u64 = 1_000;
    pub(crate) const MAX_DELAY_MS: u64 = 3_600_000;

    /// `autoResumeDelaysMs` as the config gives it, checked: see the module doc.
    pub(crate) fn delays_from_config<'de, D: serde::Deserializer<'de>>(
        d: D,
    ) -> Result<Option<Vec<u64>>, D::Error> {
        use serde::Deserialize;
        Ok(Option::<Value>::deserialize(d)?.and_then(|v| checked_delays(&v)))
    }

    pub(crate) fn checked_delays(v: &Value) -> Option<Vec<u64>> {
        let refuse = |why: String| -> Option<Vec<u64>> {
            tracing::warn!("autoResumeDelaysMs: {why}; using the default waits");
            None
        };
        let Some(items) = v.as_array() else {
            return refuse(format!("{v} is not a list of milliseconds"));
        };
        let mut delays = Vec::with_capacity(items.len());
        for item in items {
            let Some(ms) = item.as_u64() else {
                return refuse(format!(
                    "{item} is not a whole number of milliseconds of 0 or more"
                ));
            };
            delays.push(ms.clamp(MIN_DELAY_MS, MAX_DELAY_MS));
        }
        if delays.len() > MAX_CONFIGURED_ATTEMPTS
            || delays.iter().zip(items).any(|(d, i)| i.as_u64() != Some(*d))
        {
            delays.truncate(MAX_CONFIGURED_ATTEMPTS);
            tracing::warn!(
                "autoResumeDelaysMs: kept to {MAX_CONFIGURED_ATTEMPTS} attempts of 1 s to 1 h each: {delays:?}"
            );
        }
        Some(delays)
    }
}
