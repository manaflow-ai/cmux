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

use cmux_signed_envelope::linux_release::{self, Place as ReleasePlace};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use tokio::sync::watch;

use crate::ssh_bootstrap::BootstrapError;

/// `remote-probe` capability: a remote platform's build that the app does not
/// bundle is downloaded once, checked against the bundled manifest and cached,
/// so the app's packager may ship only its checksum.
pub const SSH_PAYLOAD_DOWNLOAD_CAPABILITY: &str = "ssh-payload-download";

/// `remote-probe` capability: a Mac host gets this client's own build or its
/// slice of a universal binary, so the packager may ship no macOS payload.
pub const SSH_PAYLOAD_MACOS_FROM_CLIENT_CAPABILITY: &str = "ssh-payload-macos-from-client";

#[derive(Deserialize)]
struct ArtifactManifest {
    commit: String,
    binaries: HashMap<String, String>,
}

/// The per-user cache for downloaded SSH payloads: `~/Library/Caches/cmux-next` on
/// macOS (never cmux Classic's `Caches/cmux`), `$XDG_CACHE_HOME/cmux` or `~/.cache/cmux` elsewhere.
pub(crate) fn default_payload_cache() -> Option<PathBuf> {
    let base = if std::env::consts::OS == "macos" {
        PathBuf::from(std::env::var_os("HOME")?).join("Library/Caches")
    } else if let Some(cache) = std::env::var_os("XDG_CACHE_HOME").filter(|value| !value.is_empty())
    {
        PathBuf::from(cache)
    } else {
        PathBuf::from(std::env::var_os("HOME")?).join(".cache")
    };
    let own = if std::env::consts::OS == "macos" { "cmux-next" } else { "cmux" };
    Some(base.join(own).join("cmux-tui-ssh"))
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
#[cfg_attr(test, derive(Default))]
pub(crate) struct PublishedPayload {
    url: String,
    sha256: String,
    /// The size a signed release file gives; None for a bundled manifest's pin.
    size: Option<u64>,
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
                size: None,
                proxy_pac: source.proxy_pac.map(str::to_owned),
            })))
        }
        Err(error) => Err(BootstrapError::Io(error)),
    }
}

/// Where this client's own published builds live (`SshBootstrapConfig::defaults`).
const PUBLISHED_BASE_URL: &str = "https://files.cmux.com/cmux-tui";

/// This client's own cmux-tui build for a Linux machine of `arch` (`x86_64`
/// or `aarch64`) and its SHA-256, as the manifest beside this executable pins
/// it: shipped there, or downloaded once from the immutable per-commit
/// release into the payload cache and checked against the pin. A Cloud
/// machine's in-place update installs it (cmux link machine update,
/// cx-rppd.13). A build that ships no manifest (DEV builds) takes the pin
/// from its own commit's signed release file instead ([`published_release`]),
/// or, for a tree-mode bundle whose commit was never published on its own,
/// from its cmux-tui tree's ([`published_tree_pin`]). Those files are
/// verified against the release keys before any field is read
/// (cmuxterm-hq docs/design/linux-signed-packages.md, path E); the unsigned
/// `<commit>/manifest.json` is never read. `Ok(None)` when nothing is
/// published (a source build of an unpublished or dirty tree); a commit
/// published only with the unsigned manifest, a file that does not verify, or
/// a payload that does not match its pin is an error, never an unverified file.
/// `identity` is the binary's `cmux_build_identity::BUILD_IDENTITY`.
pub async fn pinned_linux_payload(
    arch: &str,
    identity: &str,
) -> Result<Option<PinnedPayload>, BootstrapError> {
    let Some((pin, source)) = resolve_linux_pin(arch, identity).await? else { return Ok(None) };
    let path = match source {
        PinSource::Bundled(path) => path,
        PinSource::Published(published) => fetch_published(&published).await?,
    };
    Ok(Some(PinnedPayload { path, sha256: pin.sha256, commit: pin.commit }))
}

/// The pin [`pinned_linux_payload`] would install (its SHA-256 and the
/// commit that published it), resolved the same way but without downloading
/// the payload: what `cmux link machine pin` answers for the app's legacy
/// machine update.
pub async fn pinned_linux_pin(
    arch: &str,
    identity: &str,
) -> Result<Option<LinuxPin>, BootstrapError> {
    Ok(resolve_linux_pin(arch, identity).await?.map(|(pin, _)| pin))
}

