//! Explicit checkout-owned data carried by a host move (RFD 0251).
//!
//! `.cmux/lane-data.json` registers relative directory roots. The move stages their contents
//! before freezing, sends a final rsync delta, then installs them in the new checkout. The
//! caller retires the source only after verified destination readback. Neither host must reach
//! the other: the driver relays the rsync protocol with bounded memory.

use anyhow::{Context as _, Result, anyhow, bail};
use std::path::{Component, Path};
use std::process::Stdio;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::process::Command;

const MANIFEST: &str = ".cmux/lane-data.json";
/// Quick check (size and mtime, kept by `-t`) decides what to send. It was `-c`, which read and
/// hashed every byte of every file on both hosts before sending anything; the move's own
/// manifest readback still verifies the result.
const RSYNC_FLAGS: &str = "-rlpt";
#[cfg(not(test))]
const COPY_BOUND: Duration = Duration::from_secs(2 * 3600);
#[cfg(test)]
const COPY_BOUND: Duration = Duration::from_secs(60);

pub(super) struct Data {
    /// Bytes relayed from the sender, including rsync protocol framing.
    pub bytes_copied: u64,
    pub bytes_delta: u64,
    pub roots: Vec<String>,
    manifest: Vec<u8>,
    stage: String,
    extra_stages: Vec<String>,
}

pub(super) fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// Seconds a shared ssh login outlives its last stage: covers the gap between stages of one move.
const MUX_PERSIST_SECS: u32 = 60;
/// A macOS `sun_path` holds 104 bytes with its NUL; ssh binds a name 17 bytes longer first.
const MUX_SOCKET_MAX: usize = 104 - 1 - 17;

/// ssh options that make every stage of a move to `host` ride one login (manifest, validate,
/// stage, rsync sender and receiver, cleanup): no new TCP connect, key exchange or auth each
/// time. Empty when no private socket directory fits (ssh then logs in per stage, as before).
fn mux_options(host: &str, dir: &Path) -> Vec<String> {
    use std::os::unix::fs::{DirBuilderExt as _, PermissionsExt as _};
    use sha2::{Digest as _, Sha256};
    let key: String =
        Sha256::digest(host.as_bytes()).iter().take(8).map(|b| format!("{b:02x}")).collect();
    let socket = dir.join(key);
    if socket.as_os_str().len() > MUX_SOCKET_MAX {
        return Vec::new();
    }
    let made = std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir).is_ok()
        && std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).is_ok();
    let Some(socket) = socket.to_str().filter(|_| made) else {
        return Vec::new();
    };
    vec![
        "-o".into(),
        "ControlMaster=auto".into(),
        "-o".into(),
        // ssh expands `%` in ControlPath: a literal one is written `%%`.
        format!("ControlPath={}", socket.replace('%', "%%")),
        "-o".into(),
        format!("ControlPersist={MUX_PERSIST_SECS}"),
    ]
}

#[cfg(not(test))]
fn mux_for(host: &str) -> Vec<String> {
    // Per-user directory: the socket must not be reachable by anyone else.
    let uid = unsafe { libc::geteuid() };
    mux_options(host, &std::env::temp_dir().join(format!("cmux-mv-{uid}")))
}

#[cfg(test)]
fn mux_for(_host: &str) -> Vec<String> {
    // Tests run a fake ssh: no master, no socket.
    Vec::new()
}

pub(super) fn command(ssh: Option<&str>, script: &str) -> Result<Command> {
    let mut cmd = if let Some(ssh) = ssh.filter(|s| !s.is_empty()) {
        let mut cmd = Command::new("ssh");
        let mut argv = mux_for(ssh);
        argv.extend(crate::cli::hosts::ssh_argv(ssh, script)?);
        cmd.args(argv);
        cmd
    } else {
        let mut cmd = Command::new("sh");
        cmd.args(["-c", script]);
        cmd
    };
    cmd.kill_on_drop(true);
    Ok(cmd)
}

pub(super) async fn output(ssh: Option<&str>, script: &str) -> Result<Vec<u8>> {
    let mut endpoint = Endpoint::spawn(command(ssh, script)?, None)?;
    drop(endpoint.child.stdin.take());
    let mut stdout = Vec::new();
    let mut stderr = Vec::new();
    let work = async {
        let mut out = endpoint.child.stdout.take().context("lane-data command has no stdout")?;
        let mut err = endpoint.child.stderr.take().context("lane-data command has no stderr")?;
        let (_, _, status) = tokio::try_join!(
            async { Ok::<_, anyhow::Error>(out.read_to_end(&mut stdout).await?) },
            async { Ok::<_, anyhow::Error>(err.read_to_end(&mut stderr).await?) },
            endpoint.child.wait()
        )?;
        if !status.success() {
            bail!(
                "lane-data command failed ({}): {}",
                status,
                String::from_utf8_lossy(&stderr).trim()
            );
        }
        Ok::<_, anyhow::Error>(())
    };
    let result = tokio::time::timeout(Duration::from_secs(60), work)
        .await
        .context("lane-data command timed out")
        .and_then(|result| result);
    endpoint.shutdown().await?;
    result?;
    Ok(stdout)
}

