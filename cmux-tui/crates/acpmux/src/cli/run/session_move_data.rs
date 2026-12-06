//! Explicit checkout-owned data carried by a host move (RFD 0251).
//!
//! `.cmux/lane-data.json` registers relative directory roots. The move stages their contents
//! before freezing, sends a final rsync delta, then installs them in the new checkout. The
//! source is retained for rollback. Neither host must reach the other: the driver relays the
//! rsync protocol with bounded memory.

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

fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn command(ssh: Option<&str>, script: &str) -> Result<Command> {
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

async fn output(ssh: Option<&str>, script: &str) -> Result<Vec<u8>> {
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
            "set -eu; [ ! -L {p} ]; cd {p}; [ \"$(pwd -P)\" = {p} ]; find {p} -print0",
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
    // protocol bytes over the SSH stdio preserved as fd 3/4; it needs no peer connectivity.
    // Protocol 29 also supports the rsync bundled with older macOS installations.
    let script = if sender {
        format!("exec rsync --server --sender --protocol=29 -rlptc . {}/", quote(path))
    } else {
        let relay = "sh -c 'cat <&3 & cat >&4; wait' sh";
        format!(
            "exec 3<&0 4>&1; exec rsync --protocol=29 -rlptc --delete --blocking-io -e {} -- relay:/ {}/ >/dev/null",
            quote(relay),
            quote(path)
        )
    };
    let mut cmd = command(ssh, &script)?;
    cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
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
            Ok::<_, std::io::Error>(n)
        };
        let to_sender = async move {
            tokio::io::copy(&mut recv_out, &mut send_in).await?;
            send_in.shutdown().await?;
            drop(send_in);
            Ok::<_, std::io::Error>(())
        };
        let (sent, (), left, right) =
            tokio::try_join!(to_receiver, to_sender, sender.wait(), receiver.wait())?;
        if !left.success() || !right.success() {
            bail!("lane-data rsync failed (sender {left}, receiver {right})");
        }
        Ok(sent)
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
    let stage = output(Some(target_ssh), "set -eu; command -v rsync >/dev/null; umask 077; d=\"${ACPMUX_MOVE_STAGE_DIR:-$HOME/.cache/moves}\"; mkdir -p -- \"$d\"; mktemp -d \"$d/lane-data.XXXXXXXX\"").await?;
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
        // Prepare private siblings before publishing anything. Refuse a different filesystem:
        // falling back to mv's full copy under the freeze would defeat the live pre-copy.
        let mut script = format!(
            "set -eu; cd {}; [ \"$(pwd -P)\" = {} ]; ",
            quote(target_top),
            quote(target_top)
        );
        let mut rollback = String::from("rollback() { rc=$?; trap - EXIT; failed=0; ");
        for (i, root) in self.roots.iter().enumerate().rev() {
            let to = format!("{target_top}/{root}");
            rollback.push_str(&format!("if [ \"${{done{i}:-0}}\" = 1 ] && [ \"$rc\" != 0 ]; then mv -- {} \"$s{i}/data\" || failed=1; fi; ", quote(&to)));
        }
        rollback.push_str("if [ \"$failed\" != 0 ]; then echo 'lane-data rollback failed; destination recovery directories retained' >&2; exit 1; fi; ");
        for i in 0..self.roots.len() {
            rollback
                .push_str(&format!("if [ -n \"${{s{i}:-}}\" ]; then rm -rf -- \"$s{i}\"; fi; "));
        }
        rollback.push_str("exit \"$rc\"; }; trap rollback EXIT; ");
        script.push_str(&rollback);
        for root in &self.roots {
            let to = format!("{target_top}/{root}");
            script.push_str(&format!("if [ -e {p} ] || [ -L {p} ]; then echo {why} >&2; exit 4; fi; ", p = quote(&to), why = quote(&format!("lane-data destination already exists: {to}; source is retained; choose a fresh destination checkout or preserve this recovery copy before retrying"))));
            let mut ancestor = target_top.to_owned();
            let parent = Path::new(root).parent().unwrap_or_else(|| Path::new(""));
            for component in parent.components() {
                ancestor.push('/');
                ancestor.push_str(&component.as_os_str().to_string_lossy());
                script.push_str(&format!("if [ -e {p} ] || [ -L {p} ]; then [ -d {p} ] && [ ! -L {p} ]; else mkdir -- {p}; fi; ", p = quote(&ancestor)));
            }
        }
        script.push_str("device() { stat -c %d \"$1\" 2>/dev/null || stat -f %d \"$1\"; }; ");
        for root in &self.roots {
            let to = format!("{target_top}/{root}");
            let parent = Path::new(&to)
                .parent()
                .ok_or_else(|| anyhow!("lane-data destination lacks a parent"))?;
            script.push_str(&format!("[ \"$(device {})\" = \"$(device {})\" ] || {{ echo 'lane-data stage and checkout are on different filesystems; set ACPMUX_MOVE_STAGE_DIR on the target to the checkout filesystem' >&2; exit 4; }}; ", quote(&self.stage), quote(&parent.to_string_lossy())));
        }
        for (i, root) in self.roots.iter().enumerate() {
            let to = format!("{target_top}/{root}");
            let parent = Path::new(&to)
                .parent()
                .ok_or_else(|| anyhow!("lane-data destination lacks a parent"))?;
            let template = format!("{}/.acpmux-lane-data.XXXXXXXX", parent.display());
            script.push_str(&format!(
                "s{i}=$(mktemp -d {}) || exit 1; mv -- {} \"$s{i}/data\"; ",
                quote(&template),
                quote(&format!("{}/{i}", self.stage))
            ));
        }
        for (i, root) in self.roots.iter().enumerate() {
            script.push_str(&format!(
                "mv -- \"$s{i}/data\" {}; done{i}=1; ",
                quote(&format!("{target_top}/{root}"))
            ));
        }
        output(Some(target_ssh), &script).await?;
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
