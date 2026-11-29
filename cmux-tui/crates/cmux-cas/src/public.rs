//! The public shared tier's publish side (hq `docs/design/cold-storage-and-shared-tier.md`, P1).
//!
//! Content enters only when its bytes match a checksum its public source states: a crates.io
//! `cksum`, an npm `integrity`, a PyPI sha256, a rustup channel-manifest hash, a Node
//! `SHASUMS256.txt` line, or the hash our own build records for a base image. The archive is
//! checked whole before one file of it is read; a mismatch publishes nothing. What passes is cut
//! with the store's FastCDC and named by public ids (`Id::of`, plain BLAKE3), so the same bytes
//! have the same id for every tenant, and is written to a local [`Store`] plus one manifest per
//! artifact. Nothing here talks to a network and nothing is uploaded: the directory is the
//! thing P2 later seeds. Private data has no way in: there is no entry point that takes bytes
//! without a checksum to prove them against.
//!
//! [`PublicIndex`] is what the cold pass asks: is this file's every chunk public? If so the cold
//! manifest stores a ref to the public chunks ([`crate::cold`]).

use crate::manifest::{Chunk, Manifest};
use crate::store::write_atomic;
use crate::{Id, Result, Store};
use serde::{Deserialize, Serialize};
use sha2::Digest as _;
use std::collections::{BTreeMap, HashSet};
use std::io::Read as _;
use std::path::PathBuf;

/// The digest a public source states.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Algo {
    Sha256,
    Sha512,
}

/// A checksum a public source states for the artifact's bytes.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Checksum {
    pub algo: Algo,
    /// Lowercase hex.
    pub hex: String,
}

impl Checksum {
    /// A checksum from its hex digits (any case), refused unless it is the digest's length.
    pub fn new(algo: Algo, hex: &str) -> Result<Self> {
        let want = match algo {
            Algo::Sha256 => 64,
            Algo::Sha512 => 128,
        };
        let hex = hex.trim().to_ascii_lowercase();
        if hex.len() != want || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(format!("{algo:?} checksum must be {want} hex digits").into());
        }
        Ok(Self { algo, hex })
    }

    fn digest(&self, bytes: &[u8]) -> String {
        match self.algo {
            Algo::Sha256 => hex_of(&sha2::Sha256::digest(bytes)),
            Algo::Sha512 => hex_of(&sha2::Sha512::digest(bytes)),
        }
    }

    /// Whether `bytes` are what the source states.
    pub fn matches(&self, bytes: &[u8]) -> bool {
        self.digest(bytes) == self.hex
    }
}

fn hex_of(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len().saturating_mul(2));
    for b in bytes {
        s.extend(char::from_digit(u32::from(b >> 4), 16));
        s.extend(char::from_digit(u32::from(b & 15), 16));
    }
    s
}

/// What kind of public artifact it is.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Kind {
    Crate,
    Npm,
    Pypi,
    Toolchain,
    BaseImage,
}

impl std::str::FromStr for Kind {
    type Err = String;
    fn from_str(s: &str) -> std::result::Result<Self, String> {
        Ok(match s {
            "crate" => Self::Crate,
            "npm" => Self::Npm,
            "pypi" => Self::Pypi,
            "toolchain" => Self::Toolchain,
            "base-image" => Self::BaseImage,
            other => return Err(format!("unknown kind {other:?}")),
        })
    }
}

/// Where the bytes come from and the checksum that proves them.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Source {
    pub kind: Kind,
    pub name: String,
    pub version: String,
    pub checksum: Checksum,
}

/// One published artifact: its source and its manifest's id.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub source: Source,
    pub manifest: Id,
}

/// A directory holding the public tier: `chunks/` ([`Store`]), `manifests/<id>.json`, `index.json`.
#[derive(Clone, Debug)]
pub struct Public {
    root: PathBuf,
    store: Store,
}

/// What one publish did.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct Published {
    pub manifest: String,
    pub files: u64,
    pub bytes: u64,
    /// Chunks written now; the rest were already public.
    pub new_chunks: u64,
    pub already_published: bool,
}