/// Relay an opaque, one-way stream with bounded protocol memory. Both process
/// statuses must succeed: a receiver receipt cannot hide a sender's final
/// consistency failure. Diagnostic and receipt bytes preserve their original form.
pub(super) async fn stream_to(
    source_ssh: Option<&str>,
    target_ssh: Option<&str>,
    source_script: &str,
    target_script: &str,
) -> Result<Vec<u8>> {
    // Resolve both commands before starting either process.
    let source = command(source_ssh, source_script)?;
    let target = command(target_ssh, target_script)?;
    let mut sender = Endpoint::spawn(source, None).context("start Git recovery sender")?;
    drop(sender.child.stdin.take());
    let mut receiver = match Endpoint::spawn(target, None) {
        Ok(receiver) => receiver,
        Err(error) => {
            sender.shutdown().await?;
            return Err(error).context("start Git recovery receiver");
        }
    };
    let mut stdout = Vec::new();
    let mut send_stderr = Vec::new();
    let mut recv_stderr = Vec::new();
    let transfer = async {
        let mut input = sender.child.stdout.take().context("Git recovery sender has no stdout")?;
        let mut output =
            receiver.child.stdin.take().context("Git recovery receiver has no stdin")?;
        let mut receipt =
            receiver.child.stdout.take().context("Git recovery receiver has no stdout")?;
        let mut send_err =
            sender.child.stderr.take().context("Git recovery sender has no stderr")?;
        let mut recv_err =
            receiver.child.stderr.take().context("Git recovery receiver has no stderr")?;
        let relay = async move {
            tokio::io::copy(&mut input, &mut output).await?;
            output.shutdown().await?;
            drop(output);
            Ok::<_, anyhow::Error>(())
        };
        let sent = async {
            let status = sender.child.wait().await?;
            if !status.success() {
                bail!("Git recovery sender failed ({status})");
            }
            Ok::<_, anyhow::Error>(())
        };
        let received = async {
            let status = receiver.child.wait().await?;
            if !status.success() {
                bail!("Git recovery receiver failed ({status})");
            }
            Ok::<_, anyhow::Error>(())
        };
        tokio::try_join!(
            relay,
            sent,
            received,
            async { Ok::<_, anyhow::Error>(receipt.read_to_end(&mut stdout).await?) },
            async { Ok::<_, anyhow::Error>(send_err.read_to_end(&mut send_stderr).await?) },
            async { Ok::<_, anyhow::Error>(recv_err.read_to_end(&mut recv_stderr).await?) }
        )?;
        Ok::<_, anyhow::Error>(())
    };
    let result = tokio::time::timeout(COPY_BOUND, transfer)
        .await
        .context("Git recovery transfer timed out; source retained")
        .and_then(|result| result);
    // Join both cleanups: a failure on one host must not cancel cleanup on the other.
    let (left, right) = tokio::join!(sender.shutdown(), receiver.shutdown());
    left?;
    right?;
    result.with_context(|| {
        format!(
            "Git recovery transfer diagnostics: {} {}",
            String::from_utf8_lossy(&send_stderr).trim(),
            String::from_utf8_lossy(&recv_stderr).trim()
        )
    })?;
    Ok(stdout)
}

fn plain_top(top: &Path) -> Result<&str> {
    let top = top.to_str().ok_or_else(|| anyhow!("lane-data checkout path is not UTF-8"))?;
    if !top.starts_with('/') || top.contains(['\n', '\r', '\0']) {
        bail!("lane-data checkout needs an absolute, single-line path");
    }
    Ok(top)
}

fn parse_manifest(bytes: &[u8]) -> Result<Vec<String>> {
    let mut roots: Vec<String> = serde_json::from_slice(bytes)
        .context(".cmux/lane-data.json must be an array of relative directory paths")?;
    for root in &roots {
        let path = Path::new(root);
        if root.is_empty()
            || root.contains(['\n', '\r', '\0'])
            || root.split('/').any(|p| p.is_empty() || p == "." || p == "..")
            || path.components().any(|c| !matches!(c, Component::Normal(_)))
            || path.to_string_lossy() != *root
        {
            bail!("lane-data roots must be plain relative directory paths");
        }
        check_path(Path::new("/"), root.as_bytes())?;
    }
    roots.sort();
    let mut seen = std::collections::BTreeSet::new();
    for root in &roots {
        if !seen.insert(root.as_str())
            || Path::new(root)
                .ancestors()
                .skip(1)
                .any(|parent| parent.to_str().is_some_and(|p| seen.contains(p)))
        {
            bail!("lane-data roots overlap");
        }
    }
    Ok(roots)
}

/// Why the secret-file rule excludes `relative` under `top`, if it does. cmux-git's rule is
/// unix-only; on Windows every path is refused, so lane data never moves unchecked.
#[cfg(unix)]
fn secret_reason(top: &Path, relative: &[u8]) -> Option<&'static str> {
    cmux_git::secrets::reason(top, relative)
}

#[cfg(not(unix))]
fn secret_reason(_top: &Path, _relative: &[u8]) -> Option<&'static str> {
    Some("the secret-file rule is unix-only, so Windows moves no lane data")
}

fn check_path(top: &Path, relative: &[u8]) -> Result<()> {
    for part in relative.split(|b| *b == b'/') {
        if [b".git".as_slice(), b".ssh", b".aws", b".gnupg", b".docker"].contains(&part) {
            bail!("lane-data contains repository metadata or a credential directory");
        }
        if let Some(why) = secret_reason(top, part) {
            bail!("lane-data contains a path excluded by the secret-file rule: {why}");
        }
    }
    if let Some(why) = secret_reason(top, relative) {
        bail!("lane-data contains a path excluded by the secret-file rule: {why}");
    }
    Ok(())
}

async fn manifest(ssh: Option<&str>, top: &str) -> Result<Option<Vec<u8>>> {
    let script = format!(
        "set -eu; cd {}; [ \"$(pwd -P)\" = {} ]; \
         if [ ! -e .cmux ]; then exit 0; fi; [ ! -L .cmux ]; \
         if [ ! -e {} ]; then exit 0; fi; [ -f {} ] && [ ! -L {} ]; printf 1; cat {}",
        quote(top),
        quote(top),
        quote(MANIFEST),
        quote(MANIFEST),
        quote(MANIFEST),
        quote(MANIFEST)
    );
    let bytes = output(ssh, &script).await?;
    Ok(bytes.strip_prefix(b"1").map(<[u8]>::to_vec))
}

