//! The compressed manifest for a mount. Its file is unlinked while open, so it goes on exit,
//! even when detach terminates the helper, and carries the same bytes on redial.

use std::fs::File;
use std::io::{self, Read, Write};
use std::os::unix::fs::FileExt as _;
use std::path::Path;

use cmux_projection::manifest::Manifest;

pub(super) struct Snapshot {
    file: File,
    len: usize,
}

impl Snapshot {
    pub(super) fn new(manifest: &Manifest) -> anyhow::Result<Self> {
        Self::write(|file| manifest.encode_to(file))
    }

    pub(super) fn write(
        encode: impl FnOnce(&mut File) -> anyhow::Result<()>,
    ) -> anyhow::Result<Self> {
        let mut file = tempfile::tempfile()?;
        encode(&mut file)?;
        let len = usize::try_from(file.metadata()?.len())?;
        Ok(Self { file, len })
    }

    /// The manifest encoded into a new file at `path` (the listing's child process,
    /// [`super::prepare`]), which this handle keeps reading after the server unlinks it.
    pub(super) fn create(path: &Path, manifest: &Manifest) -> anyhow::Result<Self> {
        let mut file =
            std::fs::OpenOptions::new().read(true).write(true).create_new(true).open(path)?;
        manifest.encode_to(&mut file)?;
        let len = usize::try_from(file.metadata()?.len())?;
        Ok(Self { file, len })
    }

    /// The snapshot [`Snapshot::create`] wrote at `path`. The caller may unlink `path` then.
    pub(super) fn open(path: &Path) -> anyhow::Result<Self> {
        let file = File::open(path)?;
        let len = usize::try_from(file.metadata()?.len())?;
        Ok(Self { file, len })
    }

    pub(super) fn len(&self) -> usize {
        self.len
    }

    pub(super) fn reader(&self) -> impl Read + '_ {
        Reader { file: &self.file, pos: 0 }
    }

    pub(super) fn send(&self, stream: impl Write) -> io::Result<()> {
        let mut framed = cmux_tui_core::projection::LineWriter::new(stream);
        let mut chunk = vec![0; 256 * 1024];
        let mut reader = self.reader();
        loop {
            let n = reader.read(&mut chunk)?;
            if n == 0 {
                return Ok(());
            }
            framed.write_all(chunk.get(..n).unwrap_or_default())?;
        }
    }
}

// Independent readers for the socket and Bring Back: File::try_clone would share a cursor.
struct Reader<'a> {
    file: &'a File,
    pos: u64,
}

impl Read for Reader<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.file.read_at(buf, self.pos)?;
        self.pos += n as u64;
        Ok(n)
    }
}