impl Public {
    /// The tier at `root` (made on first publish).
    pub fn new(root: impl Into<PathBuf>) -> Self {
        let root = root.into();
        let store = Store::new(root.join("chunks"));
        Self { root, store }
    }

    /// Its chunk store.
    pub fn store(&self) -> &Store {
        &self.store
    }

    fn index_path(&self) -> PathBuf {
        self.root.join("index.json")
    }

    fn manifest_path(&self, id: &Id) -> PathBuf {
        self.root.join("manifests").join(format!("{id}.json"))
    }

    /// The published entries (none when nothing was published yet).
    pub fn entries(&self) -> Result<Vec<Entry>> {
        match std::fs::read(self.index_path()) {
            Ok(b) => Ok(serde_json::from_slice(&b)?),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
            Err(e) => Err(e.into()),
        }
    }

    /// Publish one file whose bytes `source.checksum` states. `path` is its path in the tree.
    pub fn publish_file(
        &self,
        source: &Source,
        path: &str,
        bytes: &[u8],
        exec: bool,
    ) -> Result<Published> {
        if !source.checksum.matches(bytes) {
            return Err(format!("{}: bytes do not match the stated checksum", source.name).into());
        }
        let mut files = BTreeMap::new();
        files.insert(path.to_string(), (bytes.to_vec(), exec));
        self.publish_verified(source, &files)
    }

    /// Publish the files of a `.tar.gz` or `.tar.xz` (`xz` is read through the system `xz -dc`)
    /// whose bytes `source.checksum` states. `strip` leading path components are dropped from
    /// every entry (a crate's `name-1.0/` is kept at 0; a rustup component's two at 2).
    /// Symlinks, directories and special files are skipped, as [`Manifest::of_dir`] does.
    pub fn publish_archive(
        &self,
        source: &Source,
        archive: &[u8],
        strip: usize,
    ) -> Result<Published> {
        if !source.checksum.matches(archive) {
            return Err(
                format!("{}: archive does not match the stated checksum", source.name).into()
            );
        }
        let files = unpack(archive, strip)?;
        if files.is_empty() {
            return Err(format!("{}: the archive holds no regular file", source.name).into());
        }
        self.publish_verified(source, &files)
    }

    /// Only reached with bytes already proven against `source.checksum`.
    fn publish_verified(
        &self,
        source: &Source,
        files: &BTreeMap<String, (Vec<u8>, bool)>,
    ) -> Result<Published> {
        let mut fresh = Vec::new();
        let manifest = Manifest::build(files, |id, piece| {
            if !self.store.has(&id) {
                self.store.put(&id, piece)?;
                fresh.push(id);
            }
            Ok(())
        })?;
        // Read every chunk written now back before the index names it.
        for id in &fresh {
            self.store.get(id)?;
        }
        let bytes = manifest.to_bytes()?;
        let id = Id::of(&bytes);
        let dir = self.root.join("manifests");
        std::fs::create_dir_all(&dir)?;
        write_atomic(&dir, &self.manifest_path(&id), &bytes)?;
        Manifest::from_bytes(&std::fs::read(self.manifest_path(&id))?, &id)?;
        let mut entries = self.entries()?;
        let entry = Entry { source: source.clone(), manifest: id };
        let already = entries.contains(&entry);
        if !already {
            entries.push(entry);
            std::fs::create_dir_all(&self.root)?;
            write_atomic(&self.root, &self.index_path(), &serde_json::to_vec_pretty(&entries)?)?;
        }
        Ok(Published {
            manifest: id.hex(),
            files: manifest.files.len() as u64,
            bytes: manifest.size(),
            new_chunks: fresh.len() as u64,
            already_published: already,
        })
    }

    /// A published manifest's bytes, checked against `id`.
    pub fn manifest_bytes(&self, id: &Id) -> Result<Vec<u8>> {
        let bytes = std::fs::read(self.manifest_path(id))?;
        Manifest::from_bytes(&bytes, id)?;
        Ok(bytes)
    }