async fn validate(ssh: Option<&str>, top: &str, roots: &[String]) -> Result<()> {
    // `find` does not follow symlinks; rsync -l copies their text, never their referent.
    // Root ancestors must all be physical directories within the checkout.
    let unread = tempfile::tempdir()?;
    let check_in = if ssh.is_none() { Path::new(top) } else { unread.path() };
    for root in roots {
        let full = format!("{top}/{root}");
        let script = format!(
            "set -eu; [ ! -L {p} ]; cd {p}; [ \"$(pwd -P)\" = {p} ]; find {p} \\( -type f -o -type d -o -type l \\) -print0 -o -exec printf '\\000' \\;",
            p = quote(&full)
        );
        let mut endpoint = Endpoint::spawn(command(ssh, &script)?, None)
            .context("listing registered lane data")?;
        drop(endpoint.child.stdin.take());
        let prefix = format!("{top}/");
        let work = async {
            let stdout = endpoint.child.stdout.take().context("lane-data listing has no stdout")?;
            let mut stderr =
                endpoint.child.stderr.take().context("lane-data listing has no stderr")?;
            let listing = async {
                let mut lines = BufReader::new(stdout);
                let mut file = Vec::new();
                loop {
                    file.clear();
                    if lines.read_until(0, &mut file).await? == 0 {
                        break;
                    }
                    if file.pop() != Some(0) {
                        bail!("incomplete lane-data path listing");
                    }
                    if file.is_empty() {
                        bail!(
                            "registered lane data contains an unsupported file type (only directories, regular files, and symlinks can move)"
                        );
                    }
                    let relative = file
                        .strip_prefix(prefix.as_bytes())
                        .ok_or_else(|| anyhow!("lane-data traversal left the checkout"))?;
                    check_path(check_in, relative)?;
                }
                Ok::<_, anyhow::Error>(())
            };
            let diagnostics = async {
                tokio::io::copy(&mut stderr, &mut tokio::io::stderr()).await?;
                Ok::<_, anyhow::Error>(())
            };
            let status = async {
                if !endpoint.child.wait().await?.success() {
                    bail!(
                        "registered lane-data root is not a physical directory within the checkout"
                    );
                }
                Ok::<_, anyhow::Error>(())
            };
            tokio::try_join!(listing, diagnostics, status)?;
            Ok::<_, anyhow::Error>(())
        };
        let result = tokio::time::timeout(Duration::from_secs(60), work)
            .await
            .context("lane-data validation timed out")
            .and_then(|result| result);
        endpoint.shutdown().await?;
        result?;
    }
    Ok(())
}

#[path = "session_move_endpoint.rs"]
mod endpoint_owner;
use endpoint_owner::Endpoint;

// Cancellation can bypass the shell's EXIT trap. Pin this local bridge with directory
// descriptors; remove only its two FIFO entries and its now-empty original directory.
// Remote bridges live under the move-owned stage, reclaimed by Data::cleanup on error.
struct LocalBridge {
    #[cfg(unix)]
    parent: std::fs::File,
    #[cfg(unix)]
    directory: std::fs::File,
    #[cfg(unix)]
    name: std::ffi::CString,
}

impl LocalBridge {
    fn create(path: &Path) -> Result<Self> {
        #[cfg(unix)]
        {
            use std::os::fd::{AsRawFd as _, FromRawFd as _};
            use std::os::unix::{ffi::OsStrExt as _, fs::OpenOptionsExt as _};
            let name = std::ffi::CString::new(
                path.file_name().context("lane-data bridge has no name")?.as_bytes(),
            )?;
            let parent = std::fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
                .open(path.parent().context("lane-data bridge has no parent")?)?;
            // SAFETY: parent is an open directory and name is one NUL-terminated component.
            if unsafe { libc::mkdirat(parent.as_raw_fd(), name.as_ptr(), 0o700) } != 0 {
                return Err(std::io::Error::last_os_error().into());
            }
            // SAFETY: the newly created private directory is opened without following links.
            let fd = unsafe {
                libc::openat(
                    parent.as_raw_fd(),
                    name.as_ptr(),
                    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                )
            };
            if fd < 0 {
                let error = std::io::Error::last_os_error();
                // SAFETY: remove only the empty directory this call just created.
                unsafe { libc::unlinkat(parent.as_raw_fd(), name.as_ptr(), libc::AT_REMOVEDIR) };
                return Err(error.into());
            }
            // SAFETY: openat returned this owned, valid descriptor.
            let directory = unsafe { std::fs::File::from_raw_fd(fd) };
            Ok(Self { parent, directory, name })
        }
        #[cfg(not(unix))]
        {
            let _ = path;
            bail!("local lane-data bridges require a Unix host")
        }
    }
}

impl Drop for LocalBridge {
    fn drop(&mut self) {
        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd as _;
            use std::os::unix::fs::MetadataExt as _;
            for name in [c"from-source", c"to-source"] {
                let mut stat = std::mem::MaybeUninit::<libc::stat>::uninit();
                // SAFETY: output points to a stat and lookup is relative to our pinned directory.
                let rc = unsafe {
                    libc::fstatat(
                        self.directory.as_raw_fd(),
                        name.as_ptr(),
                        stat.as_mut_ptr(),
                        libc::AT_SYMLINK_NOFOLLOW,
                    )
                };
                if rc == 0 {
                    // SAFETY: successful fstatat initialized stat.
                    let stat = unsafe { stat.assume_init() };
                    if stat.st_mode & libc::S_IFMT == libc::S_IFIFO {
                        // SAFETY: unlink exactly this FIFO, never follow a symlink or recurse.
                        unsafe { libc::unlinkat(self.directory.as_raw_fd(), name.as_ptr(), 0) };
                    }
                }
            }
            let mut stat = std::mem::MaybeUninit::<libc::stat>::uninit();
            // SAFETY: compare the parent's entry without following links to our open directory.
            let rc = unsafe {
                libc::fstatat(
                    self.parent.as_raw_fd(),
                    self.name.as_ptr(),
                    stat.as_mut_ptr(),
                    libc::AT_SYMLINK_NOFOLLOW,
                )
            };
            if rc == 0
                && let Ok(owned) = self.directory.metadata()
            {
                // SAFETY: successful fstatat initialized stat.
                let stat = unsafe { stat.assume_init() };
                #[allow(clippy::unnecessary_cast, reason = "st_dev is i32 on macOS, u64 on Linux")]
                let (dev, ino) = (stat.st_dev as u64, stat.st_ino as u64);
                if dev == owned.dev() && ino == owned.ino() {
                    // SAFETY: remove the original directory only if empty; no recursive cleanup.
                    unsafe {
                        libc::unlinkat(
                            self.parent.as_raw_fd(),
                            self.name.as_ptr(),
                            libc::AT_REMOVEDIR,
                        )
                    };
                }
            }
        }
    }
}

