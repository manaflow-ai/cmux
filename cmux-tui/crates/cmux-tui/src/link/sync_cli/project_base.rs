//! Streaming Bring Back base writer for projected folders.
//!
//! Legacy `cmux link sync pull` reads a JSON [`super::Manifest`] from `<state>/link-sync/revisions/`
//! whose file entries use [`super::project::stand_in`]. Streaming directly from a temp record file
//! through a hashing [`BufWriter`] avoids materializing a multi-million-entry `BTreeMap` and a
//! multi-hundred-megabyte serialized JSON buffer in RAM.

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{self, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::FileExt as _;
use std::path::Path;

use sha2::{Digest as _, Sha256};

use super::super::{Linked, base, git_back, local};
use super::stand_in;

/// Files and symlinks collected during Pass 1 for streaming into Bring Back's base after mount.
pub(super) struct BaseStage {
    files: File,
    links: File,
    nested_git_heads: Vec<String>,
}

pub(super) struct BaseStageWriter {
    files: BufWriter<File>,
    links: BufWriter<File>,
    nested_git_heads: Vec<String>,
}

impl BaseStageWriter {
    pub(super) fn new() -> io::Result<Self> {
        Ok(Self {
            files: BufWriter::with_capacity(128 * 1024, tempfile::tempfile()?),
            links: BufWriter::with_capacity(32 * 1024, tempfile::tempfile()?),
            nested_git_heads: Vec::new(),
        })
    }

    pub(super) fn push_file(
        &mut self,
        path: &str,
        mode: u32,
        size: u64,
        mtime_ns: i64,
    ) -> io::Result<()> {
        if matches!(path, ".git/cmux-carry.base" | ".git/cmux-carry.pack") {
            return Ok(());
        }
        if path.ends_with("/.git/HEAD") {
            self.nested_git_heads.push(path.to_owned());
        }
        let path_bytes = path.as_bytes();
        let len = u32::try_from(path_bytes.len())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "path too long"))?;
        self.files.write_all(&len.to_le_bytes())?;
        self.files.write_all(&mode.to_le_bytes())?;
        self.files.write_all(&size.to_le_bytes())?;
        self.files.write_all(&mtime_ns.to_le_bytes())?;
        self.files.write_all(path_bytes)?;
        Ok(())
    }

    pub(super) fn push_link(
        &mut self,
        path: &str,
        target: &str,
        here: Option<&str>,
    ) -> io::Result<()> {
        write_str(&mut self.links, path)?;
        write_str(&mut self.links, target)?;
        match here {
            Some(here) => {
                self.links.write_all(&[1])?;
                write_str(&mut self.links, here)?;
            }
            None => self.links.write_all(&[0])?,
        }
        Ok(())
    }

    pub(super) fn finish(mut self) -> io::Result<BaseStage> {
        self.files.flush()?;
        self.links.flush()?;
        let mut files = self.files.into_inner().map_err(|err| err.into_error())?;
        let mut links = self.links.into_inner().map_err(|err| err.into_error())?;
        files.seek(SeekFrom::Start(0))?;
        links.seek(SeekFrom::Start(0))?;
        Ok(BaseStage { files, links, nested_git_heads: self.nested_git_heads })
    }
}

struct HashWriter<W> {
    inner: W,
    hasher: Sha256,
}

impl<W: Write> Write for HashWriter<W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let n = self.inner.write(buf)?;
        if let Some(written) = buf.get(..n) {
            self.hasher.update(written);
        }
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

impl BaseStage {
    /// Clones the underlying file descriptors so the staged Bring Back base can be persisted to
    /// the projection cache after [`Self::commit`] consumes this instance.
    pub(super) fn try_clone(&self) -> io::Result<Self> {
        Ok(Self {
            files: self.files.try_clone()?,
            links: self.links.try_clone()?,
            nested_git_heads: self.nested_git_heads.clone(),
        })
    }

    /// Streams the staged Bring Back base files into `dir` so cached projection builds can commit
    /// a Bring Back base without re-running Pass 1.
    pub(super) fn persist_to(&self, dir: &Path) -> io::Result<Vec<String>> {
        copy_stage_file(&self.files, &dir.join("base.files"))?;
        copy_stage_file(&self.links, &dir.join("base.links"))?;
        Ok(self.nested_git_heads.clone())
    }

    /// Reopens a persisted Bring Back base stage from `dir`.
    pub(super) fn open_cached(dir: &Path, nested_git_heads: Vec<String>) -> io::Result<Self> {
        let files = File::open(dir.join("base.files"))?;
        let links = File::open(dir.join("base.links"))?;
        Ok(Self { files, links, nested_git_heads })
    }

    /// Writes the Bring Back base JSON directly to disk and registers it under `(folder, at)`
    /// unless a base is already kept for that pair.
    pub(super) fn commit(mut self, folder: &Path, at: &str) -> anyhow::Result<()> {
        if base::kept(folder, at) {
            return Ok(());
        }
        let git = local::GitDirs::of(folder)?.map(|_| git_back::base_of(folder)).transpose()?;
        let repos = git_back::nested_bases(folder, self.nested_git_heads.iter());
        base::save_streaming(folder, at, |out| self.write_json(out, git.as_ref(), &repos))
    }

