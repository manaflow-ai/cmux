//! Cross-platform SSH payloads for a signed native client.
//!
//! The packager authenticates the release manifest before embedding it. Runtime
//! accepts only that client's exact build and checks the payload before SSH sees it.
//! The native app ships some payloads beside the manifest and only the checksum of
//! the others; those are downloaded from the immutable per-commit release once,
//! checked against the pin and cached by checksum for every later host.
//! A macOS host gets this client's own executable, or its matching slice of a
//! universal binary, so the app ships no macOS payload: it is this exact signed
//! build. Only an architecture the client lacks is downloaded.
//! npm platform packages ship the same manifest without payloads; the bootstrap
//! then checks the npm-downloaded binary on the remote before running it.

use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock, PoisonError};
use std::time::Duration;

use serde::Deserialize;
use sha2::{Digest, Sha256};
use tokio::sync::watch;

use crate::ssh_bootstrap::BootstrapError;

#[derive(Deserialize)]
struct ArtifactManifest {
    commit: String,
    binaries: HashMap<String, String>,
}

/// The per-user cache for downloaded SSH payloads: `~/Library/Caches` on
/// macOS, `$XDG_CACHE_HOME` or `~/.cache` elsewhere.
pub(crate) fn default_payload_cache() -> Option<PathBuf> {
    let base = if std::env::consts::OS == "macos" {
        PathBuf::from(std::env::var_os("HOME")?).join("Library/Caches")
    } else if let Some(cache) = std::env::var_os("XDG_CACHE_HOME").filter(|value| !value.is_empty())
    {
        PathBuf::from(cache)
    } else {
        PathBuf::from(std::env::var_os("HOME")?).join(".cache")
    };
    Some(base.join("cmux/cmux-tui-ssh"))
}

/// The SHA-256 digests this client build pins for every remote platform, read
/// from `cmux-tui-ssh/manifest.json` next to the local executable. The native
/// app ships the payloads beside it; an npm platform package ships only the
/// manifest, and the remote then downloads the payload from npm.
pub(crate) struct PinnedArtifacts {
    directory: PathBuf,
    manifest: ArtifactManifest,
}

/// A remote platform's pinned digest and the npm package that publishes it.
pub(crate) struct PinnedPlatform {
    pub(crate) sha256: String,
    pub(crate) npm_package: &'static str,
}

impl PinnedArtifacts {
    /// Returns `None` when no manifest ships with this build. Dev and source
    /// builds lack one; any manifest that exists must name this exact build.
    pub(crate) fn load(
        executable: &Path,
        build_identity: &str,
    ) -> Result<Option<Self>, BootstrapError> {
        let Some(parent) = executable.parent() else { return Ok(None) };
        let directory = parent.join("cmux-tui-ssh");
        let bytes = match std::fs::read(directory.join("manifest.json")) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(BootstrapError::Io(error)),
        };
        let manifest: ArtifactManifest = serde_json::from_slice(&bytes)
            .map_err(|_| BootstrapError::Configuration("invalid SSH artifact manifest".into()))?;
        if manifest.commit != build_identity {
            return Err(BootstrapError::Configuration(
                "SSH artifact manifest belongs to a different client build".into(),
            ));
        }
        Ok(Some(Self { directory, manifest }))
    }

    /// Returns `None` for a platform no release publishes. A published
    /// platform without a well-formed digest is a packaging failure and must
    /// not fall back to an unverified install.
    pub(crate) fn platform(
        &self,
        os: &str,
        arch: &str,
    ) -> Result<Option<PinnedPlatform>, BootstrapError> {
        let Some((target, npm_package)) = release_target(os, arch) else { return Ok(None) };
        let sha256 = self
            .manifest
            .binaries
            .get(&format!("cmux-tui-{target}"))
            .filter(|digest| {
                digest.len() == 64 && digest.bytes().all(|byte| byte.is_ascii_hexdigit())
            })
            .ok_or_else(|| {
                BootstrapError::Configuration(
                    "SSH artifact manifest lacks a checksum for this platform".into(),
                )
            })?
            .to_ascii_lowercase();
        Ok(Some(PinnedPlatform { sha256, npm_package }))
    }
}

