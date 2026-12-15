//! Durable, session-scoped local artifact store for `acpmux`.
//!
//! Agents frequently generate reports, diagrams, HTML/React prototypes, images, and PDFs in
//! scratch folders like `/tmp`, where they are lost on reboot or buried in transcript scrollback.
//! This module persists artifacts under `<acpmux-home>/artifacts/`:
//!
//! - `blobs/<sha256>`: content-addressed immutable payload and bundled-asset bytes.
//! - `items/<id>/meta.json`: atomically written JSON manifest holding full metadata and versioned
//!   revisions (`v1`, `v2`, ...).
//!
//! All store filesystem operations route through [`crate::home_fs`] so writes under a daemon-held
//! home stay anchored to the locked directory descriptor, while CLI and test paths outside the
//! held home work directly.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::io::Read as _;
use std::path::{Component, Path, PathBuf};
use std::sync::Mutex;

use anyhow::{Context, Result, anyhow, bail};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::home_fs;
use crate::no_panic::LockExt;

/// Maximum single artifact payload size (32 MiB).
pub const MAX_ARTIFACT_BYTES: usize = 32 * 1024 * 1024;
/// Maximum single bundled asset size (16 MiB).
pub const MAX_ASSET_BYTES: usize = 16 * 1024 * 1024;
/// Maximum total bundled assets per revision.
pub const MAX_BUNDLED_ASSETS: usize = 64;
/// Maximum combined bundled asset bytes per revision (64 MiB).
pub const MAX_TOTAL_ASSET_BYTES: usize = 64 * 1024 * 1024;
/// Maximum artifact ID length.
pub const MAX_ID_LEN: usize = 64;
/// Maximum artifact title length in characters.
pub const MAX_TITLE_CHARS: usize = 512;

/// First-class artifact kinds rendered by cmux.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ArtifactKind {
    Markdown,
    Html,
    React,
    Svg,
    Mermaid,
    Image,
    Pdf,
    Code,
    Json,
}

impl ArtifactKind {
    /// Parse a kind name (case-insensitive, with common aliases).
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "markdown" | "md" => Some(Self::Markdown),
            "html" | "htm" => Some(Self::Html),
            "react" | "jsx" | "tsx" => Some(Self::React),
            "svg" => Some(Self::Svg),
            "mermaid" | "mmd" => Some(Self::Mermaid),
            "image" | "img" | "png" | "jpg" | "jpeg" | "webp" | "gif" => Some(Self::Image),
            "pdf" => Some(Self::Pdf),
            "code" | "text" | "txt" => Some(Self::Code),
            "json" => Some(Self::Json),
            _ => None,
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Markdown => "markdown",
            Self::Html => "html",
            Self::React => "react",
            Self::Svg => "svg",
            Self::Mermaid => "mermaid",
            Self::Image => "image",
            Self::Pdf => "pdf",
            Self::Code => "code",
            Self::Json => "json",
        }
    }

    /// Infer an artifact kind from a file path extension.
    pub fn from_path(path: &Path) -> Self {
        let ext = path
            .extension()
            .and_then(|e| e.to_str())
            .map(|s| s.to_ascii_lowercase())
            .unwrap_or_default();
        match ext.as_str() {
            "md" | "markdown" | "mdx" => Self::Markdown,
            "html" | "htm" => Self::Html,
            "jsx" | "tsx" => Self::React,
            "svg" => Self::Svg,
            "mmd" | "mermaid" => Self::Mermaid,
            "png" | "jpg" | "jpeg" | "webp" | "gif" | "avif" => Self::Image,
            "pdf" => Self::Pdf,
            "json" | "jsonl" => Self::Json,
            _ => Self::Code,
        }
    }

    pub const fn default_mime(self) -> &'static str {
        match self {
            Self::Markdown => "text/markdown; charset=utf-8",
            Self::Html => "text/html; charset=utf-8",
            Self::React => "text/tsx; charset=utf-8",
            Self::Svg => "image/svg+xml",
            Self::Mermaid => "text/vnd.mermaid; charset=utf-8",
            Self::Image => "image/png",
            Self::Pdf => "application/pdf",
            Self::Code => "text/plain; charset=utf-8",
            Self::Json => "application/json; charset=utf-8",
        }
    }

    pub const fn default_extension(self) -> &'static str {
        match self {
            Self::Markdown => "md",
            Self::Html => "html",
            Self::React => "tsx",
            Self::Svg => "svg",
            Self::Mermaid => "mmd",
            Self::Image => "png",
            Self::Pdf => "pdf",
            Self::Code => "txt",
            Self::Json => "json",
        }
    }

    pub const fn is_text(self) -> bool {
        !matches!(self, Self::Image | Self::Pdf)
    }
}

