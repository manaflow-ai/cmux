//! Compressed wire manifest held in an unlinked temporary file instead of process RAM.
//! The file closes and reclaims on exit even if detach terminates the helper, and independent
//! `read_at` readers let the socket dial, redial, and Bring Back record read without sharing state.

use std::fs::File;
use std::io::{self, Read, Write};
use std::os::unix::fs::FileExt as _;
use std::path::Path;

use anyhow::Context as _;

pub(in super::super) struct Snapshot {
    file: File,
    len: usize,
}

impl Snapshot {
    pub(super) fn from_file(file: File) -> anyhow::Result<Self> {
        let len = usize::try_from(file.metadata()?.len())?;
        Ok(Self { file, len })
    }

    #[cfg(test)]
    pub(super) fn from_bytes(bytes: &[u8]) -> anyhow::Result<Self> {
        let mut file = tempfile::tempfile()?;
        file.write_all(bytes)?;
        Self::from_file(file)
    }

    #[cfg(test)]
    pub(super) fn read_all(&self) -> anyhow::Result<Vec<u8>> {
        let mut out = Vec::with_capacity(self.len);
        self.reader().read_to_end(&mut out)?;
        Ok(out)
    }

    pub(super) fn len(&self) -> usize {
        self.len
    }

    pub(super) fn reader(&self) -> SnapshotReader<'_> {
        SnapshotReader { file: &self.file, pos: 0 }
    }

    /// Streams the compressed manifest across the line-framed link in fixed chunks.
    pub(super) fn send(&self, stream: impl Write) -> io::Result<()> {
        let mut framed = cmux_tui_core::projection::LineWriter::new(stream);
        let mut chunk = vec![0u8; 256 * 1024];
        let mut reader = self.reader();
        loop {
            let n = reader.read(&mut chunk)?;
            if n == 0 {
                return Ok(());
            }
            if let Some(slice) = chunk.get(..n) {
                framed.write_all(slice)?;
            }
        }
    }

    /// Atomically writes a copy of this snapshot to `dest` without loading it into memory.
    pub(in super::super) fn copy_to(&self, dest: &Path) -> anyhow::Result<()> {
        let parent = dest.parent().context("snapshot destination has no parent folder")?;
        std::fs::create_dir_all(parent)?;
        let file_name = dest
            .file_name()
            .and_then(|name| name.to_str())
            .context("snapshot destination has no file name")?;
        let temp = parent.join(format!(".{file_name}.{}", std::process::id()));
        let mut out = io::BufWriter::with_capacity(256 * 1024, File::create(&temp)?);
        let mut reader = self.reader();
        io::copy(&mut reader, &mut out)?;
        out.flush()?;
        drop(out);
        std::fs::rename(&temp, dest)?;
        Ok(())
    }

    /// Streams a raw byte slice across the line-framed link (empty on attach/revision redials).
    pub(super) fn send_slice(bytes: &[u8], stream: impl Write) -> io::Result<()> {
        if bytes.is_empty() {
            return Ok(());
        }
        cmux_tui_core::projection::LineWriter::new(stream).write_all(bytes)
    }
}

pub(super) struct SnapshotReader<'a> {
    file: &'a File,
    pos: u64,
}

impl Read for SnapshotReader<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.file.read_at(buf, self.pos)?;
        self.pos = self.pos.saturating_add(n as u64);
        Ok(n)
    }
}