/// The Rust target and npm platform package for a normalized remote platform.
fn release_target(os: &str, arch: &str) -> Option<(&'static str, &'static str)> {
    match (os, arch) {
        ("linux", "aarch64") => Some(("aarch64-unknown-linux-musl", "cmux-tui-linux-arm64")),
        ("linux", "x86_64") => Some(("x86_64-unknown-linux-musl", "cmux-tui-linux-x64")),
        ("macos", "aarch64") => Some(("aarch64-apple-darwin", "cmux-tui-darwin-arm64")),
        ("macos", "x86_64") => Some(("x86_64-apple-darwin", "cmux-tui-darwin-x64")),
        _ => None,
    }
}

/// Where a remote platform's pinned executable comes from.
pub(crate) enum Payload {
    /// Shipped beside the manifest and already checked against its pin.
    Bundled(PathBuf),
    /// This client's own executable, which already is the remote Mac's build.
    Client(PathBuf),
    /// The remote Mac's slice of this client's universal executable;
    /// [`extract_client_slice`] copies it out.
    ClientSlice(ClientSlice),
    /// Pinned but not shipped; [`fetch_published`] downloads it.
    Published(PublishedPayload),
}

/// The range of a universal executable that holds one architecture's build.
#[derive(Clone)]
pub(crate) struct ClientSlice {
    executable: PathBuf,
    offset: u64,
    size: u64,
    cache: PathBuf,
    name: String,
}

const MH_MAGIC_64: u32 = 0xfeed_facf;
const FAT_MAGIC: u32 = 0xcafe_babe;
const FAT_MAGIC_64: u32 = 0xcafe_babf;
const CPU_TYPE_X86_64: u32 = 0x0100_0007;
const CPU_TYPE_ARM64: u32 = 0x0100_000c;

/// Where this client's executable holds the build for a Mac of `arch`.
enum ClientArchitecture {
    Whole,
    Slice { offset: u64, size: u64 },
}

fn client_architecture(
    executable: &Path,
    arch: &str,
) -> std::io::Result<Option<ClientArchitecture>> {
    let cpu = match arch {
        "aarch64" => CPU_TYPE_ARM64,
        "x86_64" => CPU_TYPE_X86_64,
        _ => return Ok(None),
    };
    let mut file = std::fs::File::open(executable)?;
    let length = file.metadata()?.len();
    let mut header = [0_u8; 8];
    if file.read_exact(&mut header).is_err() {
        return Ok(None);
    }
    let word = |bytes: &[u8]| u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
    if u32::from_le_bytes([header[0], header[1], header[2], header[3]]) == MH_MAGIC_64 {
        let header_cpu = u32::from_le_bytes([header[4], header[5], header[6], header[7]]);
        return Ok((header_cpu == cpu).then_some(ClientArchitecture::Whole));
    }
    let entry_size = match word(&header) {
        FAT_MAGIC => 20,
        FAT_MAGIC_64 => 32,
        _ => return Ok(None),
    };
    let count = word(&header[4..]) as usize;
    if count > 16 {
        return Ok(None);
    }
    let mut entries = vec![0_u8; entry_size * count];
    if file.read_exact(&mut entries).is_err() {
        return Ok(None);
    }
    for entry in entries.chunks_exact(entry_size) {
        let (offset, size) = if entry_size == 20 {
            (u64::from(word(&entry[8..])), u64::from(word(&entry[12..])))
        } else {
            let wide = |bytes: &[u8]| (u64::from(word(bytes)) << 32) | u64::from(word(&bytes[4..]));
            (wide(&entry[8..]), wide(&entry[16..]))
        };
        let inside = size > 0 && offset.checked_add(size).is_some_and(|end| end <= length);
        if word(entry) == cpu && inside {
            return Ok(Some(ClientArchitecture::Slice { offset, size }));
        }
    }
    Ok(None)
}

/// A pinned executable that the native app downloads instead of bundling.
#[derive(Clone)]
pub(crate) struct PublishedPayload {
    url: String,
    sha256: String,
    cache_path: PathBuf,
    proxy_pac: Option<String>,
}

/// Where the published builds live and where downloads are cached.
pub(crate) struct PayloadSource<'a> {
    pub(crate) base_url: &'a str,
    pub(crate) cache: Option<&'a Path>,
    /// Tests only: replaces the system proxy settings with this PAC script.
    pub(crate) proxy_pac: Option<&'a str>,
}