    /// Takes in an entry fetched from peers or the floor ([`crate::seed::fetch`]): `manifest`
    /// must be the entry's id and every chunk it names must be held and read back, so the tier
    /// then serves it like one it published. `entry` must come from an index the caller trusts.
    pub fn adopt(&self, entry: &Entry, manifest: &[u8]) -> Result<()> {
        let parsed = Manifest::from_bytes(manifest, &entry.manifest)?;
        for c in parsed.distinct_chunks() {
            self.store.get(&c.id)?;
        }
        let dir = self.root.join("manifests");
        std::fs::create_dir_all(&dir)?;
        let path = self.manifest_path(&entry.manifest);
        write_atomic(&dir, &path, manifest)?;
        Manifest::from_bytes(&std::fs::read(&path)?, &entry.manifest)?;
        let mut entries = self.entries()?;
        if !entries.contains(entry) {
            entries.push(entry.clone());
            write_atomic(&self.root, &self.index_path(), &serde_json::to_vec_pretty(&entries)?)?;
        }
        Ok(())
    }

    /// The lookup the cold pass uses.
    pub fn index(&self) -> Result<PublicIndex> {
        let mut chunks = HashSet::new();
        for e in self.entries()? {
            let bytes = std::fs::read(self.manifest_path(&e.manifest))?;
            let m = Manifest::from_bytes(&bytes, &e.manifest)?;
            chunks.extend(m.files.iter().flat_map(|f| f.chunks.iter().map(|c| c.id)));
        }
        Ok(PublicIndex { chunks })
    }
}

/// Every chunk id the public tier holds.
#[derive(Clone, Debug, Default)]
pub struct PublicIndex {
    chunks: HashSet<Id>,
}

impl PublicIndex {
    /// An index of exactly `chunks` (tests, and callers holding the ids already).
    pub fn from_chunks(chunks: impl IntoIterator<Item = Id>) -> Self {
        Self { chunks: chunks.into_iter().collect() }
    }

    /// Whether the public tier holds chunk `id`.
    pub fn has(&self, id: &Id) -> bool {
        self.chunks.contains(id)
    }

    /// Distinct public chunks.
    pub fn len(&self) -> usize {
        self.chunks.len()
    }

    /// Whether it holds none.
    pub fn is_empty(&self) -> bool {
        self.chunks.is_empty()
    }

    /// Whether a file of `chunks` is all public: at least one chunk, every one held. Such a file
    /// is stored as a ref, not a copy. An empty file says nothing and is not a ref.
    pub fn covers(&self, chunks: &[Chunk]) -> bool {
        !chunks.is_empty() && chunks.iter().all(|c| self.has(&c.id))
    }

    /// The ids 16-byte prefixes, for [`crate::dedup`] whose measurement keys are truncated.
    pub fn prefixes(&self) -> HashSet<[u8; 16]> {
        self.chunks.iter().filter_map(|id| id.0.first_chunk::<16>().copied()).collect()
    }
}

fn unpack(archive: &[u8], strip: usize) -> Result<BTreeMap<String, (Vec<u8>, bool)>> {
    let xz = archive.starts_with(&[0xfd, b'7', b'z', b'X', b'Z', 0]);
    if xz {
        unpack_xz(archive, strip, |_| {})
    } else if archive.starts_with(&[0x1f, 0x8b]) {
        read_tar(flate2::read::GzDecoder::new(archive), strip)
    } else {
        read_tar(archive, strip)
    }
}