/// This client's pinned Linux build for a machine: its SHA-256 (lowercase)
/// and the commit that published it (a tree-mode bundle's may be an earlier
/// commit than its own, of the same cmux-tui tree).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LinuxPin {
    pub sha256: String,
    pub commit: String,
}

/// Where a resolved Linux pin's file is: shipped beside the manifest, or to
/// be downloaded from the immutable release.
enum PinSource {
    Bundled(PathBuf),
    Published(PublishedPayload),
}

async fn resolve_linux_pin(
    arch: &str,
    identity: &str,
) -> Result<Option<(LinuxPin, PinSource)>, BootstrapError> {
    let executable = std::env::current_exe().map_err(BootstrapError::Io)?;
    let cache = default_payload_cache();
    let source =
        PayloadSource { base_url: PUBLISHED_BASE_URL, cache: cache.as_deref(), proxy_pac: None };
    let pin = |sha256: &str, commit: &str| LinuxPin {
        sha256: sha256.to_ascii_lowercase(),
        commit: commit.to_owned(),
    };
    match payload(&executable, identity, "linux", arch, &source)? {
        None => {
            // No manifest ships with this build. CI (cmux-tui-artifacts)
            // publishes a DEV build's commit, or the cmux-tui tree a
            // tree-mode bundle was built from: its manifest pins the same
            // build, and the download is still checked against that pin.
            let Some(cache) = cache else { return Ok(None) };
            let keys = cmux_signed_envelope::linux_release::trusted_keys();
            let own =
                published_release(PUBLISHED_BASE_URL, identity, "linux", arch, &cache, &keys).await;
            let tree_key =
                if matches!(own, Ok(Some(_))) { None } else { bundled_tree_key(&executable) };
            let published = match tree_key {
                None => own?,
                Some(key) => commit_or_tree(
                    own,
                    published_tree_pin(PUBLISHED_BASE_URL, &key, "linux", arch, &cache, &keys)
                        .await,
                )?,
            };
            let Some((published, commit)) = published else { return Ok(None) };
            Ok(Some((pin(&published.sha256, &commit), PinSource::Published(published))))
        }
        Some(Payload::Bundled(path)) => {
            // The manifest's own pin, which `payload` matched the file against.
            let pinned = PinnedArtifacts::load(&executable, identity)?
                .and_then(|pinned| pinned.platform("linux", arch).transpose())
                .transpose()?
                .ok_or_else(|| BootstrapError::Configuration("the Linux pin went away".into()))?;
            Ok(Some((pin(&pinned.sha256, identity), PinSource::Bundled(path))))
        }
        Some(Payload::Published(published)) => {
            Ok(Some((pin(&published.sha256, identity), PinSource::Published(published))))
        }
        Some(Payload::Client(_) | Payload::ClientSlice(_)) => Err(BootstrapError::Configuration(
            "a Linux payload resolved to this client's own build".into(),
        )),
    }
}

/// A tree-mode bundle's pin: its own commit's signed release file when that
/// gives one, else its tree's. A commit published before release files were
/// signed has only the unsigned manifest (`own` is the unsigned_only error):
/// the tree's signed file still pins the same build, so that error stands only
/// when the tree publishes nothing either. A tree file that fails to verify is
/// its own error, never an unpinned download.
fn commit_or_tree<T>(
    own: Result<Option<T>, BootstrapError>,
    tree: Result<Option<T>, BootstrapError>,
) -> Result<Option<T>, BootstrapError> {
    match (own, tree?) {
        (Ok(Some(found)), _) => Ok(Some(found)),
        (_, Some(found)) => Ok(Some(found)),
        (own, None) => own,
    }
}