pub(crate) fn payload(
    executable: &Path,
    build_identity: &str,
    os: &str,
    arch: &str,
    source: &PayloadSource<'_>,
) -> Result<Option<Payload>, BootstrapError> {
    let Some(pinned) = PinnedArtifacts::load(executable, build_identity)? else {
        return Ok(None);
    };
    let Some(platform) = pinned.platform(os, arch)? else { return Ok(None) };
    let Some((target, _)) = release_target(os, arch) else { return Ok(None) };
    let expected = platform.sha256;
    let name = format!("cmux-tui-{target}");
    let path = pinned.directory.join(&name);
    match file_sha256(&path) {
        Ok(actual) if actual == expected => Ok(Some(Payload::Bundled(path))),
        Ok(_) => Err(BootstrapError::Configuration("SSH artifact checksum mismatch".into())),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            // A Mac runs this client's own build. It is the signed executable
            // running now, so it needs no pin; only an architecture the client
            // lacks falls through to the pinned download.
            if os == "macos" {
                match client_architecture(executable, arch).map_err(BootstrapError::Io)? {
                    Some(ClientArchitecture::Whole) => {
                        return Ok(Some(Payload::Client(executable.to_path_buf())));
                    }
                    Some(ClientArchitecture::Slice { offset, size }) => {
                        // Without a cache the whole universal executable is
                        // uploaded; it runs on any Mac it has a slice for.
                        let Some(cache) = source.cache else {
                            return Ok(Some(Payload::Client(executable.to_path_buf())));
                        };
                        return Ok(Some(Payload::ClientSlice(ClientSlice {
                            executable: executable.to_path_buf(),
                            offset,
                            size,
                            cache: cache.to_path_buf(),
                            name,
                        })));
                    }
                    None => {}
                }
            }
            // Only the manifest's checksum ships for this platform. The download
            // must still match it, so absence never becomes an unverified upload.
            let cache = source.cache.ok_or_else(|| {
                BootstrapError::Configuration(
                    "SSH artifact is not bundled and no download cache is available".into(),
                )
            })?;
            Ok(Some(Payload::Published(PublishedPayload {
                url: format!(
                    "{}/{}/{name}",
                    source.base_url.trim_end_matches('/'),
                    pinned.manifest.commit
                ),
                cache_path: cache.join(format!("{expected}-{name}")),
                sha256: expected,
                proxy_pac: source.proxy_pac.map(str::to_owned),
            })))
        }
        Err(error) => Err(BootstrapError::Io(error)),
    }
}

fn file_sha256(path: &Path) -> std::io::Result<String> {
    let mut input = std::fs::File::open(path)?;
    let mut digest = Sha256::new();
    let mut buffer = [0_u8; 64 * 1024];
    loop {
        let count = input.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        digest.update(&buffer[..count]);
    }
    Ok(format!("{:x}", digest.finalize()))
}

type DownloadResult = Option<Result<PathBuf, String>>;
type Downloads = Mutex<HashMap<PathBuf, watch::Receiver<DownloadResult>>>;
static DOWNLOADS: OnceLock<Downloads> = OnceLock::new();
/// Bounds one curl run. A connect's bootstrap budget is shorter, so a slow
/// link finishes the download across connects by resuming its partial file.
const DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(600);
/// Cached builds of other versions are deleted once untouched this long.
const CACHE_RETENTION: Duration = Duration::from_secs(30 * 86_400);

fn downloads() -> std::sync::MutexGuard<'static, HashMap<PathBuf, watch::Receiver<DownloadResult>>>
{
    DOWNLOADS.get_or_init(Default::default).lock().unwrap_or_else(PoisonError::into_inner)
}

/// Removes a download's entry however its task ends, so a panic or a runtime
/// shutdown cannot leave later callers waiting on a closed channel.
struct DownloadEntry(PathBuf);

impl Drop for DownloadEntry {
    fn drop(&mut self) {
        downloads().remove(&self.0);
    }
}

async fn sha256_of(path: PathBuf) -> std::io::Result<String> {
    tokio::task::spawn_blocking(move || file_sha256(&path))
        .await
        .map_err(|error| std::io::Error::other(error.to_string()))?
}