/// Infer a MIME type from a file extension, falling back to `kind.default_mime()`.
pub fn mime_from_path(path: Option<&Path>, kind: ArtifactKind) -> String {
    if let Some(ext) = path.and_then(|p| p.extension()).and_then(|e| e.to_str()) {
        let lower = ext.to_ascii_lowercase();
        let inferred = match lower.as_str() {
            "png" => Some("image/png"),
            "jpg" | "jpeg" => Some("image/jpeg"),
            "webp" => Some("image/webp"),
            "gif" => Some("image/gif"),
            "avif" => Some("image/avif"),
            "svg" => Some("image/svg+xml"),
            "pdf" => Some("application/pdf"),
            "html" | "htm" => Some("text/html; charset=utf-8"),
            "md" | "markdown" => Some("text/markdown; charset=utf-8"),
            "json" => Some("application/json; charset=utf-8"),
            "css" => Some("text/css; charset=utf-8"),
            "js" | "mjs" => Some("text/javascript; charset=utf-8"),
            "ts" => Some("text/typescript; charset=utf-8"),
            "tsx" => Some("text/tsx; charset=utf-8"),
            "jsx" => Some("text/jsx; charset=utf-8"),
            "mmd" | "mermaid" => Some("text/vnd.mermaid; charset=utf-8"),
            _ => None,
        };
        if let Some(mime) = inferred {
            return mime.to_owned();
        }
    }
    kind.default_mime().to_owned()
}

/// A local asset (e.g. an image referenced by Markdown or HTML) copied into the store so deleting
/// the original source directory (such as `/tmp`) never breaks the artifact.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BundledAsset {
    /// Safe relative path inside the artifact bundle (e.g. `assets/chart.png`).
    pub relative_path: String,
    pub mime_type: String,
    pub sha256: String,
    pub size_bytes: u64,
}

/// One immutable revision of an artifact (`v1`, `v2`, ...).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArtifactRevision {
    pub version: u32,
    pub sha256: String,
    pub size_bytes: u64,
    pub mime_type: String,
    pub created_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub assets: Vec<BundledAsset>,
}

/// Persistent artifact manifest stored in `items/<id>/meta.json`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArtifactRecord {
    pub id: String,
    pub session_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workspace_id: Option<String>,
    pub title: String,
    pub kind: ArtifactKind,
    pub mime_type: String,
    pub version: u32,
    pub sha256: String,
    pub size_bytes: u64,
    pub created_at: String,
    pub updated_at: String,
    pub pinned: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_path: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub assets: Vec<BundledAsset>,
    #[serde(default)]
    pub revisions: Vec<ArtifactRevision>,
}

/// Resolved artifact payload returned by [`ArtifactStore::get`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ArtifactContent {
    pub record: ArtifactRecord,
    pub version: u32,
    pub sha256: String,
    pub mime_type: String,
    pub bytes: Vec<u8>,
    pub text: Option<String>,
    pub assets: Vec<BundledAsset>,
    pub storage_path: Option<PathBuf>,
}

/// Result of exporting an artifact to disk.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportResult {
    pub id: String,
    pub version: u32,
    pub output_path: String,
    pub size_bytes: u64,
    pub bundled_assets: Vec<String>,
}

/// Input for [`ArtifactStore::create`].
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CreateArtifactInput {
    pub id: Option<String>,
    pub session_id: String,
    pub workspace_id: Option<String>,
    pub title: Option<String>,
    pub kind: Option<ArtifactKind>,
    pub mime_type: Option<String>,
    pub pinned: bool,
    pub source_path: Option<PathBuf>,
    pub content: Option<Vec<u8>>,
    pub note: Option<String>,
}

/// Input for [`ArtifactStore::update`].
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct UpdateArtifactInput {
    pub id: String,
    pub title: Option<String>,
    pub kind: Option<ArtifactKind>,
    pub mime_type: Option<String>,
    pub pinned: Option<bool>,
    pub source_path: Option<PathBuf>,
    pub content: Option<Vec<u8>>,
    pub note: Option<String>,
}

/// Filter criteria for [`ArtifactStore::list`].
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ListArtifactsFilter {
    pub session_id: Option<String>,
    pub workspace_id: Option<String>,
    pub kind: Option<ArtifactKind>,
    pub pinned: Option<bool>,
    pub query: Option<String>,
    pub limit: Option<usize>,
}

/// Validate an artifact ID against path traversal and control characters.
pub fn validate_artifact_id(id: &str) -> Result<()> {
    if id.is_empty() || id.len() > MAX_ID_LEN {
        bail!("artifact id must be 1..={MAX_ID_LEN} characters");
    }
    if id.starts_with('.') || id.contains("..") {
        bail!("artifact id must not start with `.` or contain `..`");
    }
    if !id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')) {
        bail!("artifact id may contain only ASCII letters, digits, `-`, and `_`");
    }
    Ok(())
}

