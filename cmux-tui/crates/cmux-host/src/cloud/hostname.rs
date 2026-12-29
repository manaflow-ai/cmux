//! A Cloud machine's own hostname, set when it goes live: `cmux-` and its machine id without
//! `vm_` (`cmux-k3x9…`, 25 characters, one valid DNS label), so an agent (`hostname`, a shell
//! prompt, `cmux machine info`) can tell machines apart. Every machine booted from the image
//! said `cmux` before.

use std::fs;
use std::io::{self, Write as _};
use std::os::unix::fs::{OpenOptionsExt as _, PermissionsExt as _};
use std::path::Path;

use crate::config::Paths;

/// The hostname of machine `machine` (`vm_` and 20 base-32 characters): `cmux-` and the id's
/// characters, lower case, only `[a-z0-9-]`, at most 63 bytes. `None` for an id with nothing
/// usable in it.
pub fn for_machine(machine: &str) -> Option<String> {
    const PREFIX: &str = "cmux-";
    const MAX_CLEAN: usize = 63 - PREFIX.len();
    let id = machine.strip_prefix("vm_").unwrap_or(machine);
    let mut buf = [0u8; MAX_CLEAN];
    let mut len = 0usize;
    for b in id.bytes() {
        let low = b.to_ascii_lowercase();
        if low.is_ascii_alphanumeric() || low == b'-' {
            if let Some(slot) = buf.get_mut(len) {
                *slot = low;
                len = len.saturating_add(1);
            }
            if len == MAX_CLEAN {
                break;
            }
        }
    }
    let slice = buf.get(..len)?;
    let start = slice.iter().position(|&b| b != b'-')?;
    let end = slice.iter().rposition(|&b| b != b'-').map_or(start, |i| i.saturating_add(1));
    let clean = std::str::from_utf8(slice.get(start..end)?).ok()?;
    let mut out = String::with_capacity(PREFIX.len().saturating_add(clean.len()));
    out.push_str(PREFIX);
    out.push_str(clean);
    Some(out)
}

/// `/etc/hosts` with `name` on its `127.0.1.1` line (added when absent, others kept), so `sudo`
/// and anything else that resolves the machine's own name finds it.
pub fn hosts_with(hosts: &str, name: &str) -> String {
    let mut out = String::with_capacity(hosts.len().saturating_add(name.len()).saturating_add(16));
    let mut placed = false;
    for existing in hosts.lines() {
        if existing.split_whitespace().next() == Some("127.0.1.1") {
            if !placed {
                out.push_str("127.0.1.1\t");
                out.push_str(name);
                out.push('\n');
                placed = true;
            }
        } else {
            out.push_str(existing);
            out.push('\n');
        }
    }
    if !placed {
        out.push_str("127.0.1.1\t");
        out.push_str(name);
        out.push('\n');
    }
    out
}

/// Sets this machine's hostname for `machine`: `/etc/hostname`, `/etc/hosts`, and the kernel's
/// when the root is `/`. A machine already named so is left alone.
pub fn apply(paths: &Paths, machine: &str) -> io::Result<Option<String>> {
    let Some(name) = for_machine(machine) else { return Ok(None) };
    let etc_hostname = paths.at("/etc/hostname");
    let current = fs::read_to_string(&etc_hostname).unwrap_or_default();
    if current.trim() != name {
        write_atomic(&etc_hostname, format!("{name}\n").as_bytes(), 0o644)?;
    }
    let etc_hosts = paths.at("/etc/hosts");
    let hosts = fs::read_to_string(&etc_hosts).unwrap_or_default();
    let next = hosts_with(&hosts, &name);
    if next != hosts {
        write_atomic(&etc_hosts, next.as_bytes(), 0o644)?;
    }
    #[cfg(target_os = "linux")]
    if paths.is_system_root() {
        let kernel = fs::read_to_string("/proc/sys/kernel/hostname").unwrap_or_default();
        if kernel.trim() != name {
            // SAFETY: `name` is a valid buffer of `name.len()` bytes.
            let rc = unsafe { libc::sethostname(name.as_ptr().cast(), name.len()) };
            if rc != 0 {
                return Err(io::Error::last_os_error());
            }
        }
    }
    Ok(Some(name))
}

/// [`apply`], its outcome logged.
pub fn apply_logged(paths: &Paths, machine: &str, log: fn(&str)) {
    match apply(paths, machine) {
        Ok(Some(name)) => log(&format!("hostname: {name}")),
        Ok(None) => {}
        Err(e) => log(&format!("hostname: {e}")),
    }
}

/// `contents` into `path` through a same-directory temp file and a rename, never following a
/// symlink.
fn write_atomic(path: &Path, contents: &[u8], mode: u32) -> io::Result<()> {
    let dir = path.parent().ok_or_else(|| io::Error::other("no parent"))?;
    let name = path.file_name().ok_or_else(|| io::Error::other("no file name"))?.to_string_lossy();
    let tmp = dir.join(format!(".{name}.cmux-host-{}", std::process::id()));
    let _ = fs::remove_file(&tmp);
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(mode)
        .custom_flags(libc::O_NOFOLLOW)
        .open(&tmp)?;
    file.write_all(contents)?;
    file.set_permissions(fs::Permissions::from_mode(mode))?;
    file.sync_all()?;
    fs::rename(&tmp, path)
}

/// This machine's hostname now, for `cmux machine info`.
pub fn current() -> Option<String> {
    fs::read_to_string("/proc/sys/kernel/hostname")
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
}

#[cfg(test)]
#[path = "hostname_tests.rs"]
mod tests;
