//! Which box a machine credential was joined on. A home copied to another box (a VM image, a
//! restored disk, an rsync of `~/.acpmux`) carries `machine-credential.json` and `node.wg.key`,
//! and two boxes answering with one credential and one WireGuard key fight over one identity
//! (tailscale/tailscale#506: cloned `tailscaled.state` makes duplicate node keys fight; the fix
//! Tailscale gives is to re-authenticate the copy).
//!
//! The fingerprint is a domain-separated SHA-256 of the operating system's machine identity,
//! from the sources cmux-tui's host stamp reads (`cmux-tui-core`
//! `workspace_registry/host_identity.rs`): the cmux Cloud instance id, else `/etc/machine-id`
//! (or dbus's copy) on Linux, the host UUID on macOS. The raw id never rests in acpmux state.
//! A box with no OS identity (a container without a machine id) has no fingerprint, and then
//! nothing is compared.

/// The marker's name in the acpmux home (`hub/clone_boot.rs`).
pub const MARKER: &str = "clone-boot";
/// What the marker becomes once every log was read.
pub const DONE: &str = "clone-boot.done";

/// The current box's fingerprint, or None when the OS names no machine.
pub(crate) fn current() -> Option<String> {
    os_machine_identity().map(|raw| of(&raw))
}

#[cfg(test)]
thread_local! {
    /// `Some(fp)` stands in for [`machine_only`] on this thread (`Some(None)`: none).
    pub(crate) static TEST_MACHINE_ONLY: std::cell::RefCell<Option<Option<String>>> =
        const { std::cell::RefCell::new(None) };
}

/// The fingerprint of the OS machine id alone, without the cmux Cloud instance id. cmux-host
/// writes `/etc/cmux/daemon-instance-id` when it binds an instance (`cmux-host`
/// `linux/identity.rs`), so a `host join` that ran before that bind recorded this one; the
/// same box then reads the instance id at its next start.
fn machine_only() -> Option<String> {
    #[cfg(test)]
    if let Some(fp) = TEST_MACHINE_ONLY.with(|cell| cell.borrow().clone()) {
        return fp;
    }
    machine_id().map(|raw| of(&raw))
}

/// Whether a record in acpmux home `home`, joined with fingerprint `joined`, is this box, whose
/// fingerprint is `here`: the same fingerprint, or (an instance id bound since the join) the
/// fingerprint of this box's own machine id. A copy onto another box carries another machine
/// id. A Cloud fork keeps the original's machine id until it is rekeyed, so the machine id
/// alone never counts in a home cmux-host marked as a copy (`clone-boot`, or `clone-boot.done`
/// once spent: `hub/clone_boot.rs`).
pub(crate) fn same_box(home: &std::path::Path, joined: &str, here: &str) -> bool {
    if joined == here {
        return true;
    }
    let marked_copy = [MARKER, DONE].iter().any(|name| home.join(name).exists());
    !marked_copy && machine_only().is_some_and(|machine| machine == joined)
}

fn of(raw: &str) -> String {
    use sha2::{Digest as _, Sha256};
    let mut hash = Sha256::new();
    hash.update(b"acpmux machine credential host v1\0");
    hash.update(raw.as_bytes());
    let digest: [u8; 32] = hash.finalize().into();
    crate::sha256::hex_lower(&digest)
}

/// On a cmux Cloud machine, the instance id cmux-host binds before it starts the daemon
/// (`/etc/machine-id` is rekeyed later on a fork). Elsewhere the systemd machine id.
#[cfg(target_os = "linux")]
fn os_machine_identity() -> Option<String> {
    if let Ok(value) = std::fs::read_to_string("/etc/cmux/daemon-instance-id") {
        let value = value.trim();
        if !value.is_empty() && value.len() <= 256 && !value.contains(char::is_whitespace) {
            return Some(format!("cmux-instance:{value}"));
        }
    }
    machine_id()
}

#[cfg(target_os = "linux")]
fn machine_id() -> Option<String> {
    ["/etc/machine-id", "/var/lib/dbus/machine-id"].iter().find_map(|path| {
        let value = std::fs::read_to_string(path).ok()?;
        let value = value.trim();
        // systemd's first-boot placeholder and an all-zero id name no machine.
        let valid = value.len() == 32
            && value.bytes().all(|byte| byte.is_ascii_hexdigit())
            && value.bytes().any(|byte| byte != b'0');
        valid.then(|| value.to_ascii_lowercase())
    })
}

#[cfg(target_os = "macos")]
fn os_machine_identity() -> Option<String> {
    let mut uuid = [0u8; 16];
    let timeout = libc::timespec { tv_sec: 5, tv_nsec: 0 };
    // SAFETY: gethostuuid writes exactly 16 bytes into `uuid`.
    let status = unsafe { libc::gethostuuid(uuid.as_mut_ptr(), &timeout) };
    (status == 0 && uuid.iter().any(|byte| *byte != 0)).then(|| crate::sha256::hex_lower(&uuid))
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn os_machine_identity() -> Option<String> {
    None
}

/// Off Linux there is no separate instance id: the machine id is the whole identity.
#[cfg(not(target_os = "linux"))]
fn machine_id() -> Option<String> {
    os_machine_identity()
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "host_fingerprint_tests.rs"]
mod tests;