/// Validate a relative asset path inside an artifact bundle (no absolute paths, `..`, or NUL).
pub fn validate_relative_path(path: &str) -> Result<PathBuf> {
    if path.is_empty() || path.contains('\0') || path.contains('\\') {
        bail!("invalid relative asset path");
    }
    let candidate = Path::new(path);
    if candidate.is_absolute() {
        bail!("asset path must be relative");
    }
    let mut clean = PathBuf::new();
    for component in candidate.components() {
        match component {
            Component::Normal(part) => clean.push(part),
            _ => bail!("asset path contains disallowed traversal segment"),
        }
    }
    if clean.as_os_str().is_empty() {
        bail!("empty asset path");
    }
    Ok(clean)
}

/// Validate a SHA-256 hex digest before using it as a blob filename.
fn validate_sha256(digest: &str) -> Result<()> {
    if digest.len() != 64 || !digest.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
        bail!("invalid sha256 digest");
    }
    Ok(())
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn generate_id() -> String {
    let raw = uuid::Uuid::now_v7().simple().to_string();
    format!("art_{}", &raw[..16])
}

fn sanitize_title(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("artifact title must not be empty");
    }
    if trimmed.chars().count() > MAX_TITLE_CHARS {
        bail!("artifact title exceeds {MAX_TITLE_CHARS} characters");
    }
    Ok(trimmed.to_owned())
}

fn default_title(source_path: Option<&Path>, kind: ArtifactKind) -> String {
    if let Some(name) = source_path.and_then(|p| p.file_name()).and_then(|s| s.to_str()) {
        let trimmed = name.trim();
        if !trimmed.is_empty() {
            return trimmed.to_owned();
        }
    }
    format!("Untitled {} artifact", kind.as_str())
}

fn sanitize_asset_filename(path: &Path, used: &mut HashSet<String>) -> String {
    let base = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("asset")
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') { c } else { '_' })
        .collect::<String>();
    let base = base.trim_start_matches('.');
    let base = if base.is_empty() { "asset".to_owned() } else { base.to_owned() };
    let mut candidate = format!("assets/{base}");
    if used.insert(candidate.clone()) {
        return candidate;
    }
    let stem = Path::new(&base).file_stem().and_then(|s| s.to_str()).unwrap_or("asset");
    let ext = Path::new(&base).extension().and_then(|s| s.to_str());
    for n in 2..=10_000 {
        candidate = match ext {
            Some(ext) if !ext.is_empty() => format!("assets/{stem}-{n}.{ext}"),
            _ => format!("assets/{stem}-{n}"),
        };
        if used.insert(candidate.clone()) {
            return candidate;
        }
    }
    format!("assets/{stem}-{}", uuid::Uuid::now_v7().simple())
}

/// Extract local asset reference targets from Markdown (`![alt](target)`) and HTML
/// (`src="target"` / `href="target"`).
fn extract_local_refs(kind: ArtifactKind, text: &str) -> Vec<String> {
    let mut refs = Vec::new();
    let mut seen = HashSet::new();
    let mut push = |raw: &str| {
        let trimmed = raw.trim().trim_matches(|c| matches!(c, '<' | '>' | '"' | '\''));
        let target = trimmed.split_whitespace().next().unwrap_or("");
        if target.is_empty()
            || target.starts_with('#')
            || target.starts_with("http://")
            || target.starts_with("https://")
            || target.starts_with("data:")
            || target.starts_with("blob:")
            || target.starts_with("mailto:")
            || target.starts_with("javascript:")
            || target.starts_with("//")
        {
            return;
        }
        if seen.insert(target.to_owned()) {
            refs.push(target.to_owned());
        }
    };

    if kind == ArtifactKind::Markdown {
        let bytes = text.as_bytes();
        let mut i = 0;
        while i + 1 < bytes.len() {
            if bytes[i] == b'!' && bytes[i + 1] == b'[' {
                if let Some(close_bracket) = text[i + 2..].find("](") {
                    let target_start = i + 2 + close_bracket + 2;
                    if let Some(close_paren) = text[target_start..].find(')') {
                        push(&text[target_start..target_start + close_paren]);
                        i = target_start + close_paren + 1;
                        continue;
                    }
                }
            }
            i += 1;
        }
    }

    if matches!(kind, ArtifactKind::Html | ArtifactKind::Markdown | ArtifactKind::React) {
        for attr in ["src=\"", "src='", "href=\"", "href='"] {
            let quote = attr.as_bytes()[attr.len() - 1] as char;
            let mut offset = 0;
            while let Some(pos) = text[offset..].find(attr) {
                let start = offset + pos + attr.len();
                if let Some(end) = text[start..].find(quote) {
                    let candidate = &text[start..start + end];
                    let is_src = attr.starts_with("src=");
                    let lower = candidate.to_ascii_lowercase();
                    let is_asset_href = lower.ends_with(".css")
                        || lower.ends_with(".png")
                        || lower.ends_with(".jpg")
                        || lower.ends_with(".jpeg")
                        || lower.ends_with(".webp")
                        || lower.ends_with(".gif")
                        || lower.ends_with(".svg");
                    if is_src || is_asset_href {
                        push(candidate);
                    }
                    offset = start + end + 1;
                } else {
                    break;
                }
            }
        }
    }

    refs
}