/// The pin commit `commit`'s signed release file (`<base>/<commit>/release.json`)
/// gives for `os`/`arch`, and the commit that built it. None when `commit` is
/// not a plain commit (a dirty or local build) or nothing is published for it.
/// A commit published before CI signed release files (cmux#39452) has only the
/// unsigned `manifest.json`: that is refused with its reason, never trusted.
async fn published_release(
    base_url: &str,
    commit: &str,
    os: &str,
    arch: &str,
    cache: &Path,
    keys: &[cmux_signed_envelope::Key],
) -> Result<Option<(PublishedPayload, String)>, BootstrapError> {
    if !is_commit(commit) {
        return Ok(None);
    }
    let base = base_url.trim_end_matches('/');
    match published_file(&format!("{base}/{commit}/release.json")).await {
        Some(body) => release_pin(&body, ReleasePlace::Commit(commit), os, arch, cache, keys),
        None if published_file(&format!("{base}/{commit}/manifest.json")).await.is_some() => {
            Err(unsigned_only(commit))
        }
        None => Ok(None),
    }
}

fn unsigned_only(commit: &str) -> BootstrapError {
    BootstrapError::Configuration(format!(
        "cmux-tui {} is published without a signed release file (release.json), so its build \
         cannot be verified; install a cmux build that bundles its Linux build, or one built \
         after Linux release files were signed",
        commit.get(..12).unwrap_or(commit)
    ))
}

/// The pin the release file `body`, read from `place`, gives for `os`/`arch`
/// and the commit that built it: None for a platform no release publishes. A
/// file no release key signed, one of another kind, commit or tree, or one
/// without a well-formed entry for the platform is an error, never an
/// unpinned download.
fn release_pin(
    body: &[u8],
    place: ReleasePlace<'_>,
    os: &str,
    arch: &str,
    cache: &Path,
    keys: &[cmux_signed_envelope::Key],
) -> Result<Option<(PublishedPayload, String)>, BootstrapError> {
    let Some((target, _)) = release_target(os, arch) else { return Ok(None) };
    let refused = |why: String| {
        BootstrapError::Configuration(format!("the signed cmux-tui release file is refused: {why}"))
    };
    let release = linux_release::verify_at(body, keys, place, Some(&cache.join("pq-ratchet.json")))
        .map_err(refused)?;
    let file = release.binary(target, "cmux-tui").map_err(refused)?;
    let name = format!("cmux-tui-{target}");
    Ok(Some((
        PublishedPayload {
            url: file.url.clone(),
            cache_path: cache.join(format!("{}-{name}", file.sha256)),
            sha256: file.sha256.clone(),
            size: Some(file.size),
            proxy_pac: None,
        },
        release.commit,
    )))
}

/// One published file at `url`, or None when it is missing or did not come.
async fn published_file(url: &str) -> Option<Vec<u8>> {
    let mut command = tokio::process::Command::new("curl");
    command
        .args(["--fail", "--silent", "--show-error", "--location", "--max-time", "30"])
        .args(["--proto", "=https", "--proto-redir", "=https", "--tlsv1.2"])
        // A 404 the CDN edge cached before the commit was published is skipped.
        .arg(format!("{url}?t={}", std::process::id()))
        .stdin(std::process::Stdio::null())
        .kill_on_drop(true);
    let output =
        tokio::time::timeout(Duration::from_secs(40), command.output()).await.ok()?.ok()?;
    output.status.success().then_some(output.stdout)
}

/// This client's pinned build for a Linux machine: the file, its SHA-256 and
/// the commit that published it (a tree-mode bundle's may be an earlier
/// commit than its own, of the same cmux-tui tree).
#[derive(Debug)]
pub struct PinnedPayload {
    pub path: PathBuf,
    pub sha256: String,
    pub commit: String,
}

/// `cmux-tui/tree/<key>/source.json`: the commit that published a cmux-tui
/// tree and the digests it built (cmux-tui-artifacts' tree publish).
#[derive(Deserialize)]
struct TreeSource {
    key: String,
    commit: String,
    binaries: HashMap<String, String>,
}

/// The tree key of a tree-mode bundle: `key=` (40 hex) in the
/// `cmux-tui.version` beside `executable` when it says `mode=tree`
/// (scripts/cmux-next/bundle-cmux-tui.sh), else None.
fn bundled_tree_key(executable: &Path) -> Option<String> {
    tree_key_in(&std::fs::read_to_string(executable.with_file_name("cmux-tui.version")).ok()?)
}