fn endpoint(ssh: Option<&str>, path: &str, sender: bool) -> Result<Endpoint> {
    let bridge = if sender {
        None
    } else {
        Some(
            Path::new(path)
                .parent()
                .context("lane-data target has no parent directory")?
                .join(format!(".acpmux-rsync-{}", uuid::Uuid::now_v7())),
        )
    };
    let local_bridge = if ssh.is_none_or(str::is_empty) {
        bridge.as_deref().map(LocalBridge::create).transpose()?
    } else {
        None
    };
    // One real receiver client and one sender server. The remote-shell child forwards
    // protocol bytes over SSH stdio through private pipes; it needs no peer connectivity.
    // Protocol 29 also supports the rsync bundled with older macOS installations.
    let script = if sender {
        format!("exec rsync --server --sender --protocol=29 {RSYNC_FLAGS} . {}/", quote(path))
    } else {
        // rsync owns its remote-shell child's descriptors, so a relay cannot rely on
        // arbitrary inherited fd numbers surviving that exec. Private named pipes
        // connect the remote shell to SSH stdio without descriptor inheritance.
        let bridge_path = bridge.as_deref().context("lane-data receiver bridge is absent")?;
        // Sender EOF must end the remote shell: rsync waits for this child before
        // closing its input, so waiting for client EOF instead creates a cycle.
        // Apple rsync gives its remote shell a nonblocking socket even with
        // --blocking-io. Restore blocking mode on the child's socket endpoint
        // before BSD cat reads it; the rsync parent's socket is independent.
        let relay_body = r#"exec 5<&0; cat <&5 > "$ACPMUX_MOVE_RSYNC_BRIDGE/to-source" & pump=$!; exec 5<&-; cat < "$ACPMUX_MOVE_RSYNC_BRIDGE/from-source"; rc=$?; kill "$pump" 2>/dev/null || :; wait "$pump" 2>/dev/null || :; exit "$rc""#;
        // rsync parses -e itself: avoid POSIX apostrophe escapes in both fixed args.
        let relay = format!(
            "python3 -c {} {}",
            quote(
                r#"import os,sys; os.set_blocking(0,True); os.set_blocking(1,True); os.execvp("sh",["sh","-c",sys.argv[1],"sh"])"#
            ),
            quote(relay_body)
        );
        format!(
            r#"set -eu
umask 077
bridge={bridge}
{create_bridge}
export ACPMUX_MOVE_RSYNC_BRIDGE="$bridge"
left=; right=
cleanup() {{
  trap - EXIT HUP INT TERM
  for pid in "$left" "$right"; do
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fi
  done
  python3 -c 'import os,sys; p=sys.argv[1]; [os.unlink(p+"/"+n) for n in ("from-source","to-source") if os.path.exists(p+"/"+n)]; os.rmdir(p)' "$bridge"
}}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
mkfifo "$bridge/from-source" "$bridge/to-source"
exec 5<&0 6>&1
cat <&5 > "$bridge/from-source" & left=$!
cat < "$bridge/to-source" >&6 & right=$!
exec 5<&- 6>&-
rsync --protocol=29 {flags} --delete --blocking-io -e {relay} -- relay:/ {path}/ >/dev/null
"#,
            flags = RSYNC_FLAGS,
            relay = quote(&relay),
            path = quote(path),
            bridge = quote(bridge_path.to_str().context("lane-data bridge is not UTF-8")?),
            create_bridge = if local_bridge.is_some() { ":" } else { "mkdir -- \"$bridge\"" },
        )
    };
    let mut cmd = command(ssh, &script)?;
    cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::inherit());
    Endpoint::spawn(cmd, local_bridge)
}

async fn copy(source: Option<&str>, target: &str, from: &str, to: &str) -> Result<u64> {
    let mut sender = endpoint(source, from, true)?;
    let mut receiver = match endpoint(Some(target), to, false) {
        Ok(receiver) => receiver,
        Err(error) => {
            sender.shutdown().await?;
            return Err(error);
        }
    };
    let mut send_out =
        sender.child.stdout.take().ok_or_else(|| anyhow!("rsync sender has no stdout"))?;
    let mut send_in =
        sender.child.stdin.take().ok_or_else(|| anyhow!("rsync sender has no stdin"))?;
    let mut recv_out =
        receiver.child.stdout.take().ok_or_else(|| anyhow!("rsync receiver has no stdout"))?;
    let mut recv_in =
        receiver.child.stdin.take().ok_or_else(|| anyhow!("rsync receiver has no stdin"))?;
    let mut send_err = sender.child.stderr.take().context("rsync sender has no stderr")?;
    let mut recv_err = receiver.child.stderr.take().context("rsync receiver has no stderr")?;
    let work = async {
        let to_receiver = async move {
            let n = tokio::io::copy(&mut send_out, &mut recv_in).await?;
            recv_in.shutdown().await?;
            drop(recv_in);
            Ok::<_, anyhow::Error>(n)
        };
        let to_sender = async move {
            tokio::io::copy(&mut recv_out, &mut send_in).await?;
            send_in.shutdown().await?;
            drop(send_in);
            Ok::<_, anyhow::Error>(())
        };
        // A failed endpoint must end the relay immediately, rather than wait for
        // protocol EOF from a peer which can no longer complete its handshake.
        let left = async {
            let status = sender.child.wait().await?;
            if !status.success() {
                bail!("lane-data rsync sender failed ({status})");
            }
            Ok::<_, anyhow::Error>(())
        };
        let right = async {
            let status = receiver.child.wait().await?;
            if !status.success() {
                bail!("lane-data rsync receiver failed ({status})");
            }
            Ok::<_, anyhow::Error>(())
        };
        // Drain both diagnostic pipes concurrently with the protocol: owned
        // endpoints retain a duplicate reader only to observe writer lifetime.
        let send_diagnostics = async {
            tokio::io::copy(&mut send_err, &mut tokio::io::stderr()).await?;
            Ok::<_, anyhow::Error>(())
        };
        let recv_diagnostics = async {
            tokio::io::copy(&mut recv_err, &mut tokio::io::stderr()).await?;
            Ok::<_, anyhow::Error>(())
        };
        let (sent, (), (), (), (), ()) = tokio::try_join!(
            to_receiver,
            to_sender,
            left,
            right,
            send_diagnostics,
            recv_diagnostics
        )?;
        Ok::<_, anyhow::Error>(sent)
    };
    let result = tokio::time::timeout(COPY_BOUND, work)
        .await
        .context("lane-data copy timed out")
        .and_then(|result| result);
    let (left, right) = tokio::join!(sender.shutdown(), receiver.shutdown());
    left?;
    right?;
    result
}

