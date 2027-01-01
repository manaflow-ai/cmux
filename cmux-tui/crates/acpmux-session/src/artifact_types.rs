//! Public artifact formats, revisions and store requests.

#[cfg(doc)]
use super::ArtifactStore;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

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