fn tree_key_in(version: &str) -> Option<String> {
    if !version.lines().any(|line| line.trim() == "mode=tree") {
        return None;
    }
    let key = version.lines().find_map(|line| line.trim().strip_prefix("key="))?;
    let key = key.to_ascii_lowercase();
    is_commit(&key).then_some(key)
}

/// The pin of tree `key` for `os`/`arch` and the commit that published it:
/// the tree's own signed `tree/<key>/release.json` when it is published
/// (phase 1b), else the signed release file of the commit its
/// `tree/<key>/source.json` names, which must list the same digest
/// (RemoteInstaller.plan). None while the tree is not published; a source of
/// another tree, a commit that is not one, a release file that does not
/// verify, or a digest the tree does not vouch for is an error.
async fn published_tree_pin(
    base_url: &str,
    key: &str,
    os: &str,
    arch: &str,
    cache: &Path,
    keys: &[cmux_signed_envelope::Key],
) -> Result<Option<(PublishedPayload, String)>, BootstrapError> {
    let base = base_url.trim_end_matches('/');
    if let Some(body) = published_file(&format!("{base}/tree/{key}/release.json")).await {
        return release_pin(&body, ReleasePlace::Tree(key), os, arch, cache, keys);
    }
    let Some(source) = published_file(&format!("{base}/tree/{key}/source.json")).await else {
        return Ok(None);
    };
    let commit = tree_commit(key, &source)?;
    let Some((pin, commit)) = published_release(base, &commit, os, arch, cache, keys).await? else {
        return Ok(None);
    };
    tree_vouches(&source, &pin)?;
    Ok(Some((pin, commit)))
}

/// The publishing commit `source` (tree `key`'s source.json) names.
fn tree_commit(key: &str, source: &[u8]) -> Result<String, BootstrapError> {
    let source: TreeSource = serde_json::from_slice(source)
        .map_err(|_| BootstrapError::Configuration("invalid cmux-tui tree source".into()))?;
    let commit = source.commit.to_ascii_lowercase();
    if !source.key.eq_ignore_ascii_case(key) || !is_commit(&commit) {
        return Err(BootstrapError::Configuration(
            "the cmux-tui tree source names another tree or no commit".into(),
        ));
    }
    Ok(commit)
}

/// Whether the tree's own source.json lists `pin`'s digest for its file: a
/// tree that does not list it does not vouch for it.
fn tree_vouches(source: &[u8], pin: &PublishedPayload) -> Result<(), BootstrapError> {
    let source: TreeSource = serde_json::from_slice(source)
        .map_err(|_| BootstrapError::Configuration("invalid cmux-tui tree source".into()))?;
    let name = pin.url.rsplit('/').next().unwrap_or_default();
    match source.binaries.get(name) {
        Some(digest) if digest.eq_ignore_ascii_case(&pin.sha256) => Ok(()),
        _ => Err(BootstrapError::Configuration(
            "the cmux-tui tree does not list the published digest".into(),
        )),
    }
}