// Return the physical spelling at creation: macOS /tmp and configured parent
// aliases must not reach the later O_NOFOLLOW publication walk.
const CREATE_STAGE_SCRIPT: &str = r#"
set -eu
command -v rsync >/dev/null
command -v python3 >/dev/null
umask 077
d="${ACPMUX_MOVE_STAGE_DIR:-$HOME/.cache/moves}"
mkdir -p -- "$d"
cd -- "$d"
d=$(pwd -P)
mktemp -d "$d/lane-data.XXXXXXXX"
"#;

pub(super) async fn precopy(
    source_ssh: Option<&str>,
    target_ssh: &str,
    top: &Path,
) -> Result<Option<Data>> {
    let top = plain_top(top)?;
    let Some(bytes) = manifest(source_ssh, top).await? else { return Ok(None) };
    let roots = parse_manifest(&bytes)?;
    validate(source_ssh, top, &roots).await?;
    output(source_ssh, "command -v rsync >/dev/null").await?;
    let stage = output(Some(target_ssh), CREATE_STAGE_SCRIPT).await?;
    let stage = String::from_utf8(stage)?.trim_end().to_owned();
    plain_top(Path::new(&stage))?;
    let mut data = Data {
        bytes_copied: 0,
        bytes_delta: 0,
        roots,
        manifest: bytes,
        stage,
        extra_stages: Vec::new(),
    };
    let result = async {
        for (i, root) in data.roots.iter().enumerate() {
            let to = format!("{}/{i}", data.stage);
            output(Some(target_ssh), &format!("mkdir -- {}", quote(&to))).await?;
            data.bytes_copied +=
                copy(source_ssh, target_ssh, &format!("{top}/{root}"), &to).await?;
        }
        Ok::<_, anyhow::Error>(())
    }
    .await;
    if let Err(error) = result {
        let _ = data.cleanup(target_ssh).await;
        return Err(error);
    }
    Ok(Some(data))
}

// Directory descriptors anchor every lookup so a symlink swap cannot redirect publication.
// Worktree placement is only authoritative after prepare. If pre-copy landed on
// another rename domain, reserve a private stage in the physical checkout before
// the frozen delta. Bind mounts can report equal device IDs yet refuse renames.
// Nested mount points still fail the per-root install guard.
const CHECKOUT_STAGE_SCRIPT: &str = r#"
import errno, os, sys, uuid
TOP, STAGE = sys.argv[1:3]
flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
def physical(path):
    if not path.startswith('/'):
        raise RuntimeError('lane-data staging requires an absolute physical path')
    fd = os.open('/', flags)
    try:
        for part in path.split('/')[1:]:
            if part in ('', '.', '..'):
                raise RuntimeError('unsafe lane-data stage component')
            nxt = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = nxt
        return fd
    except BaseException:
        os.close(fd)
        raise
top, stage = physical(TOP), physical(STAGE)
try:
    name = '.acpmux-lane-stage-' + uuid.uuid4().hex
    os.mkdir(name, mode=0o700, dir_fd=top)
    local = os.open(name, flags, dir_fd=top)
    probe = 'rename-probe-' + uuid.uuid4().hex
    keep = False
    try:
        if os.fstat(top).st_dev != os.fstat(stage).st_dev:
            keep = True
        else:
            # Equal st_dev does not imply equal mount identity (Linux bind mounts).
            # Probe only a fresh empty owned directory, never transferred data.
            os.mkdir(probe, mode=0o700, dir_fd=stage)
            try:
                os.rename(probe, probe, src_dir_fd=stage, dst_dir_fd=local)
            except OSError as error:
                os.rmdir(probe, dir_fd=stage)
                if error.errno != errno.EXDEV:
                    raise
                keep = True
            else:
                os.rmdir(probe, dir_fd=local)
        if keep:
            print(TOP + '/' + name)
    finally:
        os.close(local)
        if not keep:
            os.rmdir(name, dir_fd=top)
finally:
    os.close(stage)
    os.close(top)
"#;

// A local copy on an SSH peer has no network I/O of its own. Keep a control
// pipe open and supervise its process group remotely so driver cancellation
// cannot leave rsync writing after the move has aborted.
const LOCAL_COPY_SCRIPT: &str = r#"
import os, select, signal, subprocess, sys, time
source, target, bound, remote = sys.argv[1:5]
remote = remote == '1'
stopping = False
def stop(signum, frame):
    global stopping
    stopping = True
for signum in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):
    signal.signal(signum, stop)
