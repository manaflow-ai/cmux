//! How `cmux device setup|start` reaches a Mac over ssh: one fixed script per call, its data on
//! stdin. Moved out of acpmux's `cli/hosts.rs` (`Remote`, `SshRemote`) and `peer.rs`
//! (`ssh_target`) with only what device setup uses.

use std::io::Write as _;
use std::process::{Command, Stdio};

use anyhow::{Context as _, Result, anyhow};

/// What a remote command answered.
#[derive(Debug, Clone, Default)]
pub(crate) struct RemoteOut {
    pub(crate) ok: bool,
    pub(crate) stdout: String,
    pub(crate) stderr: String,
}

/// How device setup reaches a machine: ssh, or a fake in tests.
pub(crate) trait Remote {
    fn host(&self) -> &str;
    /// Run one fixed script on the host; `stdin` is fed to it (data never goes into the script).
    fn exec(&self, script: &str, stdin: Option<&[u8]>) -> Result<RemoteOut>;
}

/// The ssh route `0` (`[user@]host`, checked by [`ssh_target`]).
pub(crate) struct SshRemote<'a>(pub(crate) &'a str);

impl Remote for SshRemote<'_> {
    fn host(&self) -> &str {
        self.0
    }

    fn exec(&self, script: &str, stdin: Option<&[u8]>) -> Result<RemoteOut> {
        let mut child = Command::new("ssh")
            .args(ssh_argv(self.0, script)?)
            .stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .with_context(|| format!("ssh {}", self.0))?;
        if let (Some(bytes), Some(mut pipe)) = (stdin, child.stdin.take()) {
            pipe.write_all(bytes).with_context(|| format!("ssh {}: stdin", self.0))?;
        }
        let out = child.wait_with_output().with_context(|| format!("ssh {}", self.0))?;
        Ok(RemoteOut {
            ok: out.status.success(),
            stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
        })
    }
}

/// `ssh ... -- HOST SCRIPT`: no prompt, keepalives, `--` before the destination, and the script
/// run by `/bin/sh` whatever the login shell.
fn ssh_argv(host: &str, script: &str) -> Result<Vec<String>> {
    let target = ssh_target(&format!("ssh://{host}"))
        .map_err(|why| anyhow!("refusing that ssh host: {why}"))?;
    if target.destination != host {
        return Err(anyhow!("refusing that ssh host: give the host without a port"));
    }
    let command = format!("exec /bin/sh -c '{}'", script.replace('\'', "'\\''"));
    Ok([
        "-o",
        "BatchMode=yes",
        "-o",
        "ServerAliveInterval=10",
        "-o",
        "ServerAliveCountMax=3",
        "-o",
        "ConnectTimeout=15",
        "--",
        host,
        command.as_str(),
    ]
    .map(str::to_owned)
    .to_vec())
}

/// An `ssh://` URL's ssh destination (`[user@]host`) and port.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SshTarget {
    pub(crate) destination: String,
    pub(crate) port: u16,
}

/// The default port of an `ssh://` URL that names none.
const DEFAULT_PORT: u16 = 47811;

/// Parse and check `ssh://[user@]host[:port]`. Every part reaches an ssh argv, so a part that
/// ssh could read as an option or that carries anything but a name is refused. The reason never
/// quotes the value (it may hold a secret).
pub(crate) fn ssh_target(url: &str) -> Result<SshTarget, &'static str> {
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
        _ => (hostport, DEFAULT_PORT),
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

fn check_ssh_part(part: &str, what: &'static str) -> Result<(), &'static str> {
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
    let name = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-');
    let plain = if let Some(inner) = part.strip_prefix('[').and_then(|p| p.strip_suffix(']')) {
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
