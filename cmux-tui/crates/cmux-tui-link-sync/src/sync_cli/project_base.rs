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

/// Files and symlinks collected during Pass 1 for streaming into Bring Back's base after mount.
pub(in crate::sync_cli) struct BaseStage {
    files: File,
    links: File,
    nested_git_heads: Vec<String>,
}

pub(in crate::sync_cli) struct BaseStageWriter {
    files: BufWriter<File>,
    links: BufWriter<File>,
    nested_git_heads: Vec<String>,
}

impl BaseStageWriter {
    pub(in crate::sync_cli) fn new() -> io::Result<Self> {
        Ok(Self {
            files: BufWriter::with_capacity(128 * 1024, tempfile::tempfile()?),
            links: BufWriter::with_capacity(32 * 1024, tempfile::tempfile()?),
            nested_git_heads: Vec::new(),
        })
    }

    pub(in crate::sync_cli) fn push_file(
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

    pub(in crate::sync_cli) fn finish(mut self) -> io::Result<BaseStage> {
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

    pub(in crate::sync_cli) fn write_json(
        &mut self,
        out: &mut dyn Write,
        git: Option<&git_back::GitBase>,
        repos: &BTreeMap<String, git_back::GitBase>,
    ) -> anyhow::Result<String> {
        // Buffer outside HashWriter so Sha256::update receives 256 KiB slabs instead of one tiny
        // call per JSON token.
        let mut writer =
            BufWriter::with_capacity(256 * 1024, HashWriter { inner: out, hasher: Sha256::new() });
        writer.write_all(b"{\"version\":1,\"files\":{")?;
        self.files.seek(SeekFrom::Start(0))?;
        let mut reader = BufReader::with_capacity(128 * 1024, &mut self.files);
        let mut first = true;
        let mut path_buf = Vec::new();
        let mut row = Vec::with_capacity(256);
        while let Some((mode, size, mtime_ns)) = read_file_record(&mut reader, &mut path_buf)? {
            let path = std::str::from_utf8(&path_buf)?;
            row.clear();
            if !first {
                row.push(b',');
            }
            first = false;
            push_json_str(&mut row, path)?;
            row.extend_from_slice(b":{\"sha256\":\"projected:s");
            push_u64_ascii(&mut row, size);
            row.extend_from_slice(b"-n");
            push_i64_ascii(&mut row, mtime_ns);
            row.extend_from_slice(b"\",\"permissions\":");
            push_u64_ascii(&mut row, u64::from(mode));
            row.extend_from_slice(b",\"revision\":\"s");
            push_u64_ascii(&mut row, size);
            row.extend_from_slice(b"-m");
            let mtime_ms = u64::try_from(mtime_ns / 1_000_000).unwrap_or(0);
            push_u64_ascii(&mut row, mtime_ms);
            row.extend_from_slice(b"\"}");
            writer.write_all(&row)?;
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
            write_json_str(&mut writer, &path)?;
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
        let hash_writer = writer.into_inner().map_err(|err| err.into_error())?;
        let digest: [u8; 32] = hash_writer.hasher.finalize().into();
        Ok(base::hex_lower(&digest))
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

/// Appends a JSON string directly when it needs no escaping (`>= 0x20`, no `"` or `\`),
/// falling back to `serde_json::to_writer` otherwise.
#[inline]
fn push_json_str(out: &mut Vec<u8>, text: &str) -> io::Result<()> {
    if text.bytes().all(|b| b >= 0x20 && b != b'"' && b != b'\\') {
        out.push(b'"');
        out.extend_from_slice(text.as_bytes());
        out.push(b'"');
        Ok(())
    } else {
        serde_json::to_writer(out, text).map_err(io::Error::other)
    }
}

/// Writes a JSON string directly when it needs no escaping (`>= 0x20`, no `"` or `\`),
/// falling back to `serde_json::to_writer` otherwise.
#[inline]
fn write_json_str(out: &mut impl Write, text: &str) -> io::Result<()> {
    if text.bytes().all(|b| b >= 0x20 && b != b'"' && b != b'\\') {
        out.write_all(b"\"")?;
        out.write_all(text.as_bytes())?;
        out.write_all(b"\"")
    } else {
        serde_json::to_writer(out, text).map_err(io::Error::other)
    }
}

#[inline]
fn push_u64_ascii(out: &mut Vec<u8>, mut value: u64) {
    let mut digits = [0u8; 20];
    let mut pos = digits.len();
    loop {
        pos -= 1;
        if let Some(slot) = digits.get_mut(pos) {
            *slot = b'0' + (value % 10) as u8;
        }
        value /= 10;
        if value == 0 {
            break;
        }
    }
    if let Some(slice) = digits.get(pos..) {
        out.extend_from_slice(slice);
    }
}

#[inline]
fn push_i64_ascii(out: &mut Vec<u8>, value: i64) {
    if value < 0 {
        out.push(b'-');
    }
    push_u64_ascii(out, value.unsigned_abs());
}