# Keep the remote group leader alive (or unreaped) until group cleanup. The
# private stdout pipe reports rsync's status; stdin holds the leader open.
script = 'rsync -a --delete -- "$1/" "$2/" >&2; rc=$?; printf "%s\\n" "$rc"; IFS= read -r release'
child = subprocess.Popen(['sh', '-c', script, 'lane-copy', source, target],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         start_new_session=remote)
result = None
try:
    deadline = time.monotonic() + float(bound)
    while result is None:
        if stopping:
            raise RuntimeError('lane-data local-copy supervisor was stopped')
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise RuntimeError('destination-local lane-data copy timed out')
        ready, _, _ = select.select([sys.stdin, child.stdout], [], [], min(0.2, remaining))
        if sys.stdin in ready and not os.read(sys.stdin.fileno(), 1):
            raise RuntimeError('lane-data move driver disconnected')
        if child.stdout in ready:
            status = child.stdout.readline(20)
            if not status or not status.strip().isdigit():
                raise RuntimeError('destination-local rsync status missing')
            result = int(status)
finally:
    if remote:
        # The unreaped leader reserves this group id. A group signal can miss
        # a concurrent fork on Darwin, so drain live members before reaping it.
        cleanup_deadline = time.monotonic() + 5
        while True:
            try: os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError: pass
            # Numeric -g selects the new session on Linux and group on Darwin;
            # force Darwin's documented selector, not BSD compatibility mode.
            # This owned leader starts both, and rsync stays in that group.
            remaining = cleanup_deadline - time.monotonic()
            if remaining <= 0:
                raise RuntimeError('lane-data child cleanup timed out')
            members = subprocess.run(['ps', '-o', 'stat=', '-g', str(child.pid)],
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     env=dict(os.environ, COMMAND_MODE='unix2003'),
                                     timeout=min(1, remaining), check=False)
            if members.returncode not in (0, 1) or members.stderr:
                raise RuntimeError('cannot verify lane-data child cleanup')
            if not any(not row.startswith(b'Z') for row in members.stdout.split()):
                break
            if time.monotonic() >= cleanup_deadline:
                raise RuntimeError('lane-data child cleanup timed out')
            time.sleep(0.01)
    elif result is None or result:
        # Local children share Endpoint's group so cancellation kills them too.
        os.killpg(os.getpgrp(), signal.SIGKILL)
    child.stdin.close()
    child.wait(timeout=5)
if result:
    raise RuntimeError('destination-local rsync failed: ' + str(result))
"#;

// Both kernels provide an atomic no-replace directory rename; unsupported kernels fail closed.
const INSTALL_SCRIPT: &str = r#"
import ctypes, json, os, sys
TOP, STAGE = sys.argv[1:3]
ROOTS = json.loads(sys.argv[3])
FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
libc = ctypes.CDLL(None, use_errno=True)
if sys.platform.startswith('linux'):
    rename = getattr(libc, 'renameat2', None)
    flag = 1
elif sys.platform == 'darwin':
    rename = getattr(libc, 'renameatx_np', None)
    flag = 4
else:
    rename = None
if rename is None:
    raise RuntimeError('atomic no-replace lane-data publication is unsupported on this host')
rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
rename.restype = ctypes.c_int

def move(src_fd, src, dst_fd, dst):
    if rename(src_fd, os.fsencode(src), dst_fd, os.fsencode(dst), flag):
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e), dst)

def descend(base, components, create=False):
    fd = os.dup(base)
    try:
        for name in components:
            if name in ('', '.', '..'):
                raise RuntimeError('unsafe lane-data directory component')
            if create:
                try: os.mkdir(name, mode=0o755, dir_fd=fd)
                except FileExistsError: pass
            nxt = os.open(name, FLAGS, dir_fd=fd)
            os.close(fd)
            fd = nxt
        return fd
    except BaseException:
        os.close(fd)
        raise

def absolute(path):
    if not path.startswith('/'):
        raise RuntimeError('lane-data publication requires an absolute physical path')
    root = os.open('/', FLAGS)
    try: return descend(root, path.split('/')[1:])
    finally: os.close(root)

def identity(fd, name):
    st = os.stat(name, dir_fd=fd, follow_symlinks=False)
    return st.st_dev, st.st_ino

top, stage = absolute(TOP), absolute(STAGE)
parents, published = [], []
try:
    for i, root in enumerate(ROOTS):
        parts = root.split('/')
        parent = descend(top, parts[:-1], create=True)
        parents.append((parent, parts[-1], str(i)))
        if os.fstat(stage).st_dev != os.fstat(parent).st_dev:
            raise RuntimeError('lane-data destination parent and checkout-local stage are on different filesystems; use a destination without nested mount points')
        try: os.stat(parts[-1], dir_fd=parent, follow_symlinks=False)
        except FileNotFoundError: pass
        else: raise RuntimeError('lane-data destination already exists: ' + root + '; source is retained; use a fresh destination checkout')
    for parent, leaf, index in parents:
        # Reopen the parent physically just before the atomic rename as well.
        current = descend(top, ROOTS[int(index)].split('/')[:-1])
        try:
            a, b = os.fstat(current), os.fstat(parent)
            if (a.st_dev, a.st_ino) != (b.st_dev, b.st_ino):
                raise RuntimeError('lane-data destination parent changed during publication')
        finally: os.close(current)
        owned = identity(stage, index)
        move(stage, index, parent, leaf)
        published.append((parent, leaf, index, owned))
except BaseException:
    failures = []
    for parent, leaf, index, owned in reversed(published):
        try:
            if identity(parent, leaf) != owned:
                raise RuntimeError('published lane-data root changed identity')
            move(parent, leaf, stage, index)
        except BaseException as error:
            failures.append(str(error))
    if failures:
        raise RuntimeError('lane-data rollback failed; destination recovery roots retained: ' + '; '.join(failures))
    raise
finally:
    for parent, _, _ in parents: os.close(parent)
    os.close(stage)
    os.close(top)
"#;

fn install_script(top: &str, stage: &str, roots: &[String]) -> Result<String> {
    Ok(format!(
        "python3 -c {} {} {} {}",
        quote(INSTALL_SCRIPT),
        quote(top),
        quote(stage),
        quote(&serde_json::to_string(roots)?)
    ))
}