/// Read a local source file (such as `/tmp/report.md`), rejecting non-regular files and enforcing
/// `max_bytes`.
fn read_source_file(path: &Path, max_bytes: usize) -> Result<Vec<u8>> {
    let meta = std::fs::metadata(path)
        .with_context(|| format!("read artifact source {}", path.display()))?;
    if !meta.is_file() {
        bail!("artifact source {} is not a regular file", path.display());
    }
    if meta.len() as usize > max_bytes {
        bail!("artifact source {} exceeds limit of {max_bytes} bytes", path.display());
    }
    let mut file = std::fs::File::open(path)
        .with_context(|| format!("open artifact source {}", path.display()))?;
    let mut bytes = Vec::with_capacity(meta.len() as usize);
    file.by_ref().take((max_bytes + 1) as u64).read_to_end(&mut bytes)?;
    if bytes.len() > max_bytes {
        bail!("artifact source {} exceeds limit of {max_bytes} bytes", path.display());
    }
    Ok(bytes)
}

/// Resolve and bundle local assets referenced from `content` relative to `source_path`.
/// Returns `(possibly_rewritten_content, Vec<(BundledAsset, bytes)>)`.
fn bundle_referenced_assets(
    kind: ArtifactKind,
    source_path: &Path,
    content: Vec<u8>,
) -> (Vec<u8>, Vec<(BundledAsset, Vec<u8>)>) {
    if !matches!(kind, ArtifactKind::Markdown | ArtifactKind::Html | ArtifactKind::React) {
        return (content, Vec::new());
    }
    let Ok(mut text) = String::from_utf8(content.clone()) else {
        return (content, Vec::new());
    };
    let refs = extract_local_refs(kind, &text);
    if refs.is_empty() {
        return (content, Vec::new());
    }
    let base_dir = source_path.parent().unwrap_or_else(|| Path::new("."));
    let mut used_names = HashSet::new();
    let mut bundled = Vec::new();
    let mut total_bytes = 0usize;

    for raw_ref in refs {
        if bundled.len() >= MAX_BUNDLED_ASSETS {
            break;
        }
        let ref_path = Path::new(&raw_ref);
        let resolved =
            if ref_path.is_absolute() { ref_path.to_path_buf() } else { base_dir.join(ref_path) };
        let Ok(bytes) = read_source_file(&resolved, MAX_ASSET_BYTES) else {
            continue;
        };
        if total_bytes.saturating_add(bytes.len()) > MAX_TOTAL_ASSET_BYTES {
            continue;
        }
        total_bytes += bytes.len();
        let rel = sanitize_asset_filename(&resolved, &mut used_names);
        let asset_kind = ArtifactKind::from_path(&resolved);
        let mime = mime_from_path(Some(&resolved), asset_kind);
        let sha = sha256_hex(&bytes);
        let size = bytes.len() as u64;
        text = text.replace(&raw_ref, &format!("./{rel}"));
        bundled.push((
            BundledAsset { relative_path: rel, mime_type: mime, sha256: sha, size_bytes: size },
            bytes,
        ));
    }

    if bundled.is_empty() { (content, bundled) } else { (text.into_bytes(), bundled) }
}

#[derive(Default)]
struct MemoryBackend {
    records: BTreeMap<String, ArtifactRecord>,
    blobs: HashMap<String, Vec<u8>>,
}

enum Backend {
    Local { root: PathBuf, lock: Mutex<()> },
    Memory(Mutex<MemoryBackend>),
}

/// Persistent (or in-memory) store of versioned, session-scoped artifacts.
pub struct ArtifactStore {
    backend: Backend,
}

impl ArtifactStore {
    /// Open or initialize a persistent artifact store rooted at `root`.
    pub fn open(root: impl AsRef<Path>) -> Result<Self> {
        let root = root.as_ref().to_path_buf();
        home_fs::create_dir_all(&root, 0o700)
            .with_context(|| format!("create artifact store root {}", root.display()))?;
        home_fs::create_dir_all(root.join("blobs"), 0o700)?;
        home_fs::create_dir_all(root.join("items"), 0o700)?;
        Ok(Self { backend: Backend::Local { root, lock: Mutex::new(()) } })
    }