    pub(super) fn write_json(
        &mut self,
        out: &mut dyn Write,
        git: Option<&git_back::GitBase>,
        repos: &BTreeMap<String, git_back::GitBase>,
    ) -> anyhow::Result<String> {
        let mut writer =
            HashWriter { inner: BufWriter::with_capacity(256 * 1024, out), hasher: Sha256::new() };
        writer.write_all(b"{\"version\":1,\"files\":{")?;
        self.files.seek(SeekFrom::Start(0))?;
        let mut reader = BufReader::with_capacity(128 * 1024, &mut self.files);
        let mut first = true;
        let mut path_buf = Vec::new();
        while let Some((mode, size, mtime_ns)) = read_file_record(&mut reader, &mut path_buf)? {
            let path = std::str::from_utf8(&path_buf)?;
            if !first {
                writer.write_all(b",")?;
            }
            first = false;
            serde_json::to_writer(&mut writer, path)?;
            let mtime_ms = u64::try_from(mtime_ns / 1_000_000).ok();
            let sha256 = stand_in(size, mtime_ns);
            let revision = cmux_tui_core::fs_ops::revision(size, mtime_ms);
            write!(writer, ":{{\"sha256\":")?;
            serde_json::to_writer(&mut writer, &sha256)?;
            write!(writer, ",\"permissions\":{mode},\"revision\":")?;
            serde_json::to_writer(&mut writer, &revision)?;
            writer.write_all(b"}")?;
        }
        writer.write_all(b"}")?;
        if let Some(git) = git {
            writer.write_all(b",\"git\":")?;
            serde_json::to_writer(&mut writer, git)?;
        }
        self.links.seek(SeekFrom::Start(0))?;
        let mut link_reader = BufReader::with_capacity(64 * 1024, &mut self.links);
        let mut wrote_links = false;
        while let Some((path, linked)) = read_link_record(&mut link_reader)? {
            if !wrote_links {
                writer.write_all(b",\"links\":{")?;
                wrote_links = true;
            } else {
                writer.write_all(b",")?;
            }
            serde_json::to_writer(&mut writer, &path)?;
            writer.write_all(b":")?;
            serde_json::to_writer(&mut writer, &linked)?;
        }
        if wrote_links {
            writer.write_all(b"}")?;
        }
        writer.write_all(b",\"projected\":true")?;
        if !repos.is_empty() {
            writer.write_all(b",\"repos\":")?;
            serde_json::to_writer(&mut writer, repos)?;
        }
        writer.write_all(b"}")?;
        writer.flush()?;
        let digest = writer.hasher.finalize();
        Ok(digest.iter().map(|byte| format!("{byte:02x}")).collect())
    }
}

fn write_str(out: &mut impl Write, text: &str) -> io::Result<()> {
    let bytes = text.as_bytes();
    let len = u32::try_from(bytes.len())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "string too long"))?;
    out.write_all(&len.to_le_bytes())?;
    out.write_all(bytes)
}

fn read_exact_or_eof(input: &mut impl Read, buf: &mut [u8]) -> io::Result<bool> {
    let mut got = 0usize;
    while got < buf.len() {
        let Some(rest) = buf.get_mut(got..) else {
            return Err(io::Error::other("short read slice"));
        };
        match input.read(rest) {
            Ok(0) if got == 0 => return Ok(false),
            Ok(0) => {
                return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "truncated base record"));
            }
            Ok(n) => got = got.saturating_add(n),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(true)
}

fn read_file_record(
    input: &mut impl Read,
    path_buf: &mut Vec<u8>,
) -> io::Result<Option<(u32, u64, i64)>> {
    let mut header = [0u8; 24];
    if !read_exact_or_eof(input, &mut header)? {
        return Ok(None);
    }
    let len = u32::from_le_bytes(
        header.get(0..4).and_then(|s| s.try_into().ok()).ok_or_else(|| io::Error::other("len"))?,
    ) as usize;
    let mode = u32::from_le_bytes(
        header.get(4..8).and_then(|s| s.try_into().ok()).ok_or_else(|| io::Error::other("mode"))?,
    );
    let size = u64::from_le_bytes(
        header
            .get(8..16)
            .and_then(|s| s.try_into().ok())
            .ok_or_else(|| io::Error::other("size"))?,
    );
    let mtime_ns = i64::from_le_bytes(
        header
            .get(16..24)
            .and_then(|s| s.try_into().ok())
            .ok_or_else(|| io::Error::other("mtime"))?,
    );
    path_buf.resize(len, 0);
    input.read_exact(path_buf)?;
    Ok(Some((mode, size, mtime_ns)))
}

fn read_str(input: &mut impl Read) -> io::Result<Option<String>> {
    let mut len_buf = [0u8; 4];
    if !read_exact_or_eof(input, &mut len_buf)? {
        return Ok(None);
    }
    let len = u32::from_le_bytes(len_buf) as usize;
    let mut bytes = vec![0u8; len];
    input.read_exact(&mut bytes)?;
    String::from_utf8(bytes)
        .map(Some)
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "non-utf8 base link"))
}

fn read_link_record(input: &mut impl Read) -> io::Result<Option<(String, Linked)>> {
    let Some(path) = read_str(input)? else {
        return Ok(None);
    };
    let target = read_str(input)?
        .ok_or_else(|| io::Error::new(io::ErrorKind::UnexpectedEof, "missing link target"))?;
    let mut has_here = [0u8; 1];
    input.read_exact(&mut has_here)?;
    let here = if has_here.first() == Some(&1) {
        Some(
            read_str(input)?
                .ok_or_else(|| io::Error::new(io::ErrorKind::UnexpectedEof, "missing link here"))?,
        )
    } else {
        None
    };
    Ok(Some((path, Linked { target, here })))
}

fn copy_stage_file(file: &File, dest: &Path) -> io::Result<()> {
    let mut out = BufWriter::with_capacity(256 * 1024, File::create(dest)?);
    let mut buf = vec![0u8; 256 * 1024];
    let mut offset = 0u64;
    loop {
        match file.read_at(&mut buf, offset) {
            Ok(0) => break,
            Ok(n) => {
                if let Some(slice) = buf.get(..n) {
                    out.write_all(slice)?;
                }
                offset = offset.saturating_add(n as u64);
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    out.flush()
}