async fn is_cached(payload: &PublishedPayload) -> bool {
    sha256_of(payload.cache_path.clone()).await.is_ok_and(|actual| actual == payload.sha256)
}

/// Marks a cached build as in use, so pruning keeps it.
fn touch(path: &Path) {
    let _ = std::fs::File::options()
        .write(true)
        .open(path)
        .and_then(|file| file.set_modified(std::time::SystemTime::now()));
}

/// Hashes exactly one architecture's bytes, optionally copying them to a
/// writer, with memory independent of the size of the executable.
fn hash_slice(
    executable: &mut impl Read,
    mut remaining: u64,
    mut output: impl std::io::Write,
) -> std::io::Result<String> {
    let mut digest = Sha256::new();
    let mut buffer = [0_u8; 64 * 1024];
    while remaining > 0 {
        let count = remaining.min(buffer.len() as u64) as usize;
        let chunk = &mut buffer[..count];
        executable.read_exact(chunk)?;
        output.write_all(chunk)?;
        digest.update(&*chunk);
        remaining -= count as u64;
    }
    Ok(format!("{:x}", digest.finalize()))
}

/// Copies a remote Mac's slice out of this client's universal executable into
/// the cache, named by its SHA-256, and returns the copy. A cached copy is used
/// only while it still matches the slice.
pub(crate) async fn extract_client_slice(slice: &ClientSlice) -> Result<PathBuf, BootstrapError> {
    let slice = slice.clone();
    tokio::task::spawn_blocking(move || -> std::io::Result<PathBuf> {
        let mut executable = std::fs::File::open(&slice.executable)?;
        executable.seek(SeekFrom::Start(slice.offset))?;
        let digest = hash_slice(&mut executable, slice.size, std::io::sink())?;
        let file_name = format!("{digest}-{}", slice.name);
        let path = slice.cache.join(&file_name);
        if file_sha256(&path).is_ok_and(|actual| actual == digest) {
            touch(&path);
            return Ok(path);
        }
        std::fs::create_dir_all(&slice.cache)?;
        // Concurrent bootstraps, in this process or another, each write their
        // own file; the rename makes whichever finishes the shared copy.
        static EXTRACTIONS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let extraction = EXTRACTIONS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let partial =
            slice.cache.join(format!("{file_name}.{}-{extraction}.partial", std::process::id()));
        let mut staged = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&partial)?;
        let result = (|| {
            executable.seek(SeekFrom::Start(slice.offset))?;
            let copied = hash_slice(&mut executable, slice.size, &mut staged)?;
            // The executable could change between the two reads. Never
            // publish a copy under the digest of different bytes.
            if copied != digest {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "SSH architecture slice changed during extraction",
                ));
            }
            Ok(())
        })();
        drop(staged);
        if let Err(error) = result.and_then(|()| std::fs::rename(&partial, &path)) {
            // Pruning keeps names that start with this build's, so a failed
            // copy would otherwise stay until the version changes.
            let _ = std::fs::remove_file(&partial);
            return Err(error);
        }
        prune_cache(&slice.cache, &file_name);
        Ok(path)
    })
    .await
    .map_err(|error| BootstrapError::Io(std::io::Error::other(error.to_string())))?
    .map_err(BootstrapError::Io)
}

/// Returns the cached copy of `payload`, downloading it first when needed.
/// Bootstraps in this process share cache validation and downloads; the cache
/// holds only files that matched the pin.
pub(crate) async fn fetch_published(payload: &PublishedPayload) -> Result<PathBuf, BootstrapError> {
    let mut receiver = {
        let mut downloads = downloads();
        if let Some(receiver) = downloads.get(&payload.cache_path) {
            receiver.clone()
        } else {
            let (sender, receiver) = watch::channel(None);
            downloads.insert(payload.cache_path.clone(), receiver.clone());
            let payload = payload.clone();
            tokio::spawn(async move {
                let entry = DownloadEntry(payload.cache_path.clone());
                let result = if is_cached(&payload).await {
                    touch(&payload.cache_path);
                    Ok(payload.cache_path.clone())
                } else {
                    download(&payload).await
                };
                // A subsequent request must revalidate rather than reuse a
                // completed result that is still registered in the map.
                drop(entry);
                let _ = sender.send(Some(result));
            });
            receiver
        }
    };
    let result = receiver
        .wait_for(Option::is_some)
        .await
        .map_err(|_| BootstrapError::PayloadDownload("the download stopped".into()))?
        .clone();
    result
        .unwrap_or_else(|| Err("the download stopped".into()))
        .map_err(BootstrapError::PayloadDownload)
}