    /// Create an in-memory artifact store (for tests or memory-only daemon mode).
    pub fn memory() -> Self {
        Self { backend: Backend::Memory(Mutex::new(MemoryBackend::default())) }
    }

    /// Root directory for persistent stores, or `None` for in-memory stores.
    pub fn root(&self) -> Option<&Path> {
        match &self.backend {
            Backend::Local { root, .. } => Some(root.as_path()),
            Backend::Memory(_) => None,
        }
    }

    /// Create a new versioned artifact (`v1`).
    pub fn create(&self, input: CreateArtifactInput) -> Result<ArtifactRecord> {
        let session_id = input.session_id.trim();
        if session_id.is_empty() {
            bail!("session_id is required");
        }
        let id = match input.id {
            Some(custom) => {
                validate_artifact_id(&custom)?;
                custom
            }
            None => generate_id(),
        };

        let kind = input
            .kind
            .or_else(|| input.source_path.as_deref().map(ArtifactKind::from_path))
            .unwrap_or(ArtifactKind::Markdown);

        let raw_bytes = match (input.content, input.source_path.as_deref()) {
            (Some(bytes), _) => {
                if bytes.len() > MAX_ARTIFACT_BYTES {
                    bail!("artifact content exceeds limit of {MAX_ARTIFACT_BYTES} bytes");
                }
                bytes
            }
            (None, Some(path)) => read_source_file(path, MAX_ARTIFACT_BYTES)?,
            (None, None) => bail!("either content or source_path is required"),
        };

        let (bytes, bundled_assets) = match input.source_path.as_deref() {
            Some(src) => bundle_referenced_assets(kind, src, raw_bytes),
            None => (raw_bytes, Vec::new()),
        };

        let title = match input.title {
            Some(t) => sanitize_title(&t)?,
            None => default_title(input.source_path.as_deref(), kind),
        };
        let mime_type = input
            .mime_type
            .map(|m| m.trim().to_owned())
            .filter(|m| !m.is_empty())
            .unwrap_or_else(|| mime_from_path(input.source_path.as_deref(), kind));

        let sha256 = sha256_hex(&bytes);
        let size_bytes = bytes.len() as u64;
        let now = Utc::now().to_rfc3339();
        let asset_records: Vec<BundledAsset> =
            bundled_assets.iter().map(|(meta, _)| meta.clone()).collect();
        let rev = ArtifactRevision {
            version: 1,
            sha256: sha256.clone(),
            size_bytes,
            mime_type: mime_type.clone(),
            created_at: now.clone(),
            note: input.note,
            assets: asset_records.clone(),
        };
        let record = ArtifactRecord {
            id: id.clone(),
            session_id: session_id.to_owned(),
            workspace_id: input.workspace_id.filter(|w| !w.trim().is_empty()),
            title,
            kind,
            mime_type,
            version: 1,
            sha256: sha256.clone(),
            size_bytes,
            created_at: now.clone(),
            updated_at: now,
            pinned: input.pinned,
            source_path: input.source_path.map(|p| p.display().to_string()),
            assets: asset_records,
            revisions: vec![rev],
        };

        match &self.backend {
            Backend::Memory(mem) => {
                let mut guard = mem.lock_or_recover();
                if guard.records.contains_key(&id) {
                    bail!("artifact `{id}` already exists");
                }
                guard.blobs.insert(sha256, bytes);
                for (asset, asset_bytes) in bundled_assets {
                    guard.blobs.insert(asset.sha256, asset_bytes);
                }
                guard.records.insert(id, record.clone());
                Ok(record)
            }
            Backend::Local { root, lock } => {
                let _guard = lock.lock_or_recover();
                let meta_path = item_meta_path(root, &id);
                if home_fs::exists_nofollow(&meta_path) {
                    bail!("artifact `{id}` already exists");
                }
                write_blob_local(root, &sha256, &bytes)?;
                for (asset, asset_bytes) in &bundled_assets {
                    write_blob_local(root, &asset.sha256, asset_bytes)?;
                }
                write_record_local(root, &record)?;
                Ok(record)
            }
        }
    }

    /// Update an existing artifact's metadata and/or create a new immutable revision (`v2`, `v3`, ...).
    pub fn update(&self, input: UpdateArtifactInput) -> Result<ArtifactRecord> {
        validate_artifact_id(&input.id)?;

        match &self.backend {
            Backend::Memory(mem) => {
                let mut guard = mem.lock_or_recover();
                let mut record = guard
                    .records
                    .get(&input.id)
                    .cloned()
                    .ok_or_else(|| anyhow!("artifact `{}` not found", input.id))?;
                let new_blobs = apply_update(&mut record, input)?;
                for (sha, bytes) in new_blobs {
                    guard.blobs.insert(sha, bytes);
                }
                guard.records.insert(record.id.clone(), record.clone());
                Ok(record)
            }
            Backend::Local { root, lock } => {
                let _guard = lock.lock_or_recover();
                let mut record = read_record_local(root, &input.id)?
                    .ok_or_else(|| anyhow!("artifact `{}` not found", input.id))?;
                let new_blobs = apply_update(&mut record, input)?;
                for (sha, bytes) in &new_blobs {
                    write_blob_local(root, sha, bytes)?;
                }
                write_record_local(root, &record)?;
                Ok(record)
            }
        }
    }