impl Data {
    async fn colocate_stage(&mut self, target_ssh: &str, target_top: &str) -> Result<()> {
        let script = format!(
            "python3 -c {} {} {}",
            quote(CHECKOUT_STAGE_SCRIPT),
            quote(target_top),
            quote(&self.stage)
        );
        let bytes = output(Some(target_ssh), &script).await?;
        let stage = String::from_utf8(bytes)?.trim_end().to_owned();
        if stage.is_empty() {
            return Ok(());
        }
        plain_top(Path::new(&stage))?;
        // Record the reservation before starting the copy: the caller cleans it
        // on every finish error, while the original remains recoverable.
        self.extra_stages.push(stage.clone());
        let script = format!(
            "python3 -c {} {} {} {} {}",
            quote(LOCAL_COPY_SCRIPT),
            quote(&self.stage),
            quote(&stage),
            COPY_BOUND.as_secs(),
            u8::from(!target_ssh.is_empty())
        );
        let mut cmd = command(Some(target_ssh), &script)?;
        cmd.stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::inherit());
        let mut endpoint = Endpoint::spawn(cmd, None)?;
        // Child::wait closes its stdin unless we retain this handle separately.
        let _control = endpoint.child.stdin.take().context("local-copy control pipe missing")?;
        let mut diagnostics = endpoint.child.stderr.take().context("local-copy stderr missing")?;
        let work = async {
            let drain = async {
                tokio::io::copy(&mut diagnostics, &mut tokio::io::stderr()).await?;
                Ok::<_, anyhow::Error>(())
            };
            let (status, ()) = tokio::try_join!(endpoint.child.wait(), drain)?;
            Ok::<_, anyhow::Error>(status)
        };
        let status = tokio::time::timeout(COPY_BOUND, work)
            .await
            .context("destination-local lane-data copy timed out; source retained")
            .and_then(|status| status);
        endpoint.shutdown().await.context("destination-local copy cleanup; source retained")?;
        let status = status?;
        if !status.success() {
            bail!("destination-local lane-data copy failed ({status}); source retained");
        }
        let retained = self.extra_stages.last_mut().context("reserved stage missing")?;
        *retained = std::mem::replace(&mut self.stage, stage);
        Ok(())
    }

    pub(super) fn paths(&self) -> Vec<String> {
        self.roots.clone()
    }

    pub(super) async fn finish(
        &mut self,
        source_ssh: Option<&str>,
        target_ssh: &str,
        source_top: &Path,
        target_top: &Path,
    ) -> Result<()> {
        let source_top = plain_top(source_top)?;
        let target_top = plain_top(target_top)?;
        if manifest(source_ssh, source_top).await?.as_deref() != Some(self.manifest.as_slice()) {
            bail!("lane-data registration changed before the freeze; retry the move");
        }
        validate(source_ssh, source_top, &self.roots).await?;
        self.colocate_stage(target_ssh, target_top).await?;
        for (i, root) in self.roots.iter().enumerate() {
            self.bytes_delta += copy(
                source_ssh,
                target_ssh,
                &format!("{source_top}/{root}"),
                &format!("{}/{i}", self.stage),
            )
            .await?;
        }
        // Atomic no-replace publication keeps concurrent destination roots intact.
        output(Some(target_ssh), &install_script(target_top, &self.stage, &self.roots)?).await?;
        if let Err(e) = self.cleanup(target_ssh).await {
            tracing::warn!(error = %e, "lane-data stage cleanup failed after install");
        }
        Ok(())
    }

    pub(super) async fn cleanup(&self, target_ssh: &str) -> Result<()> {
        let mut errors = Vec::new();
        for stage in self.extra_stages.iter().chain(std::iter::once(&self.stage)) {
            if let Err(error) =
                output(Some(target_ssh), &format!("rm -rf -- {}", quote(stage))).await
            {
                errors.push(error.to_string());
            }
        }
        if !errors.is_empty() {
            bail!("lane-data stage cleanup failed: {}", errors.join("; "));
        }
        Ok(())
    }
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_data_tests.rs"]
mod tests;

#[cfg(all(test, unix))]
mod mux_tests {
    use super::*;

    #[test]
    fn every_stage_to_a_host_shares_one_private_socket() {
        let dir = std::env::temp_dir().join(format!("cmux-mv-t-{}", uuid::Uuid::now_v7().simple()));
        let a = mux_options("mac-a", &dir);
        assert_eq!(a, mux_options("mac-a", &dir), "same host, same socket");
        assert_ne!(a, mux_options("mac-b", &dir), "another host, another socket");
        assert!(a.contains(&"ControlMaster=auto".to_owned()));
        assert!(a.iter().any(|o| o.starts_with("ControlPath=") && o.contains("cmux-mv-t-")));
        assert!(a.contains(&format!("ControlPersist={MUX_PERSIST_SECS}")));
        let mode = std::fs::metadata(&dir).unwrap().permissions();
        use std::os::unix::fs::PermissionsExt as _;
        assert_eq!(mode.mode() & 0o777, 0o700);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_socket_path_too_long_for_unix_falls_back_to_no_mux() {
        let dir = Path::new("/tmp").join("x".repeat(100));
        assert!(mux_options("mac-a", &dir).is_empty());
    }

    #[test]
    fn rsync_quick_check_is_size_and_mtime_not_checksum() {
        assert!(RSYNC_FLAGS.contains('t'));
        assert!(!RSYNC_FLAGS.contains('c'), "-c hashes every byte on both hosts");
    }
}

#[cfg(all(test, acpmux_tests_cli, unix))]
mod endpoint_lifecycle_tests {
    use super::*;

    async fn blocked_endpoint(
        parent: &Path,
    ) -> (Endpoint, tokio::process::ChildStdout, std::path::PathBuf) {
        let path = parent.join(format!(".acpmux-rsync-{}", uuid::Uuid::now_v7()));
        let bridge = LocalBridge::create(&path).unwrap();
        // The background child holds stdout while blocked opening the FIFO. EOF
        // after cancellation therefore proves the entire owned group was ended.
        let script = format!(
            "mkfifo {p}/from-source {p}/to-source; cat < {p}/from-source & printf ready; wait",
            p = quote(path.to_str().unwrap())
        );
        let mut cmd = command(None, &script).unwrap();
        cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::inherit());
        let mut endpoint = Endpoint::spawn(cmd, Some(bridge)).unwrap();
        let mut stdout = endpoint.child.stdout.take().unwrap();
        let mut ready = [0; 5];
        tokio::time::timeout(Duration::from_secs(2), stdout.read_exact(&mut ready))
            .await
            .expect("fixture starts within its bound")
            .unwrap();
        assert_eq!(&ready, b"ready");
        (endpoint, stdout, path)
    }

