//! What runs on a port: the listening socket's inode from `/proc/net/tcp` and `tcp6`, the
//! process holding it from `/proc/<pid>/fd`, then that process's `cwd` and `cmdline`.

use std::fmt;
use std::path::{Path, PathBuf};

use serde::Serialize;

use crate::io::Fs;

/// TCP state `LISTEN` in `/proc/net/tcp`.
const LISTEN: &str = "0A";

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Inferred {
    pub pid: u32,
    pub dir: PathBuf,
    pub argv: Vec<String>,
    /// `argv` as one shell command.
    pub command: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum InferError {
    /// No socket listens on the port.
    NoListener { port: u16 },
    /// A socket listens, but no process this user can read holds it.
    Unseen { port: u16 },
    /// The process was found but its `cwd` or `cmdline` can't be read.
    Unreadable { port: u16, pid: u32, what: &'static str },
}

impl fmt::Display for InferError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            InferError::NoListener { port } => {
                write!(f, "nothing listens on port {port}; pass --cmd CMD and --dir DIR")
            }
            InferError::Unseen { port } => write!(
                f,
                "port {port} is held by a process this user can't see; pass --cmd CMD and --dir DIR"
            ),
            InferError::Unreadable { port, pid, what } => write!(
                f,
                "can't read the {what} of process {pid} on port {port}; pass --cmd CMD and --dir DIR"
            ),
        }
    }
}

/// The process listening on `port`, read under `proc_root` (`/proc` on a real machine).
pub fn infer(fs: &dyn Fs, proc_root: &Path, port: u16) -> Result<Inferred, InferError> {
    let mut inodes = vec![];
    for table in ["tcp", "tcp6"] {
        if let Ok(bytes) = fs.read(&proc_root.join("net").join(table)) {
            inodes.extend(listening_inodes(&String::from_utf8_lossy(&bytes), port));
        }
    }
    if inodes.is_empty() {
        return Err(InferError::NoListener { port });
    }
    let wanted: Vec<String> = inodes.iter().map(|inode| format!("socket:[{inode}]")).collect();
    let mut holders = vec![];
    let mut pids: Vec<u32> = fs
        .list(proc_root)
        .unwrap_or_default()
        .iter()
        .filter_map(|name| name.parse().ok())
        .collect();
    pids.sort_unstable();
    for pid in pids {
        let fd_dir = proc_root.join(pid.to_string()).join("fd");
        let Ok(fds) = fs.list(&fd_dir) else { continue };
        let holds = fds.iter().any(|fd| {
            fs.read_link(&fd_dir.join(fd))
                .is_ok_and(|target| wanted.iter().any(|w| target.as_os_str() == w.as_str()))
        });
        if holds {
            holders.push(pid);
        }
    }
    // Forked workers share the listening socket: the one whose parent isn't a holder too is
    // the server that was started.
    let pid = holders
        .iter()
        .copied()
        .find(|pid| parent(fs, proc_root, *pid).is_none_or(|ppid| !holders.contains(&ppid)))
        .ok_or(InferError::Unseen { port })?;
    let base = proc_root.join(pid.to_string());
    let dir = fs.read_link(&base.join("cwd")).map_err(|_| InferError::Unreadable {
        port,
        pid,
        what: "working directory",
    })?;
    let argv: Vec<String> = fs
        .read(&base.join("cmdline"))
        .map_err(|_| InferError::Unreadable { port, pid, what: "command line" })?
        .split(|b| *b == 0)
        .filter(|arg| !arg.is_empty())
        .map(|arg| String::from_utf8_lossy(arg).into_owned())
        .collect();
    if argv.is_empty() {
        return Err(InferError::Unreadable { port, pid, what: "command line" });
    }
    let command = shell_join(&argv);
    Ok(Inferred { pid, dir, argv, command })
}