    /// List artifacts matching `filter`, ordered newest-updated first (pinned items first when
    /// timestamps tie).
    pub fn list(&self, filter: &ListArtifactsFilter) -> Result<Vec<ArtifactRecord>> {
        let mut records = match &self.backend {
            Backend::Memory(mem) => {
                mem.lock_or_recover().records.values().cloned().collect::<Vec<_>>()
            }
            Backend::Local { root, lock } => {
                let _guard = lock.lock_or_recover();
                list_records_local(root)?
            }
        };

        let query = filter.query.as_deref().map(|q| q.trim().to_ascii_lowercase());
        records.retain(|r| {
            if let Some(ref sid) = filter.session_id
                && r.session_id != *sid
            {
                return false;
            }
            if let Some(ref wid) = filter.workspace_id
                && r.workspace_id.as_deref() != Some(wid.as_str())
            {
                return false;
            }
            if let Some(kind) = filter.kind
                && r.kind != kind
            {
                return false;
            }
            if let Some(pinned) = filter.pinned
                && r.pinned != pinned
            {
                return false;
            }
            if let Some(ref q) = query
                && !q.is_empty()
            {
                let in_title = r.title.to_ascii_lowercase().contains(q);
                let in_id = r.id.to_ascii_lowercase().contains(q);
                let in_kind = r.kind.as_str().contains(q);
                let in_source =
                    r.source_path.as_deref().is_some_and(|s| s.to_ascii_lowercase().contains(q));
                if !(in_title || in_id || in_kind || in_source) {
                    return false;
                }
            }
            true
        });

        records.sort_by(|a, b| {
            b.updated_at
                .cmp(&a.updated_at)
                .then_with(|| b.pinned.cmp(&a.pinned))
                .then_with(|| a.id.cmp(&b.id))
        });

        if let Some(limit) = filter.limit {
            records.truncate(limit);
        }
        Ok(records)
    }

    /// Fetch an artifact's metadata and payload bytes (latest version, or a specific `version`).
    pub fn get(&self, id: &str, version: Option<u32>) -> Result<ArtifactContent> {
        validate_artifact_id(id)?;
        let (record, target_ver, sha, mime, assets, bytes, storage_path) = match &self.backend {
            Backend::Memory(mem) => {
                let guard = mem.lock_or_recover();
                let record = guard
                    .records
                    .get(id)
                    .cloned()
                    .ok_or_else(|| anyhow!("artifact `{id}` not found"))?;
                let (ver, sha, mime, assets) = resolve_revision(&record, version)?;
                let bytes = guard
                    .blobs
                    .get(&sha)
                    .cloned()
                    .ok_or_else(|| anyhow!("blob `{sha}` missing for artifact `{id}`"))?;
                (record, ver, sha, mime, assets, bytes, None)
            }
            Backend::Local { root, lock } => {
                let _guard = lock.lock_or_recover();
                let record = read_record_local(root, id)?
                    .ok_or_else(|| anyhow!("artifact `{id}` not found"))?;
                let (ver, sha, mime, assets) = resolve_revision(&record, version)?;
                let blob_path = blob_path(root, &sha);
                let bytes = read_blob_local(root, &sha)?;
                (record, ver, sha, mime, assets, bytes, Some(blob_path))
            }
        };

        let text = if record.kind.is_text() { String::from_utf8(bytes.clone()).ok() } else { None };
        Ok(ArtifactContent {
            record,
            version: target_ver,
            sha256: sha,
            mime_type: mime,
            bytes,
            text,
            assets,
            storage_path,
        })
    }

    /// Delete an artifact record from the store. Returns `true` if it existed.
    pub fn delete(&self, id: &str) -> Result<bool> {
        validate_artifact_id(id)?;
        match &self.backend {
            Backend::Memory(mem) => Ok(mem.lock_or_recover().records.remove(id).is_some()),
            Backend::Local { root, lock } => {
                let _guard = lock.lock_or_recover();
                let dir = item_dir(root, id);
                if !home_fs::exists_nofollow(&dir) {
                    return Ok(false);
                }
                home_fs::remove_dir_all(&dir).with_context(|| format!("remove artifact `{id}`"))?;
                Ok(true)
            }
        }
    }

