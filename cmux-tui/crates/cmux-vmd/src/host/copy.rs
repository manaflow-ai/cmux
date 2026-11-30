//! Copying a machine's files: a disk by reflink where the filesystem has one, a jailed
//! machine's snapshot out of its chroot by fd.

use std::path::{Path, PathBuf};

use anyhow::anyhow;

use super::Result;
use crate::{cmd, jail};

pub(super) async fn copy_out(src: PathBuf, dst: PathBuf) -> Result<()> {
    Ok(tokio::task::spawn_blocking(move || jail::copy_out(&src, &dst))
        .await
        .map_err(anyhow::Error::from)??)
}

pub(super) async fn copy_disk(src: &Path, dst: &Path) -> Result<()> {
    let mut c = cmux_process::Command::new("cp");
    c.args(["--reflink=auto", "--sparse=always"]).arg(src).arg(dst);
    let out = cmd::output(c, None).await?;
    if !out.status.success() {
        return Err(anyhow!(
            "copy {} -> {}: {}",
            src.display(),
            dst.display(),
            String::from_utf8_lossy(&out.stderr).trim()
        )
        .into());
    }
    Ok(())
}