/// The inodes of sockets in `table` (`/proc/net/tcp` or `tcp6` text) listening on `port`.
pub fn listening_inodes(table: &str, port: u16) -> Vec<u64> {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let port_hex = [
        HEX.get(usize::from((port >> 12) & 0xf)).copied().unwrap_or(b'0'),
        HEX.get(usize::from((port >> 8) & 0xf)).copied().unwrap_or(b'0'),
        HEX.get(usize::from((port >> 4) & 0xf)).copied().unwrap_or(b'0'),
        HEX.get(usize::from(port & 0xf)).copied().unwrap_or(b'0'),
    ];
    let mut out = Vec::new();
    for line in table.lines().skip(1) {
        let mut cols = line.split_whitespace();
        let Some(local) = cols.nth(1) else { continue };
        let Some(state) = cols.nth(1) else { continue };
        if state != LISTEN {
            continue;
        }
        let Some((_, hex_port)) = local.rsplit_once(':') else { continue };
        let port_matches = if hex_port.len() == 4 {
            hex_port.as_bytes().eq_ignore_ascii_case(&port_hex)
        } else {
            u16::from_str_radix(hex_port, 16).ok() == Some(port)
        };
        if !port_matches {
            continue;
        }
        if let Some(inode) = cols.nth(5).and_then(|f| f.parse::<u64>().ok()).filter(|&n| n != 0) {
            out.push(inode);
        }
    }
    out
}

/// The parent pid from `/proc/<pid>/stat` (the field after the `)` that ends the name).
fn parent(fs: &dyn Fs, proc_root: &Path, pid: u32) -> Option<u32> {
    let bytes = fs.read(&proc_root.join(pid.to_string()).join("stat")).ok()?;
    let text = String::from_utf8_lossy(&bytes);
    let (_, rest) = text.rsplit_once(')')?;
    rest.split_whitespace().nth(1)?.parse().ok()
}

/// `argv` quoted for `sh -c`, plain words left bare.
pub fn shell_join(argv: &[String]) -> String {
    if argv.is_empty() {
        return String::new();
    }
    let cap: usize = argv.iter().map(|a| a.len().saturating_add(3)).sum();
    let mut out = String::with_capacity(cap);
    for (idx, arg) in argv.iter().enumerate() {
        if idx > 0 {
            out.push(' ');
        }
        write_shell_quoted(&mut out, arg);
    }
    out
}

#[inline]
fn is_plain_shell_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric()
        || matches!(b, b'_' | b'@' | b'%' | b'+' | b'=' | b':' | b',' | b'.' | b'/' | b'-')
}

fn write_shell_quoted(out: &mut String, arg: &str) {
    if !arg.is_empty() && arg.bytes().all(is_plain_shell_byte) {
        out.push_str(arg);
        return;
    }
    out.push('\'');
    let mut rest = arg;
    while let Some((before, after)) = rest.split_once('\'') {
        out.push_str(before);
        out.push_str(r"'\''");
        rest = after;
    }
    out.push_str(rest);
    out.push('\'');
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn listening_inodes_handles_case_short_hex_ipv6_and_zero_inode() {
        let table = concat!(
            "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
",
            "   0: 0100007F:0bb8 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 11111 1
",
            "   1: 00000000000000000000000001000000:0BB8 00000000000000000000000000000000:0000 0A 00:00 00:00 0 1000 0 22222 1
",
            "   2: 0100007F:BB8 00000000:0000 0A 00:00 00:00 0 1000 0 33333 1
",
            "   3: 0100007F:0BB8 00000000:0000 01 00:00 00:00 0 1000 0 44444 1
",
            "   4: 0100007F:0BB8 00000000:0000 0A 00:00 00:00 0 1000 0 0 1
",
        );
        assert_eq!(listening_inodes(table, 3000), vec![11111, 22222, 33333]);
    }

    #[test]
    fn shell_join_quotes_special_empty_and_single_quotes() {
        let argv: Vec<String> = vec![
            "node".into(),
            "server.js".into(),
            "".into(),
            "hello world".into(),
            "a'b'c".into(),
            "--flag=1:2/3@4%5+6,7.8-9_0".into(),
        ];
        let expected = format!(
            "node server.js {q}{q} {q}hello world{q} {q}a{q}\\{q}{q}b{q}\\{q}{q}c{q} --flag=1:2/3@4%5+6,7.8-9_0",
            q = "'"
        );
        assert_eq!(shell_join(&argv), expected);
        assert_eq!(shell_join(&[]), "");
    }
}