    /// Export an artifact (and any bundled local assets) to `dest`.
    ///
    /// If `dest` is an existing directory, writes `<id>-v<version>.<ext>` inside it.
    /// Rejects paths containing `..` segments or symlinked targets so export cannot escape.
    pub fn export(
        &self,
        id: &str,
        dest: impl AsRef<Path>,
        version: Option<u32>,
    ) -> Result<ExportResult> {
        validate_artifact_id(id)?;
        let dest = dest.as_ref();
        validate_export_dest(dest)?;

        let content = self.get(id, version)?;
        let output_file = if dest.is_dir() {
            dest.join(format!(
                "{}-v{}.{}",
                content.record.id,
                content.version,
                content.record.kind.default_extension()
            ))
        } else {
            dest.to_path_buf()
        };

        if let Some(parent) = output_file.parent()
            && !parent.as_os_str().is_empty()
        {
            home_fs::create_dir_all(parent, 0o700)
                .with_context(|| format!("create export parent {}", parent.display()))?;
        }
        refuse_symlink_file(&output_file)?;
        home_fs::write_durable(&output_file, &content.bytes)
            .with_context(|| format!("write exported artifact {}", output_file.display()))?;

        let export_dir = output_file.parent().unwrap_or_else(|| Path::new("."));
        let mut exported_assets = Vec::new();
        for asset in &content.assets {
            let rel = validate_relative_path(&asset.relative_path)?;
            let asset_bytes = self.read_blob_bytes(&asset.sha256)?;
            let target = export_dir.join(&rel);
            if let Some(parent) = target.parent() {
                home_fs::create_dir_all(parent, 0o700)?;
            }
            refuse_symlink_file(&target)?;
            home_fs::write_durable(&target, &asset_bytes)
                .with_context(|| format!("write bundled asset {}", target.display()))?;
            exported_assets.push(target.display().to_string());
        }

        Ok(ExportResult {
            id: content.record.id,
            version: content.version,
            output_path: output_file.display().to_string(),
            size_bytes: content.bytes.len() as u64,
            bundled_assets: exported_assets,
        })
    }

    fn read_blob_bytes(&self, sha: &str) -> Result<Vec<u8>> {
        validate_sha256(sha)?;
        match &self.backend {
            Backend::Memory(mem) => mem
                .lock_or_recover()
                .blobs
                .get(sha)
                .cloned()
                .ok_or_else(|| anyhow!("blob `{sha}` not found")),
            Backend::Local { root, .. } => read_blob_local(root, sha),
        }
    }
}

fn apply_update(
    record: &mut ArtifactRecord,
    input: UpdateArtifactInput,
) -> Result<Vec<(String, Vec<u8>)>> {
    let mut new_blobs = Vec::new();
    let now = Utc::now().to_rfc3339();

    if let Some(title) = input.title {
        record.title = sanitize_title(&title)?;
    }
    if let Some(kind) = input.kind {
        record.kind = kind;
    }
    if let Some(pinned) = input.pinned {
        record.pinned = pinned;
    }
    if let Some(ref mime) = input.mime_type {
        let trimmed = mime.trim();
        if !trimmed.is_empty() {
            record.mime_type = trimmed.to_owned();
        }
    }

    let payload = match (input.content, input.source_path.as_deref()) {
        (Some(bytes), _) => {
            if bytes.len() > MAX_ARTIFACT_BYTES {
                bail!("artifact content exceeds limit of {MAX_ARTIFACT_BYTES} bytes");
            }
            Some(bytes)
        }
        (None, Some(path)) => Some(read_source_file(path, MAX_ARTIFACT_BYTES)?),
        (None, None) => None,
    };

    if let Some(raw_bytes) = payload {
        let (bytes, bundled) = match input.source_path.as_deref() {
            Some(src) => bundle_referenced_assets(record.kind, src, raw_bytes),
            None => (raw_bytes, Vec::new()),
        };
        if let Some(ref src) = input.source_path {
            record.source_path = Some(src.display().to_string());
        }
        let next_version =
            record.version.checked_add(1).ok_or_else(|| anyhow!("version overflow"))?;
        let sha256 = sha256_hex(&bytes);
        let size_bytes = bytes.len() as u64;
        let asset_records: Vec<BundledAsset> =
            bundled.iter().map(|(meta, _)| meta.clone()).collect();
        let rev = ArtifactRevision {
            version: next_version,
            sha256: sha256.clone(),
            size_bytes,
            mime_type: record.mime_type.clone(),
            created_at: now.clone(),
            note: input.note,
            assets: asset_records.clone(),
        };
        record.version = next_version;
        record.sha256 = sha256.clone();
        record.size_bytes = size_bytes;
        record.assets = asset_records;
        record.revisions.push(rev);

        new_blobs.push((sha256, bytes));
        for (asset, asset_bytes) in bundled {
            new_blobs.push((asset.sha256, asset_bytes));
        }
    }

    record.updated_at = now;
    Ok(new_blobs)
}