    async fn assert_ended(mut stdout: tokio::process::ChildStdout, bridge: &Path) {
        let mut remaining = Vec::new();
        tokio::time::timeout(Duration::from_secs(2), stdout.read_to_end(&mut remaining))
            .await
            .expect("no descendant may retain the endpoint pipe")
            .unwrap();
        assert!(!bridge.exists(), "owned bridge must be reclaimed after cancellation");
    }

    #[tokio::test]
    async fn cancellation_kills_owned_fifo_waiters_and_reclaims_the_bridge() {
        let parent = tempfile::tempdir().unwrap();
        let (endpoint, stdout, bridge) = blocked_endpoint(parent.path()).await;
        let result = tokio::time::timeout(Duration::from_millis(10), async move {
            let _endpoint = endpoint;
            std::future::pending::<()>().await;
        })
        .await;
        assert!(result.is_err());
        assert_ended(stdout, &bridge).await;
    }

    #[test]
    fn runtime_shutdown_does_not_abandon_endpoint_descendants() {
        use std::io::Read as _;
        use std::os::fd::OwnedFd;
        let parent = tempfile::tempdir().unwrap();
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let (endpoint, stdout, bridge) = runtime.block_on(blocked_endpoint(parent.path()));
        let pipe: OwnedFd = stdout.into_owned_fd().unwrap();
        drop(runtime);
        let (done, receipt) = std::sync::mpsc::channel();
        let reader = std::thread::spawn(move || {
            let mut file = std::fs::File::from(pipe);
            let mut tail = Vec::new();
            let _ = done.send(file.read_to_end(&mut tail));
        });
        drop(endpoint);
        assert_eq!(
            receipt
                .recv_timeout(Duration::from_secs(3))
                .expect("cleanup survives the async runtime")
                .unwrap(),
            0
        );
        reader.join().unwrap();
        assert!(!bridge.exists(), "owned bridge is reclaimed without a runtime");
    }

    #[tokio::test]
    async fn receiver_spawn_failure_also_ends_the_already_started_sender() {
        let parent = tempfile::tempdir().unwrap();
        let (sender, stdout, bridge) = blocked_endpoint(parent.path()).await;
        let result = {
            let _sender = sender;
            Endpoint::spawn(Command::new(parent.path().join("absent-executable")), None)
        };
        assert!(result.is_err());
        assert_ended(stdout, &bridge).await;
    }

    #[tokio::test]
    async fn a_completed_endpoint_cleanup_accepts_independent_writer_exit() {
        use tokio::io::AsyncReadExt;

        for diagnostics in ["", "buffered diagnostics"] {
            let cmd = command(None, &format!("printf %s {} >&2", quote(diagnostics))).unwrap();
            let mut endpoint = Endpoint::spawn(cmd, None).unwrap();
            assert!(
                tokio::time::timeout(Duration::from_secs(2), endpoint.child.wait())
                    .await
                    .expect("fixture exit is bounded")
                    .unwrap()
                    .success()
            );
            assert!(endpoint.child.id().is_none());
            // Observe writer closure even with unread diagnostics and after
            // Darwin refuses a repeated signal to the already-ended group.
            tokio::time::timeout(Duration::from_secs(2), endpoint.shutdown())
                .await
                .expect("completed endpoint cleanup is bounded")
                .unwrap();
            let mut observed = Vec::new();
            tokio::time::timeout(
                Duration::from_secs(2),
                endpoint.child.stderr.as_mut().unwrap().read_to_end(&mut observed),
            )
            .await
            .expect("diagnostics reach EOF")
            .unwrap();
            assert_eq!(observed, diagnostics.as_bytes());
        }
    }

    #[test]
    fn bridge_cleanup_preserves_unexpected_files_and_symlink_targets() {
        use std::os::unix::fs::symlink;
        let parent = tempfile::tempdir().unwrap();
        let outside = parent.path().join("outside");
        std::fs::write(&outside, b"keep outside").unwrap();
        let path = parent.path().join("bridge");
        let bridge = LocalBridge::create(&path).unwrap();
        std::fs::write(path.join("from-source"), b"unexpected file").unwrap();
        symlink(&outside, path.join("to-source")).unwrap();
        drop(bridge);
        assert_eq!(std::fs::read(path.join("from-source")).unwrap(), b"unexpected file");
        assert!(path.join("to-source").symlink_metadata().unwrap().file_type().is_symlink());
        assert_eq!(std::fs::read(outside).unwrap(), b"keep outside");
    }
    #[tokio::test]
    async fn copy_accepts_source_and_bridge_paths_with_spaces_and_apostrophes() {
        // The sender exits first; completion must not wait for the client to close stdin.
        let source = tempfile::Builder::new().prefix("source with ' quote ").tempdir().unwrap();
        let target = tempfile::Builder::new().prefix("target with ' quote ").tempdir().unwrap();
        let from = std::fs::canonicalize(source.path()).unwrap();
        let parent = std::fs::canonicalize(target.path()).unwrap();
        let to = parent.join("destination with ' quote");
        std::fs::create_dir(&to).unwrap();
        std::fs::write(from.join("payload"), b"quoted paths").unwrap();
        tokio::time::timeout(
            Duration::from_secs(10),
            copy(None, "", from.to_str().unwrap(), to.to_str().unwrap()),
        )
        .await
        .expect("quoted-path fixture is bounded")
        .unwrap();
        assert_eq!(std::fs::read(to.join("payload")).unwrap(), b"quoted paths");
        assert_eq!(std::fs::read_dir(parent).unwrap().count(), 1, "bridge was reclaimed");
    }
}