/// The `.tar.xz` path of [`unpack`]: the system `xz -dc` decompresses while a scoped feeder writes the archive.
/// `on_spawn` sees the child's pid (the tests check it is reaped). The xz child is waited on every path.
///
/// Error order, most telling first: a tar or strip error from [`read_tar`]; xz's own failure; the feeder's error. A
/// tar error ends the read and drops xz's stdout, so the feeder then gets a broken pipe. That error is a
/// consequence, and must not hide its cause.
fn unpack_xz(
    archive: &[u8],
    strip: usize,
    on_spawn: impl FnOnce(u32),
) -> Result<BTreeMap<String, (Vec<u8>, bool)>> {
    // cmux_process: the xz child ends with this call (spawn-owner ratchet); the feeder is a scoped
    // thread, joined before the scope returns.
    let mut child = cmux_process::Command::new("xz")
        .args(["-dc"])
        .stdin(cmux_process::Stdio::piped())
        .stdout(cmux_process::Stdio::piped())
        .spawn()?;
    on_spawn(child.id());
    let (Some(mut stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
        let _ = child.wait();
        return Err("xz has no stdin or stdout".into());
    };
    let (out, fed) = std::thread::scope(|scope| {
        let feeder = scope.spawn(move || {
            use std::io::Write as _;
            stdin.write_all(archive)
        });
        let mut stdout = stdout;
        // tar stops reading at its end-of-archive marker, while xz may still owe the record padding after
        // it. Dropping the pipe there killed xz with SIGPIPE on a valid archive, now and then (base red
        // cas/1 replay W1, 2026-11-27). On success read on to EOF so xz ends on its own; a tar error
        // still drops the pipe at once, and that error is reported first.
        let out = read_tar(&mut stdout, strip).and_then(|files| {
            std::io::copy(&mut stdout, &mut std::io::sink())?;
            Ok(files)
        });
        drop(stdout);
        (out, feeder.join())
    });
    let status = child.wait();
    let out = out?;
    let status = status?;
    if !status.success() {
        return Err(format!("xz could not decompress the archive ({status})").into());
    }
    fed.map_err(|_| "xz feeder panicked")??;
    Ok(out)
}

fn read_tar(r: impl std::io::Read, strip: usize) -> Result<BTreeMap<String, (Vec<u8>, bool)>> {
    let mut files = BTreeMap::new();
    let mut ar = tar::Archive::new(r);
    for entry in ar.entries()? {
        let mut entry = entry?;
        if !entry.header().entry_type().is_file() {
            continue;
        }
        let path = entry.path()?.to_string_lossy().replace('\\', "/");
        let kept: Vec<&str> = path.split('/').filter(|p| !p.is_empty() && *p != ".").collect();
        let Some(rest) = kept.get(strip..).filter(|r| !r.is_empty()) else { continue };
        let rel = rest.join("/");
        if rel.split('/').any(|p| p == "..") {
            return Err(format!("archive path {path:?} leaves the tree").into());
        }
        let exec = entry.header().mode().is_ok_and(|m| m & 0o111 != 0);
        let mut bytes = Vec::new();
        entry.read_to_end(&mut bytes)?;
        files.insert(rel, (bytes, exec));
    }
    Ok(files)
}

/// The `[[package]]` entries of a `Cargo.lock` that state a registry checksum: `(name, version,
/// sha256 hex)`. Path and git dependencies state none and are not public by this route.
pub fn cargo_lock_checksums(lock: &str) -> Vec<(String, String, String)> {
    let mut out = Vec::new();
    let (mut name, mut version, mut sum) = (None, None, None);
    let mut flush =
        |name: &mut Option<String>, version: &mut Option<String>, sum: &mut Option<String>| {
            if let (Some(n), Some(v), Some(c)) = (name.take(), version.take(), sum.take()) {
                out.push((n, v, c));
            }
            *name = None;
            *version = None;
            *sum = None;
        };
    for line in lock.lines() {
        let line = line.trim();
        if line == "[[package]]" {
            flush(&mut name, &mut version, &mut sum);
        } else if let Some((k, v)) = line.split_once(" = ") {
            let v = v.trim().trim_matches('"').to_string();
            match k {
                "name" => name = Some(v),
                "version" => version = Some(v),
                "checksum" => sum = Some(v),
                _ => {}
            }
        }
    }
    flush(&mut name, &mut version, &mut sum);
    out
}

/// One npm package a lock file pins to a registry tarball: `(name, version, sha512 checksum)`.
pub type NpmPin = (String, String, Checksum);

/// The packages of a `package-lock.json` (or `npm-shrinkwrap.json`) that npm fetched from a
/// registry and states a sha512 `integrity` for. Lockfile v2/v3 `packages` and v1's nested
/// `dependencies` are both read. Links, bundled, `file:` and git dependencies state no registry
/// tarball and are skipped, as is an entry whose only digest is sha1: a sha1 match proves too
/// little for a tier every tenant reads. Each pin appears once however often the lock names it.
pub fn npm_lock_integrities(lock: &str) -> Result<Vec<NpmPin>> {
    let v: serde_json::Value = serde_json::from_str(lock)?;
    let mut out = std::collections::BTreeSet::new();
    let mut take = |name: &str, e: &serde_json::Value| {
        let s = |k: &str| e.get(k).and_then(|x| x.as_str());
        let flag = |k: &str| e.get(k).and_then(|x| x.as_bool()).unwrap_or(false);
        if name.is_empty() || flag("link") || flag("bundled") || flag("inBundle") {
            return;
        }
        let from_registry =
            s("resolved").is_none_or(|r| r.starts_with("https://") || r.starts_with("http://"));
        let (Some(version), Some(sri)) = (s("version"), s("integrity")) else { return };
        if !from_registry {
            return;
        }
        let Some(hex) = sri_sha512_hex(sri) else { return };
        let Ok(sum) = Checksum::new(Algo::Sha512, &hex) else { return };
        out.insert((s("name").unwrap_or(name).to_string(), version.to_string(), sum.hex));
    };
    if let Some(pkgs) = v.get("packages").and_then(|p| p.as_object()) {
        for (path, e) in pkgs {
            // "node_modules/a/node_modules/@s/b" names "@s/b"; "" is the project itself.
            let name = path.rsplit_once("node_modules/").map_or("", |(_, n)| n);
            take(name, e);
        }
    } else if let Some(deps) = v.get("dependencies").and_then(|d| d.as_object()) {
        let mut stack: Vec<(&String, &serde_json::Value)> = deps.iter().collect();
        while let Some((name, e)) = stack.pop() {
            take(name, e);
            if let Some(nested) = e.get("dependencies").and_then(|d| d.as_object()) {
                stack.extend(nested.iter());
            }
        }
    }
    Ok(out
        .into_iter()
        .map(|(n, ver, hex)| (n, ver, Checksum { algo: Algo::Sha512, hex }))
        .collect())
}

/// The sha512 of an SRI string (`sha512-<base64>`, possibly one of several space-separated
/// digests), as lowercase hex.
pub fn sri_sha512_hex(sri: &str) -> Option<String> {
    let b64 = sri.split_whitespace().find_map(|t| t.strip_prefix("sha512-"))?;
    let b64 = b64.split('?').next()?; // SRI options follow a '?'
    let bytes = base64_std(b64)?;
    (bytes.len() == 64).then(|| hex_of(&bytes))
}

fn base64_std(s: &str) -> Option<Vec<u8>> {
    let val = |c: u8| -> Option<u32> {
        Some(match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        } as u32)
    };
    let s = s.trim_end_matches('=').as_bytes();
    let mut out = Vec::with_capacity(s.len() * 3 / 4);
    let (mut acc, mut bits) = (0u32, 0u32);
    for &c in s {
        acc = (acc << 6) | val(c)?;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
        }
    }
    Some(out)
}