fn resolve_revision(
    record: &ArtifactRecord,
    version: Option<u32>,
) -> Result<(u32, String, String, Vec<BundledAsset>)> {
    let target = version.unwrap_or(record.version);
    if let Some(rev) = record.revisions.iter().find(|r| r.version == target) {
        return Ok((rev.version, rev.sha256.clone(), rev.mime_type.clone(), rev.assets.clone()));
    }
    if target == record.version {
        return Ok((
            record.version,
            record.sha256.clone(),
            record.mime_type.clone(),
            record.assets.clone(),
        ));
    }
    bail!("artifact `{}` has no version v{target}", record.id);
}

fn validate_export_dest(dest: &Path) -> Result<()> {
    if dest.as_os_str().is_empty() {
        bail!("export path must not be empty");
    }
    for component in dest.components() {
        if matches!(component, Component::ParentDir) {
            bail!("export path must not contain `..` traversal segments");
        }
    }
    Ok(())
}

fn refuse_symlink_file(path: &Path) -> Result<()> {
    match home_fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_symlink() => {
            bail!("refusing to write through symlink {}", path.display())
        }
        Ok(_) | Err(_) => Ok(()),
    }
}

fn blob_path(root: &Path, sha256: &str) -> PathBuf {
    root.join("blobs").join(sha256)
}

fn item_dir(root: &Path, id: &str) -> PathBuf {
    root.join("items").join(id)
}

fn item_meta_path(root: &Path, id: &str) -> PathBuf {
    item_dir(root, id).join("meta.json")
}

fn write_blob_local(root: &Path, sha256: &str, bytes: &[u8]) -> Result<()> {
    validate_sha256(sha256)?;
    let path = blob_path(root, sha256);
    if home_fs::exists_nofollow(&path) {
        return Ok(());
    }
    let tmp = root.join("blobs").join(format!(".tmp-{sha256}-{}", uuid::Uuid::now_v7().simple()));
    home_fs::write_durable(&tmp, bytes)
        .with_context(|| format!("write artifact blob {}", tmp.display()))?;
    if let Err(err) = home_fs::rename(&tmp, &path) {
        let _ = home_fs::remove_file(&tmp);
        if !home_fs::exists_nofollow(&path) {
            return Err(err).with_context(|| format!("commit artifact blob {}", path.display()));
        }
    }
    Ok(())
}

fn read_blob_local(root: &Path, sha256: &str) -> Result<Vec<u8>> {
    validate_sha256(sha256)?;
    let path = blob_path(root, sha256);
    let mut file = home_fs::OpenOptions::new()
        .read(true)
        .open(&path)
        .with_context(|| format!("open artifact blob {}", path.display()))?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)?;
    Ok(bytes)
}

fn write_record_local(root: &Path, record: &ArtifactRecord) -> Result<()> {
    let dir = item_dir(root, &record.id);
    home_fs::create_dir_all(&dir, 0o700)?;
    let bytes = serde_json::to_vec_pretty(record).context("serialize artifact manifest")?;
    let path = item_meta_path(root, &record.id);
    home_fs::write_json_private(&path, &bytes)
        .with_context(|| format!("write artifact manifest {}", path.display()))?;
    Ok(())
}

fn read_record_local(root: &Path, id: &str) -> Result<Option<ArtifactRecord>> {
    let path = item_meta_path(root, id);
    if !home_fs::exists_nofollow(&path) {
        return Ok(None);
    }
    let mut file = home_fs::OpenOptions::new()
        .read(true)
        .open(&path)
        .with_context(|| format!("open artifact manifest {}", path.display()))?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)?;
    let record: ArtifactRecord = serde_json::from_slice(&bytes)
        .with_context(|| format!("parse artifact manifest {}", path.display()))?;
    Ok(Some(record))
}

fn list_records_local(root: &Path) -> Result<Vec<ArtifactRecord>> {
    let items_root = root.join("items");
    if !home_fs::exists_nofollow(&items_root) {
        return Ok(Vec::new());
    }
    let entries = home_fs::read_dir(&items_root)
        .with_context(|| format!("read artifact items dir {}", items_root.display()))?;
    let mut out = Vec::new();
    for entry in entries {
        let Some(name) = entry.name.to_str().map(str::to_owned) else {
            continue;
        };
        if validate_artifact_id(&name).is_err() {
            continue;
        }
        if let Ok(Some(record)) = read_record_local(root, &name) {
            out.push(record);
        }
    }
    Ok(out)
}

#[cfg(test)]
#[path = "artifact_store_tests.rs"]
mod tests;