async fn download(payload: &PublishedPayload) -> Result<PathBuf, String> {
    let directory =
        payload.cache_path.parent().ok_or("the download cache has no directory")?.to_path_buf();
    let file_name = payload
        .cache_path
        .file_name()
        .ok_or("the download has no file name")?
        .to_string_lossy()
        .into_owned();
    let partial = directory.join(format!("{file_name}.partial"));
    // Another cmux-tui process may be fetching the same build: hold the lock
    // while appending to the shared partial file, then look again.
    let lock_path = directory.join(format!("{file_name}.lock"));
    let _lock = tokio::task::spawn_blocking(move || -> std::io::Result<std::fs::File> {
        std::fs::create_dir_all(lock_path.parent().unwrap_or(Path::new(".")))?;
        let lock =
            std::fs::File::options().create(true).truncate(false).write(true).open(&lock_path)?;
        lock.lock()?;
        Ok(lock)
    })
    .await
    .map_err(|error| error.to_string())?
    .map_err(|error| format!("could not lock the download cache: {error}"))?;
    if is_cached(payload).await {
        return Ok(payload.cache_path.clone());
    }
    if !sha256_of(partial.clone()).await.is_ok_and(|actual| actual == payload.sha256) {
        // Try each route the system proxy settings give for the URL, in order,
        // like URLSession. A failed route leaves its partial file to resume.
        let routes = {
            let url = payload.url.clone();
            let pac = payload.proxy_pac.clone();
            tokio::task::spawn_blocking(move || {
                crate::ssh_payload_proxy::routes(&url, pac.as_deref())
            })
            .await
            .unwrap_or_default()
        };
        let attempts: Vec<_> =
            if routes.is_empty() { vec![None] } else { routes.iter().map(Some).collect() };
        let last = attempts.len() - 1;
        let mut errors = Vec::new();
        for (index, route) in attempts.into_iter().enumerate() {
            match run_curl(payload, &partial, route, index < last).await {
                Ok(()) => {
                    errors.clear();
                    break;
                }
                Err(error) => errors.push(match route {
                    Some(crate::ssh_payload_proxy::ProxyRoute::Via(proxy)) => {
                        format!("through {proxy}: {error}")
                    }
                    _ => error,
                }),
            }
        }
        if !errors.is_empty() {
            return Err(errors.join("; ").chars().take(800).collect());
        }
        let actual = sha256_of(partial.clone()).await.map_err(|error| error.to_string())?;
        if actual != payload.sha256 {
            let _ = std::fs::remove_file(&partial);
            return Err("the downloaded file does not match its SHA-256 checksum pin".into());
        }
    }
    std::fs::rename(&partial, &payload.cache_path).map_err(|error| error.to_string())?;
    prune_cache(&directory, &file_name);
    Ok(payload.cache_path.clone())
}

/// Appends `payload` to `partial` with curl, through `route` when given.
async fn run_curl(
    payload: &PublishedPayload,
    partial: &Path,
    route: Option<&crate::ssh_payload_proxy::ProxyRoute>,
    fallback_follows: bool,
) -> Result<(), String> {
    let mut command = tokio::process::Command::new("curl");
    // --continue-at - resumes what an earlier connect left. A stalled
    // transfer fails within a minute instead of holding every bootstrap.
    command.args(["--fail", "--silent", "--show-error", "--location"]);
    command.args(["--speed-limit", "1024", "--speed-time", "60", "--continue-at", "-"]);
    // A route with a fallback after it gives up quickly, so an unreachable
    // proxy does not spend the connect's budget before DIRECT is tried.
    if fallback_follows {
        command.args(["--retry", "0", "--connect-timeout", "10"]);
    } else {
        command.args(["--retry", "2", "--connect-timeout", "20"]);
    }
    if payload.url.starts_with("https://") {
        command.args(["--proto", "=https", "--proto-redir", "=https", "--tlsv1.2"]);
    }
    if let Some(route) = route {
        command.args(route.curl_args());
    }
    command
        .arg("--output")
        .arg(partial)
        .arg(&payload.url)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    let output = tokio::time::timeout(DOWNLOAD_TIMEOUT, command.output())
        .await
        .map_err(|_| "it did not finish in ten minutes".to_string())?
        .map_err(|error| format!("could not run curl: {error}"))?;
    if output.status.success() {
        return Ok(());
    }
    let stderr = String::from_utf8_lossy(&output.stderr);
    let stderr = stderr.trim();
    if stderr.contains("416") {
        // The partial file is longer than the build: it cannot be resumed.
        let _ = std::fs::remove_file(partial);
    }
    Err(if stderr.is_empty() {
        format!("curl exited with {}", output.status)
    } else {
        stderr.chars().take(400).collect()
    })
}