/// A 40-hex lowercase commit.
fn is_commit(text: &str) -> bool {
    text.len() == 40 && text.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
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

/// Copies a remote Mac's slice out of this client's universal executable into
/// the cache, named by its SHA-256, and returns the copy. A cached copy is used
/// only while it still matches the slice.
pub(crate) async fn extract_client_slice(slice: &ClientSlice) -> Result<PathBuf, BootstrapError> {
    let slice = slice.clone();
    tokio::task::spawn_blocking(move || -> std::io::Result<PathBuf> {
        let mut executable = std::fs::File::open(&slice.executable)?;
        executable.seek(SeekFrom::Start(slice.offset))?;
        let mut bytes = vec![0_u8; usize::try_from(slice.size).map_err(std::io::Error::other)?];
        executable.read_exact(&mut bytes)?;
        let digest = format!("{:x}", Sha256::digest(&bytes));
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
        if let Err(error) =
            std::fs::write(&partial, &bytes).and_then(|()| std::fs::rename(&partial, &path))
        {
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
/// Bootstraps in this process share one download; the cache holds only files
/// that matched the pin.
pub(crate) async fn fetch_published(payload: &PublishedPayload) -> Result<PathBuf, BootstrapError> {
    if is_cached(payload).await {
        touch(&payload.cache_path);
        return Ok(payload.cache_path.clone());
    }
    let mut receiver = {
        let mut downloads = downloads();
        if let Some(receiver) = downloads.get(&payload.cache_path) {
            receiver.clone()
        } else {
            let (sender, receiver) = watch::channel(None);
            downloads.insert(payload.cache_path.clone(), receiver.clone());
            let payload = payload.clone();
            tokio::spawn(async move {
                let _entry = DownloadEntry(payload.cache_path.clone());
                let _ = sender.send(Some(download(&payload).await));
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
    let _lock = tokio::task::spawn_blocking(move || lock_download(&lock_path))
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
        // The tree's wire-only `<name>.zst` sibling first (about a third of the bytes on a Linux build,
        // scripts/measure/linux-binary-zstd.py), when no raw partial is left to resume: it is decoded
        // into the partial and must match the signed size and SHA-256, else the raw object below.
        let decoded = !partial.exists()
            && fetch_zst_sibling(payload, &directory, &file_name, &partial, &attempts).await;
        let attempts = if decoded { Vec::new() } else { attempts };
        let last = attempts.len().saturating_sub(1);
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
        // files.cmux.com down (a Cloudflare outage, cmuxterm-hq
        // docs/rfd/0146-distribute-every-service/cloudflare-down-3h.md step 4):
        // the same immutable, hash-named object from each mirror in
        // CMUX_TUI_PAYLOAD_MIRRORS, in order. Unset (the default), nothing
        // changes. The pin below still checks whatever a mirror served.
        if !errors.is_empty() {
            let mirrors =
                mirror_urls(&payload.url, std::env::var(PAYLOAD_MIRRORS_ENV).ok().as_deref());
            let last = mirrors.len().saturating_sub(1);
            for (index, url) in mirrors.into_iter().enumerate() {
                let mirrored = PublishedPayload { url: url.clone(), ..payload.clone() };
                match run_curl(&mirrored, &partial, None, index < last).await {
                    Ok(()) => {
                        errors.clear();
                        break;
                    }
                    Err(error) => errors.push(format!("from mirror {url}: {error}")),
                }
            }
        }
        if !errors.is_empty() {
            return Err(errors.join("; ").chars().take(800).collect());
        }
        if let Some(size) = payload.size {
            let length = std::fs::metadata(&partial).map_err(|error| error.to_string())?.len();
            if length != size {
                let _ = std::fs::remove_file(&partial);
                return Err(format!(
                    "the downloaded file is {length} bytes, not the {size} its release file signs"
                ));
            }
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

/// Largest build a `.zst` sibling may decode to when the pin gives no size: a bound on what a bad
/// sibling can write before it is refused. The biggest Linux build is about 70 MB.
const ZST_DECODED_LIMIT: u64 = 2 << 30;
/// The largest window a sibling may use (`zstd --long`; the publisher writes 2^27).
const ZST_WINDOW_LOG_MAX: u32 = 31;

/// Fetches `<url>.zst` through the first of `attempts` that serves it and decodes it into `partial`.
/// True, leaving `partial`, only when it holds the build the pin names (its signed size and SHA-256); any
/// miss (no sibling, a failed transfer, a bad frame, other bytes) leaves nothing, so the caller
/// downloads the raw object as before.
async fn fetch_zst_sibling(
    payload: &PublishedPayload,
    directory: &Path,
    file_name: &str,
    partial: &Path,
    attempts: &[Option<&crate::ssh_payload_proxy::ProxyRoute>],
) -> bool {
    let compressed = directory.join(format!("{file_name}.zst.partial"));
    let sibling = PublishedPayload { url: format!("{}.zst", payload.url), ..payload.clone() };
    let mut fetched = false;
    for route in attempts {
        let _ = std::fs::remove_file(&compressed);
        if run_curl(&sibling, &compressed, *route, true).await.is_ok() {
            fetched = true;
            break;
        }
    }
    if fetched {
        let (source, target) = (compressed.clone(), partial.to_path_buf());
        let limit = payload.size.unwrap_or(ZST_DECODED_LIMIT);
        let decoded = tokio::task::spawn_blocking(move || decode_zst(&source, &target, limit))
            .await
            .map_err(|error| std::io::Error::other(error.to_string()))
            .and_then(|result| result);
        let matches = match decoded {
            Ok((length, digest)) => {
                payload.size.is_none_or(|size| size == length) && digest == payload.sha256
            }
            Err(_) => false,
        };
        if !matches {
            let _ = std::fs::remove_file(partial);
        }
        fetched = matches;
    }
    let _ = std::fs::remove_file(&compressed);
    fetched
}

/// Stream-decodes the zstd file `source` into `target`, refusing more than `limit` bytes, and
/// returns the decoded length and SHA-256.
fn decode_zst(source: &Path, target: &Path, limit: u64) -> std::io::Result<(u64, String)> {
    use std::io::Write as _;
    let mut decoder = zstd::stream::read::Decoder::new(std::fs::File::open(source)?)?;
    decoder.window_log_max(ZST_WINDOW_LOG_MAX)?;
    let mut output = std::io::BufWriter::new(std::fs::File::create(target)?);
    let mut digest = Sha256::new();
    let mut buffer = vec![0_u8; 1 << 20];
    let mut length = 0_u64;
    loop {
        let count = decoder.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        let chunk = buffer.get(..count).ok_or_else(|| std::io::Error::other("short read"))?;
        length += count as u64;
        if length > limit {
            return Err(std::io::Error::other("the sibling decodes past the build's size"));
        }
        digest.update(chunk);
        output.write_all(chunk)?;
    }
    output.flush()?;
    output.into_inner().map_err(|error| error.into_error())?.sync_all()?;
    Ok((length, format!("{:x}", digest.finalize())))
}

/// Comma-separated https base URLs that mirror [`PUBLISHED_BASE_URL`]
/// object for object (a second bucket off Cloudflare). Empty or unset: off.
const PAYLOAD_MIRRORS_ENV: &str = "CMUX_TUI_PAYLOAD_MIRRORS";

/// `url` under each mirror base in `mirrors`, when `url` is under
/// [`PUBLISHED_BASE_URL`]. Only https mirrors count: the download's own
/// protocol pin would refuse anything else on a redirect anyway.
fn mirror_urls(url: &str, mirrors: Option<&str>) -> Vec<String> {
    let Some(rest) = url.strip_prefix(PUBLISHED_BASE_URL) else { return Vec::new() };
    if !rest.starts_with('/') {
        return Vec::new();
    }
    mirrors
        .unwrap_or_default()
        .split(',')
        .map(|base| base.trim().trim_end_matches('/'))
        .filter(|base| base.starts_with("https://") && base.len() > "https://".len())
        .map(|base| format!("{base}{rest}"))
        .filter(|mirrored| mirrored != url)
        .collect()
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
    // 416: the partial file is longer than the build. Exit 33: the server, or
    // a proxy in the way, does not resume ranges. Either way the partial can
    // never be resumed, so the next connect starts over.
    if stderr.contains("416") || output.status.code() == Some(33) {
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

/// The download cache's lock for one build, waiting while another process fetches it.
fn lock_download(lock_path: &Path) -> std::io::Result<DownloadLock> {
    std::fs::create_dir_all(lock_path.parent().unwrap_or(Path::new(".")))?;
    let lock = std::fs::File::options().create(true).truncate(false).write(true).open(lock_path)?;
    lock.lock()?;
    Ok(DownloadLock(lock))
}

/// [`lock_download`]'s lock, held until dropped. The drop unlocks before the
/// file closes: a child another thread started meanwhile keeps a copy of the
/// open file until it execs or exits, and a close alone would leave the lock
/// held in that copy.
struct DownloadLock(std::fs::File);

impl Drop for DownloadLock {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

#[cfg(unix)]
impl std::os::fd::AsFd for DownloadLock {
    fn as_fd(&self) -> std::os::fd::BorrowedFd<'_> {
        std::os::fd::AsFd::as_fd(&self.0)
    }
}

#[cfg(all(test, unix))]
#[path = "ssh_artifacts_lock_tests.rs"]
mod lock_tests;

#[cfg(test)]
#[path = "ssh_artifacts_published_release_tests.rs"]
mod published_release_tests;

#[cfg(all(test, unix))]
#[path = "ssh_artifacts_zst_tests.rs"]
mod zst_tests;