/// Where npm's own content cache (`~/.npm/_cacache`) keeps the bytes whose sha512 is `hex`:
/// `content-v2/sha512/HH/HH/REST`. That cache is content-addressed by the same digest a lock
/// states, so a machine that ran `npm ci` already holds every tarball its lock pins.
pub fn npm_cacache_path(cacache: &std::path::Path, hex: &str) -> PathBuf {
    cacache.join("content-v2/sha512").join(&hex[..2]).join(&hex[2..4]).join(&hex[4..])
}

/// The file name `npm pack` writes for a package: `@scope/name` 1.0.0 is `scope-name-1.0.0.tgz`.
pub fn npm_pack_name(name: &str, version: &str) -> String {
    format!("{}-{version}.tgz", name.trim_start_matches('@').replace('/', "-"))
}

#[cfg(test)]
mod xz_tests {
    use super::*;

    fn tar_xz() -> Vec<u8> {
        let mut tar = tar::Builder::new(Vec::new());
        // Enough incompressible-ish bytes that xz's output outgrows a pipe buffer.
        let body: Vec<u8> =
            (0..400_000u32).map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8).collect();
        let mut h = tar::Header::new_gnu();
        h.set_size(body.len() as u64);
        h.set_mode(0o755);
        h.set_cksum();
        tar.append_data(&mut h, "pkg/bin/tool", body.as_slice()).unwrap();
        xz(tar.into_inner().unwrap())
    }

    /// `xz -zc -0` of `bytes`, fed from a thread so a large input cannot fill both pipes.
    fn xz(bytes: Vec<u8>) -> Vec<u8> {
        let mut child = std::process::Command::new("xz")
            .args(["-zc", "-0"])
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let mut stdin = child.stdin.take().unwrap();
        let writer = std::thread::spawn(move || {
            use std::io::Write as _;
            stdin.write_all(&bytes).unwrap();
        });
        let out = child.wait_with_output().unwrap();
        writer.join().unwrap();
        assert!(out.status.success());
        out.stdout
    }

    /// Our xz child was already reaped by `unpack_xz`: `waitpid` on it says there is no such child (ECHILD).
    /// A child still running (or a zombie no one waited) would return 0 or its pid.
    #[cfg(unix)]
    fn reaped(pid: u32) -> bool {
        let mut status = 0;
        // SAFETY: waitpid with WNOHANG on a pid this process spawned; it only reads that child's state.
        let r = unsafe { libc::waitpid(pid as libc::pid_t, &mut status, libc::WNOHANG) };
        r == -1 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ECHILD)
    }

    #[cfg(not(unix))]
    fn reaped(_pid: u32) -> bool {
        true
    }

    type Unpacked = Result<BTreeMap<String, (Vec<u8>, bool)>>;

    fn run(archive: Vec<u8>, strip: usize) -> (Unpacked, u32) {
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let mut pid = 0;
            let out = unpack_xz(&archive, strip, |p| pid = p);
            let _ = tx.send((out.map_err(|e| e.to_string()), pid));
        });
        let (out, pid) =
            rx.recv_timeout(std::time::Duration::from_secs(30)).expect("unpack_xz deadlocked");
        (out.map_err(Into::into), pid)
    }

    #[test]
    fn valid_xz_unpacks_and_reaps_xz() {
        let (out, pid) = run(tar_xz(), 1);
        let files = out.unwrap();
        let (bytes, exec) = &files["bin/tool"];
        assert_eq!(bytes.len(), 400_000);
        assert!(exec);
        assert!(reaped(pid), "xz {pid} still running");
    }

    #[test]
    fn truncated_xz_errors_and_reaps_xz() {
        let mut archive = tar_xz();
        archive.truncate(archive.len() / 2);
        let (out, pid) = run(archive, 1);
        let err = out.unwrap_err().to_string();
        assert!(!err.to_lowercase().contains("broken pipe"), "feeder error hid the cause: {err}");
        assert!(reaped(pid), "xz {pid} still running");
    }

    #[test]
    fn strip_error_wins_over_the_feeders_broken_pipe() {
        // A path escaping the tree fails in read_tar early, while xz still has input: the cause must surface.
        let mut tar = tar::Builder::new(Vec::new());
        let mut h = tar::Header::new_gnu();
        h.set_size(1);
        h.set_cksum();
        let name = b"pkg/../../evil";
        h.as_old_mut().name[..name.len()].copy_from_slice(name);
        h.set_cksum();
        tar.append(&h, &b"x"[..]).unwrap();
        let mut rest = tar::Header::new_gnu();
        // Incompressible, so the compressed archive is far bigger than a pipe buffer and the feeder is still
        // writing when read_tar fails.
        let mut x = 0x9e37_79b9_7f4a_7c15u64;
        let pad: Vec<u8> = (0..2_000_000)
            .map(|_| {
                x ^= x << 13;
                x ^= x >> 7;
                x ^= x << 17;
                (x >> 32) as u8
            })
            .collect();
        rest.set_size(pad.len() as u64);
        rest.set_cksum();
        tar.append_data(&mut rest, "pkg/pad", pad.as_slice()).unwrap();
        let archive = xz(tar.into_inner().unwrap());
        assert!(archive.len() > 1_000_000, "the pad must stay incompressible");
        let (res, pid) = run(archive, 1);
        let err = res.unwrap_err().to_string();
        assert!(err.contains("leaves the tree"), "got {err}");
        assert!(reaped(pid), "xz {pid} still running");
    }
}