/// Deletes cached builds, and leftover partial and lock files, that are not
/// `keep` and have not been touched for [`CACHE_RETENTION`].
fn prune_cache(directory: &Path, keep: &str) {
    let Ok(entries) = std::fs::read_dir(directory) else { return };
    let now = std::time::SystemTime::now();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if name == keep || name.starts_with(keep) {
            continue;
        }
        let stale =
            entry.metadata().and_then(|metadata| metadata.modified()).is_ok_and(|modified| {
                now.duration_since(modified).is_ok_and(|age| age > CACHE_RETENTION)
            });
        if stale && name.contains("cmux-tui-") {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn extracted_client_slice_copies_exact_range_and_repairs_cache() {
        let root = tempfile::tempdir().unwrap();
        let executable = root.path().join("cmux-tui");
        let prefix = b"unrelated header";
        let bytes = b"fixture architecture payload\n".repeat(8_192);
        let mut universal = prefix.to_vec();
        universal.extend_from_slice(&bytes);
        universal.extend_from_slice(b"another architecture");
        std::fs::write(&executable, universal).unwrap();

        let cache = root.path().join("cache");
        let slice = ClientSlice {
            executable,
            offset: prefix.len() as u64,
            size: bytes.len() as u64,
            cache: cache.clone(),
            name: "cmux-tui-aarch64-apple-darwin".into(),
        };
        let expected = cache.join(format!("{:x}-{}", Sha256::digest(&bytes), slice.name));
        assert_eq!(extract_client_slice(&slice).await.unwrap(), expected);
        assert_eq!(std::fs::read(&expected).unwrap(), bytes);
        assert_eq!(extract_client_slice(&slice).await.unwrap(), expected);

        std::fs::write(&expected, b"invalid cached bytes").unwrap();
        let (first, second) =
            tokio::join!(extract_client_slice(&slice), extract_client_slice(&slice));
        assert_eq!(first.unwrap(), expected);
        assert_eq!(second.unwrap(), expected);
        assert_eq!(std::fs::read(&expected).unwrap(), bytes);
        assert_eq!(std::fs::read_dir(&cache).unwrap().count(), 1);
    }

    #[tokio::test]
    async fn extracted_client_slice_rejects_truncated_source() {
        let root = tempfile::tempdir().unwrap();
        let executable = root.path().join("cmux-tui");
        std::fs::write(&executable, b"short source").unwrap();
        let slice = ClientSlice {
            executable,
            offset: 4,
            size: 64 * 1024 + 1,
            cache: root.path().join("cache"),
            name: "cmux-tui-aarch64-apple-darwin".into(),
        };
        assert!(matches!(
            extract_client_slice(&slice).await,
            Err(BootstrapError::Io(error)) if error.kind() == std::io::ErrorKind::UnexpectedEof
        ));
        assert!(!slice.cache.exists());
    }

    #[test]
    fn unsupported_companion_leaves_local_binary_compatibility_to_bootstrap() {
        let root = tempfile::tempdir().unwrap();
        let directory = root.path().join("cmux-tui-ssh");
        std::fs::create_dir(&directory).unwrap();
        std::fs::write(
            directory.join("manifest.json"),
            br#"{"commit":"fixture-build","binaries":{}}"#,
        )
        .unwrap();
        let executable = root.path().join("cmux-tui");
        let source =
            PayloadSource { base_url: "https://files.example", cache: None, proxy_pac: None };
        assert!(
            payload(&executable, "fixture-build", "linux", "riscv64", &source).unwrap().is_none()
        );
        // Known targets still require their attested checksum: absence cannot
        // silently turn a packaging failure into an unverified upload.
        assert!(matches!(
            payload(&executable, "fixture-build", "linux", "x86_64", &source),
            Err(BootstrapError::Configuration(_))
        ));
        assert!(matches!(
            payload(&executable, "another-build", "linux", "riscv64", &source),
            Err(BootstrapError::Configuration(_))
        ));
    }

    #[test]
    fn unbundled_payload_without_a_cache_is_a_configuration_error() {
        let root = tempfile::tempdir().unwrap();
        let directory = root.path().join("cmux-tui-ssh");
        std::fs::create_dir(&directory).unwrap();
        std::fs::write(
            directory.join("manifest.json"),
            format!(
                r#"{{"commit":"fixture-build","binaries":{{"cmux-tui-x86_64-unknown-linux-musl":"{}"}}}}"#,
                "a".repeat(64)
            ),
        )
        .unwrap();
        let executable = root.path().join("cmux-tui");
        let without_cache =
            PayloadSource { base_url: "https://files.example", cache: None, proxy_pac: None };
        assert!(matches!(
            payload(&executable, "fixture-build", "linux", "x86_64", &without_cache),
            Err(BootstrapError::Configuration(_))
        ));
        let cache = root.path().join("cache");
        let with_cache = PayloadSource {
            base_url: "https://files.example/",
            cache: Some(&cache),
            proxy_pac: None,
        };
        let Ok(Some(Payload::Published(published))) =
            payload(&executable, "fixture-build", "linux", "x86_64", &with_cache)
        else {
            panic!("an unbundled pinned payload is published");
        };
        assert_eq!(
            published.url,
            "https://files.example/fixture-build/cmux-tui-x86_64-unknown-linux-musl"
        );
    }

    #[tokio::test]
    async fn published_payload_joins_active_verification() {
        let root = tempfile::tempdir().unwrap();
        let cache_path = root.path().join("cmux-tui-fixture");
        let bytes = b"fixture binary";
        std::fs::write(&cache_path, bytes).unwrap();
        let payload = PublishedPayload {
            url: "file:///unused".into(),
            sha256: format!("{:x}", Sha256::digest(bytes)),
            cache_path: cache_path.clone(),
            proxy_pac: None,
        };

        // A cache file can become visible while a fetch is already in flight.
        // The overlapping caller must consume that operation's outcome.
        let (sender, receiver) = watch::channel(None);
        assert!(downloads().insert(cache_path.clone(), receiver).is_none());
        let entry = DownloadEntry(cache_path.clone());
        let (result, ()) = tokio::join!(fetch_published(&payload), async {
            sender.send(Some(Err("fixture verification failed".into()))).unwrap();
        });
        assert!(matches!(
            result,
            Err(BootstrapError::PayloadDownload(message)) if message == "fixture verification failed"
        ));

        // The shared result is only in-flight work; later requests can retry.
        drop(entry);
        assert_eq!(fetch_published(&payload).await.unwrap(), cache_path);
    }

    #[tokio::test]
    async fn published_payload_rechecks_cache_after_completion() {
        let root = tempfile::tempdir().unwrap();
        let cache_path = root.path().join("cmux-tui-fixture");
        let bytes = b"fixture binary";
        std::fs::write(&cache_path, bytes).unwrap();
        let payload = PublishedPayload {
            url: "file:///unused".into(),
            sha256: format!("{:x}", Sha256::digest(bytes)),
            cache_path: cache_path.clone(),
            proxy_pac: None,
        };

        assert_eq!(fetch_published(&payload).await.unwrap(), cache_path);
        std::fs::write(&cache_path, b"invalid cached bytes").unwrap();
        // A complete, verified partial lets the repair run without networking.
        std::fs::write(root.path().join("cmux-tui-fixture.partial"), bytes).unwrap();

        assert_eq!(fetch_published(&payload).await.unwrap(), cache_path);
        assert_eq!(std::fs::read(&cache_path).unwrap(), bytes);
    }
}
