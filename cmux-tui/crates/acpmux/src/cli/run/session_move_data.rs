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
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::process::{Child, Command};

const MANIFEST: &str = ".cmux/lane-data.json";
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
}

pub(super) fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

pub(super) fn command(ssh: Option<&str>, script: &str) -> Result<Command> {
    let mut cmd = if let Some(ssh) = ssh.filter(|s| !s.is_empty()) {
        let mut cmd = Command::new("ssh");
        cmd.args(crate::cli::hosts::ssh_argv(ssh, script)?);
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
    let mut cmd = command(ssh, script)?;
    let out = tokio::time::timeout(Duration::from_secs(60), cmd.output())
        .await
        .context("lane-data command timed out")??;
    if !out.status.success() {
        bail!(
            "lane-data command failed ({}): {}",
            out.status,
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    Ok(out.stdout)
}

/// Relay an opaque, one-way stream with bounded memory. Both process statuses must
/// succeed: a receiver receipt alone cannot hide a sender's final consistency failure.
pub(super) async fn stream_to(
    source_ssh: Option<&str>,
    target_ssh: Option<&str>,
    source_script: &str,
    target_script: &str,
) -> Result<Vec<u8>> {
    let mut sender = command(source_ssh, source_script)?;
    sender.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut receiver = command(target_ssh, target_script)?;
    receiver.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut sender = sender.spawn().context("start Git recovery sender")?;
    let mut receiver = receiver.spawn().context("start Git recovery receiver")?;
    let mut input = sender.stdout.take().context("Git recovery sender has no stdout")?;
    let mut output = receiver.stdin.take().context("Git recovery receiver has no stdin")?;
    let relay = async move {
        tokio::io::copy(&mut input, &mut output).await?;
        output.shutdown().await?;
        drop(output);
        Ok::<_, anyhow::Error>(())
    };
    let transfer = async move {
        let (_, sent, received) = tokio::try_join!(
            relay,
            async { Ok::<_, anyhow::Error>(sender.wait_with_output().await?) },
            async { Ok::<_, anyhow::Error>(receiver.wait_with_output().await?) }
        )?;
        if !sent.status.success() || !received.status.success() {
            bail!(
                "Git recovery transfer failed (sender {}, receiver {}): {} {}",
                sent.status,
                received.status,
                String::from_utf8_lossy(&sent.stderr).trim(),
                String::from_utf8_lossy(&received.stderr).trim()
            );
        }
        Ok(received.stdout)
    };
    tokio::time::timeout(COPY_BOUND, transfer)
        .await
        .context("Git recovery transfer timed out; source retained")?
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

fn check_path(top: &Path, relative: &[u8]) -> Result<()> {
    for part in relative.split(|b| *b == b'/') {
        if [b".git".as_slice(), b".ssh", b".aws", b".gnupg", b".docker"].contains(&part) {
            bail!("lane-data contains repository metadata or a credential directory");
        }
        if let Some(why) = cmux_git::secrets::reason(top, part) {
            bail!("lane-data contains a path excluded by the secret-file rule: {why}");
        }
    }
    if let Some(why) = cmux_git::secrets::reason(top, relative) {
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
        let mut cmd = command(ssh, &script)?;
        cmd.stdout(Stdio::piped()).stderr(Stdio::null());
        let mut child = cmd.spawn().context("listing registered lane data")?;
        let stdout =
            child.stdout.take().ok_or_else(|| anyhow!("lane-data listing has no stdout"))?;
        let prefix = format!("{top}/");
        let work = async {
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
            if !child.wait().await?.success() {
                bail!("registered lane-data root is not a physical directory within the checkout");
            }
            Ok::<_, anyhow::Error>(())
        };
        tokio::time::timeout(Duration::from_secs(60), work)
            .await
            .context("lane-data validation timed out")??;
    }
    Ok(())
}

fn endpoint(ssh: Option<&str>, path: &str, sender: bool) -> Result<Child> {
    // One real receiver client and one sender server. The remote-shell child forwards
    // protocol bytes over SSH stdio through private pipes; it needs no peer connectivity.
    // Protocol 29 also supports the rsync bundled with older macOS installations.
    let script = if sender {
        format!("exec rsync --server --sender --protocol=29 -rlptc . {}/", quote(path))
    } else {
        // rsync owns its remote-shell child's descriptors, so a relay cannot rely on
        // arbitrary inherited fd numbers surviving that exec. Private named pipes
        // connect the remote shell to SSH stdio without descriptor inheritance.
        let relay = r#"sh -c 'cat < "$1/from-source" & pump=$!; cat > "$1/to-source"; rc=$?; kill "$pump" 2>/dev/null || :; wait "$pump" 2>/dev/null || :; exit "$rc"' sh"#;
        format!(
            r#"set -eu
umask 077
bridge=$(mktemp -d /tmp/acpmux-rsync.XXXXXXXX)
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
rsync --protocol=29 -rlptc --delete --blocking-io -e {relay}" $bridge" -- relay:/ {path}/ >/dev/null
"#,
            relay = quote(relay),
            path = quote(path),
        )
    };
    let mut cmd = command(ssh, &script)?;
    cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::inherit());
    cmd.spawn().context("starting the lane-data rsync endpoint")
}

async fn copy(source: Option<&str>, target: &str, from: &str, to: &str) -> Result<u64> {
    let mut sender = endpoint(source, from, true)?;
    let mut receiver = endpoint(Some(target), to, false)?;
    let mut send_out = sender.stdout.take().ok_or_else(|| anyhow!("rsync sender has no stdout"))?;
    let mut send_in = sender.stdin.take().ok_or_else(|| anyhow!("rsync sender has no stdin"))?;
    let mut recv_out =
        receiver.stdout.take().ok_or_else(|| anyhow!("rsync receiver has no stdout"))?;
    let mut recv_in =
        receiver.stdin.take().ok_or_else(|| anyhow!("rsync receiver has no stdin"))?;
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
            let status = sender.wait().await?;
            if !status.success() {
                bail!("lane-data rsync sender failed ({status})");
            }
            Ok::<_, anyhow::Error>(())
        };
        let right = async {
            let status = receiver.wait().await?;
            if !status.success() {
                bail!("lane-data rsync receiver failed ({status})");
            }
            Ok::<_, anyhow::Error>(())
        };
        let (sent, (), (), ()) = tokio::try_join!(to_receiver, to_sender, left, right)?;
        Ok::<_, anyhow::Error>(sent)
    };
    tokio::time::timeout(COPY_BOUND, work).await.context("lane-data copy timed out")?
}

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
    let stage = output(Some(target_ssh), "set -eu; command -v rsync >/dev/null; command -v python3 >/dev/null; umask 077; d=\"${ACPMUX_MOVE_STAGE_DIR:-$HOME/.cache/moves}\"; mkdir -p -- \"$d\"; mktemp -d \"$d/lane-data.XXXXXXXX\"").await?;
    let stage = String::from_utf8(stage)?.trim_end().to_owned();
    plain_top(Path::new(&stage))?;
    let mut data = Data { bytes_copied: 0, bytes_delta: 0, roots, manifest: bytes, stage };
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
            raise RuntimeError('lane-data stage and checkout are on different filesystems; set ACPMUX_MOVE_STAGE_DIR on the target to the checkout filesystem')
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
        output(Some(target_ssh), &format!("rm -rf -- {}", quote(&self.stage))).await?;
        Ok(())
    }
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_data_tests.rs"]
mod tests;
