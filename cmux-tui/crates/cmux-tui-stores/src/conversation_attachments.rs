//! Attachments of the local conversation owner (`local-attachments-v1`,
//! plans/cmux-next/home-messaging.md section 10.1, the local counterpart of
//! the cloud owner's `attachments.ts`).
//!
//! Bytes are stored once by SHA-256 in `attachments/` next to
//! `conversations.sqlite3` (in memory for an in-memory session). What a
//! conversation may use is its own record of a hash (`attachment_record`):
//! written only after the uploaded bytes matched their declared hash and size,
//! with the uploaders who may send it before any message references it. A
//! message part naming a hash commits only when the record exists for its
//! author with the same type, size and derived image; the commit writes the
//! reference rows (`attachment_ref`) in the same transaction. Records nothing
//! references are swept after a grace period, and bytes no record names
//! are deleted with them. Uploads in flight are per connection and never
//! stored until their commit.

use std::collections::HashMap;
use std::fs;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::Context;
use cmux_conversation::{
    AttachmentReject, DerivedImage, DerivedVariant, Part, Reject, validate_attachment_meta,
    validate_derived,
};
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use super::{ConversationStore, load_head, rejected};

#[path = "conversation_attachment_cloud.rs"]
pub mod cloud;
#[path = "conversation_attachment_links.rs"]
pub mod links;

/// The capability of the `conversation-attachment-*` commands.
pub const LOCAL_ATTACHMENTS_CAPABILITY: &str = "local-attachments-v1";
/// The bytes directory inside the session state directory.
pub const ATTACHMENTS_DIRECTORY: &str = "attachments";
/// Largest decoded chunk of an upload, and largest read: 4 MiB is about
/// 5.6 MiB of base64, well inside a 16 MiB request line.
pub const MAX_CHUNK_BYTES: usize = 4 * 1024 * 1024;
/// Uploads open at once across every connection.
/// Measured: open file descriptors; each upload holds one partial file per piece (original,
/// poster, preview), so 32 uploads hold at most 96 fds.
const MAX_UPLOADS: usize = 32;
/// An upload not committed within this time is dropped.
const UPLOAD_TTL: Duration = Duration::from_secs(15 * 60);
/// A record no message references is collectable after this long.
const UNREFERENCED_GRACE_MS: u64 = 24 * 3_600_000;
/// Records swept per upload begin (bounded work on the request path).
const SWEEP_BATCH: i64 = 64;
/// Advisory storage budget across conversations, including uploads in flight.
/// Exceeding it warns but never refuses an original or deletes fresh/live data.
/// Unreferenced records still expire through the normal grace-period sweep.
pub const DEFAULT_STORAGE_BUDGET: u64 = 10_000_000_000;

/// An attachment command the owner refused. The control socket reports it
/// with `error_code` [`AttachmentRejected::CODE`] and the reason as the text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AttachmentRejected(pub &'static str);

impl AttachmentRejected {
    pub const CODE: &'static str = "attachment_rejected";
}

impl std::fmt::Display for AttachmentRejected {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.0)
    }
}

impl std::error::Error for AttachmentRejected {}

fn refused(reason: &'static str) -> anyhow::Error {
    AttachmentRejected(reason).into()
}

fn refused_meta(reject: AttachmentReject) -> anyhow::Error {
    refused(reject.code())
}

/// Which bytes of an attachment: the file, or its derived image.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Piece {
    Original,
    Poster,
    Preview,
}

impl Piece {
    fn variant(self) -> Option<DerivedVariant> {
        match self {
            Self::Original => None,
            Self::Poster => Some(DerivedVariant::Poster),
            Self::Preview => Some(DerivedVariant::Preview),
        }
    }
}

/// A declared derived image of an upload (`{sha256, byte_count, mime_type}`).
#[derive(Debug, Clone, Deserialize)]
pub struct DerivedDeclaration {
    pub sha256: String,
    pub byte_count: u64,
    pub mime_type: String,
}

impl DerivedDeclaration {
    fn image(&self) -> DerivedImage {
        DerivedImage {
            hash: self.sha256.clone(),
            mime_type: self.mime_type.clone(),
            byte_count: self.byte_count,
        }
    }
}

/// `conversation-attachment-upload` `begin`: the file the caller will send.
#[derive(Debug, Clone, Deserialize)]
pub struct UploadDeclaration {
    pub sha256: String,
    pub byte_count: u64,
    pub mime_type: String,
    pub name: String,
    #[serde(default)]
    pub width: Option<u32>,
    #[serde(default)]
    pub height: Option<u32>,
    #[serde(default)]
    pub duration_ms: Option<u64>,
    #[serde(default)]
    pub poster: Option<DerivedDeclaration>,
    #[serde(default)]
    pub preview: Option<DerivedDeclaration>,
}

/// A conversation's record of one hash: what a part must match.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct StoredAttachment {
    pub hash: String,
    pub mime_type: String,
    pub byte_count: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub poster: Option<DerivedImage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preview: Option<DerivedImage>,
}

/// The reply to `begin`: no upload when the conversation already holds the
/// hash for this caller (`stored`), else the upload id and the pieces whose
/// bytes it needs, in order.
#[derive(Debug, Clone, Serialize)]
pub struct BeginReply {
    pub upload: Option<String>,
    pub needs: Vec<Piece>,
    pub stored: Option<StoredAttachment>,
}

/// One read of stored bytes.
#[derive(Debug, Clone)]
pub struct ReadReply {
    /// The hash of the bytes read (the derived image's for a poster or preview).
    pub hash: String,
    pub mime_type: String,
    pub byte_count: u64,
    pub offset: u64,
    pub data: Vec<u8>,
    pub eof: bool,
}

/// Where stored bytes live.
#[derive(Debug)]
enum Blobs {
    Directory(PathBuf),
    Memory(HashMap<String, Vec<u8>>),
}

/// Bytes of one piece while they arrive.
#[derive(Debug)]
enum Sink {
    File { path: PathBuf, file: fs::File },
    Memory(Vec<u8>),
}

#[derive(Debug)]
struct PendingPiece {
    piece: Piece,
    hash: String,
    byte_count: u64,
    received: u64,
    hasher: Sha256,
    sink: Sink,
}

#[derive(Debug)]
struct Upload {
    client: u64,
    actor: String,
    conversation: String,
    record: StoredAttachment,
    pieces: Vec<PendingPiece>,
    deadline: Instant,
    /// A cloud conversation's upload (cloud.rs): the owner's upload plan.
    /// Its bytes leave for the cloud at commit and are never stored here.
    cloud: Option<serde_json::Value>,
}

/// Bytes and uploads in flight, owned by the conversation store.
#[derive(Debug)]
pub struct Attachments {
    blobs: Blobs,
    uploads: HashMap<String, Upload>,
    /// Advisory total-byte threshold (`DEFAULT_STORAGE_BUDGET`).
    storage_budget: u64,
    /// Download links by token (`ws-attachments-v1`, links.rs).
    links: HashMap<String, links::Link>,
    /// Signed cloud download URLs by conversation, hash and variant (cloud.rs).
    cloud_urls: HashMap<String, (String, Instant)>,
}

impl Attachments {
    /// `attachments/` in `directory`, or memory without a directory.
    pub fn open(directory: Option<&Path>) -> anyhow::Result<Self> {
        let blobs = match directory {
            Some(directory) => {
                let root = directory.join(ATTACHMENTS_DIRECTORY);
                fs::create_dir_all(root.join(".partial"))
                    .with_context(|| format!("create {}", root.display()))?;
                crate::platform::restrict_directory(&root)?;
                // Partial files of an earlier run are never resumed.
                if let Ok(entries) = fs::read_dir(root.join(".partial")) {
                    for entry in entries.flatten() {
                        let _ = fs::remove_file(entry.path());
                    }
                }
                Blobs::Directory(root)
            }
            None => Blobs::Memory(HashMap::new()),
        };
        Ok(Self {
            blobs,
            uploads: HashMap::new(),
            storage_budget: DEFAULT_STORAGE_BUDGET,
            links: HashMap::new(),
            cloud_urls: HashMap::new(),
        })
    }

    fn has_blob(&self, hash: &str) -> bool {
        match &self.blobs {
            Blobs::Directory(root) => root.join(hash).is_file(),
            Blobs::Memory(map) => map.contains_key(hash),
        }
    }

    fn remove_blob(&mut self, hash: &str) {
        match &mut self.blobs {
            Blobs::Directory(root) => {
                let _ = fs::remove_file(root.join(hash));
            }
            Blobs::Memory(map) => {
                map.remove(hash);
            }
        }
    }

    fn read_blob(&self, hash: &str, offset: u64, length: usize) -> anyhow::Result<Vec<u8>> {
        match &self.blobs {
            Blobs::Directory(root) => {
                let mut file = fs::File::open(root.join(hash))
                    .map_err(|_| refused(Reject::UnknownAttachment.code()))?;
                file.seek(SeekFrom::Start(offset))?;
                let mut data = Vec::with_capacity(length);
                file.take(length as u64).read_to_end(&mut data)?;
                Ok(data)
            }
            Blobs::Memory(map) => {
                let bytes =
                    map.get(hash).ok_or_else(|| refused(Reject::UnknownAttachment.code()))?;
                let start = usize::try_from(offset).unwrap_or(usize::MAX).min(bytes.len());
                let end = start.saturating_add(length).min(bytes.len());
                Ok(bytes.get(start..end).unwrap_or_default().to_vec())
            }
        }
    }

    fn new_sink(&self, upload: &str, piece: Piece) -> anyhow::Result<Sink> {
        Ok(match &self.blobs {
            Blobs::Directory(root) => {
                let path = root.join(".partial").join(format!("{upload}-{piece:?}"));
                let file = fs::OpenOptions::new().create_new(true).write(true).open(&path)?;
                crate::platform::restrict_file(&path)?;
                Sink::File { path, file }
            }
            Blobs::Memory(_) => Sink::Memory(Vec::new()),
        })
    }

    /// Moves a complete, verified piece into the blob store (a hash already
    /// stored keeps its bytes).
    fn store_piece(&mut self, piece: PendingPiece) -> anyhow::Result<()> {
        let exists = self.has_blob(&piece.hash);
        match (piece.sink, &mut self.blobs) {
            (Sink::File { path, file }, Blobs::Directory(root)) => {
                file.sync_all()?;
                drop(file);
                if exists {
                    let _ = fs::remove_file(&path);
                } else {
                    let target = root.join(&piece.hash);
                    fs::rename(&path, &target)?;
                    crate::platform::sync_directory(root)?;
                }
            }
            (Sink::Memory(bytes), Blobs::Memory(map)) => {
                map.entry(piece.hash).or_insert(bytes);
            }
            _ => anyhow::bail!("attachment sink does not match its store"),
        }
        Ok(())
    }

    /// Stores bytes the owner made itself (a spilled message, `conversation_spill`)
    /// under their SHA-256, through the same partial-then-rename path as an
    /// upload. A hash already stored keeps its bytes.
    pub fn store_bytes(&mut self, hash: &str, bytes: &[u8]) -> anyhow::Result<()> {
        if self.has_blob(hash) {
            return Ok(());
        }
        let mut sink = self.new_sink(&new_upload_id()?, Piece::Original)?;
        match &mut sink {
            Sink::File { file, .. } => file.write_all(bytes)?,
            Sink::Memory(buffer) => buffer.extend_from_slice(bytes),
        }
        self.store_piece(PendingPiece {
            piece: Piece::Original,
            hash: hash.to_owned(),
            byte_count: bytes.len() as u64,
            received: bytes.len() as u64,
            hasher: Sha256::new(),
            sink,
        })
    }

    fn drop_upload(upload: Upload) {
        for piece in upload.pieces {
            if let Sink::File { path, file } = piece.sink {
                drop(file);
                let _ = fs::remove_file(path);
            }
        }
    }

    fn expire_uploads(&mut self, now: Instant) {
        let expired: Vec<String> = self
            .uploads
            .iter()
            .filter(|(_, upload)| upload.deadline <= now)
            .map(|(id, _)| id.clone())
            .collect();
        for id in expired {
            if let Some(upload) = self.uploads.remove(&id) {
                Self::drop_upload(upload);
            }
        }
    }

    /// Ends the uploads of a closed connection.
    pub fn client_closed(&mut self, client: u64) {
        let ids: Vec<String> = self
            .uploads
            .iter()
            .filter(|(_, upload)| upload.client == client)
            .map(|(id, _)| id.clone())
            .collect();
        for id in ids {
            if let Some(upload) = self.uploads.remove(&id) {
                Self::drop_upload(upload);
            }
        }
    }
}

/// The record and reference tables (additive: older binaries ignore them).
pub const SCHEMA: &str = "CREATE TABLE IF NOT EXISTS attachment_record (
       conversation TEXT NOT NULL,
       hash TEXT NOT NULL,
       mime_type TEXT NOT NULL,
       byte_count INTEGER NOT NULL CHECK(byte_count > 0),
       derived_variant TEXT,
       derived_hash TEXT,
       derived_mime_type TEXT,
       derived_byte_count INTEGER,
       uploaders_json TEXT NOT NULL,
       created_at_ms INTEGER NOT NULL,
       PRIMARY KEY(conversation, hash)
     ) WITHOUT ROWID;
     CREATE INDEX IF NOT EXISTS attachment_record_by_hash ON attachment_record(hash);
     CREATE INDEX IF NOT EXISTS attachment_record_by_derived ON attachment_record(derived_hash);
     CREATE TABLE IF NOT EXISTS attachment_ref (
       conversation TEXT NOT NULL,
       hash TEXT NOT NULL,
       message_id TEXT NOT NULL,
       PRIMARY KEY(conversation, hash, message_id)
     ) WITHOUT ROWID;";

struct RecordRow {
    stored: StoredAttachment,
    uploaders: Vec<String>,
}

fn load_record(
    connection: &Connection,
    conversation: &str,
    hash: &str,
) -> anyhow::Result<Option<RecordRow>> {
    type Row = (String, i64, Option<String>, Option<String>, Option<String>, Option<i64>, String);
    let row: Option<Row> = connection
        .query_row(
            "SELECT mime_type, byte_count, derived_variant, derived_hash, derived_mime_type,
                    derived_byte_count, uploaders_json
             FROM attachment_record WHERE conversation = ?1 AND hash = ?2",
            params![conversation, hash],
            |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                    row.get(5)?,
                    row.get(6)?,
                ))
            },
        )
        .optional()?;
    let Some((
        mime_type,
        byte_count,
        variant,
        derived_hash,
        derived_mime,
        derived_bytes,
        uploaders,
    )) = row
    else {
        return Ok(None);
    };
    let derived = match (derived_hash, derived_mime, derived_bytes) {
        (Some(hash), Some(mime_type), Some(byte_count)) => Some(DerivedImage {
            hash,
            mime_type,
            byte_count: u64::try_from(byte_count).context("attachment record is corrupt")?,
        }),
        _ => None,
    };
    let (poster, preview) = match variant.as_deref() {
        Some("poster") => (derived, None),
        Some("preview") => (None, derived),
        _ => (None, None),
    };
    Ok(Some(RecordRow {
        stored: StoredAttachment {
            hash: hash.to_string(),
            mime_type,
            byte_count: u64::try_from(byte_count).context("attachment record is corrupt")?,
            poster,
            preview,
        },
        uploaders: serde_json::from_str(&uploaders).context("attachment uploaders are corrupt")?,
    }))
}

/// Whether a sent message here references `hash`. A Send Later message's
/// references (`sch_` ids, conversation_scheduled.rs) keep the bytes from the
/// sweep but share nothing: until it is sent, only its author may use them.
fn referenced(connection: &Connection, conversation: &str, hash: &str) -> anyhow::Result<bool> {
    Ok(connection
        .query_row(
            "SELECT 1 FROM attachment_ref WHERE conversation = ?1 AND hash = ?2
               AND message_id NOT LIKE 'sch\\_%' ESCAPE '\\' LIMIT 1",
            params![conversation, hash],
            |_| Ok(()),
        )
        .optional()?
        .is_some())
}

/// The record of `hash` only when `actor` may use it: an uploader of it in
/// this conversation, or a message here references it. Anything else is
/// `None`, so callers cannot tell an unsent upload of someone else from no
/// upload at all.
fn usable_record(
    connection: &Connection,
    conversation: &str,
    hash: &str,
    actor: &str,
) -> anyhow::Result<Option<StoredAttachment>> {
    let Some(row) = load_record(connection, conversation, hash)? else {
        return Ok(None);
    };
    if row.uploaders.iter().any(|uploader| uploader == actor)
        || referenced(connection, conversation, hash)?
    {
        Ok(Some(row.stored))
    } else {
        Ok(None)
    }
}

/// The owner's check of a part list for `actor` (the cloud `checkAttachments`):
/// each attachment's hash is usable by the author, and its type, size and
/// claimed poster or preview equal the record's. A link preview's image is
/// an ordinary record of its own and is checked the same way (type and size).
pub fn check_parts(
    transaction: &Transaction<'_>,
    conversation: &str,
    actor: &str,
    parts: &[Part],
) -> anyhow::Result<()> {
    let derived_matches = |claimed: &Option<DerivedImage>, kept: &Option<DerivedImage>| {
        claimed.as_ref().is_none_or(|claimed| kept.as_ref() == Some(claimed))
    };
    for part in parts {
        let (hash, mime_type, byte_count, poster, preview) = match part {
            Part::Attachment { hash, mime_type, byte_count, poster, preview, .. } => {
                (hash, mime_type, *byte_count, poster, preview)
            }
            Part::LinkPreview { image: Some(image), .. } => {
                (&image.hash, &image.mime_type, image.byte_count, &None, &None)
            }
            _ => continue,
        };
        let record = usable_record(transaction, conversation, hash, actor)?
            .ok_or_else(|| rejected(Reject::UnknownAttachment))?;
        if &record.mime_type != mime_type
            || record.byte_count != byte_count
            || !derived_matches(poster, &record.poster)
            || !derived_matches(preview, &record.preview)
        {
            return Err(rejected(Reject::AttachmentMismatch));
        }
    }
    Ok(())
}

/// The record hash a part references: an attachment's bytes or a link
/// preview's image (a poster or preview belongs to its attachment's record).
fn referenced_hash(part: &Part) -> Option<&str> {
    match part {
        Part::Attachment { hash, .. } => Some(hash),
        Part::LinkPreview { image: Some(image), .. } => Some(&image.hash),
        _ => None,
    }
}

/// Reference rows for a committed message (send, edit) of `parts`, in the
/// message's own transaction. A retract (no parts) removes them.
pub fn write_refs(
    transaction: &Transaction<'_>,
    conversation: &str,
    message_id: &str,
    parts: &[Part],
) -> anyhow::Result<()> {
    transaction.execute(
        "DELETE FROM attachment_ref WHERE conversation = ?1 AND message_id = ?2",
        params![conversation, message_id],
    )?;
    for hash in parts.iter().filter_map(referenced_hash) {
        transaction.execute(
            "INSERT OR IGNORE INTO attachment_ref(conversation, hash, message_id)
             VALUES(?1, ?2, ?3)",
            params![conversation, hash, message_id],
        )?;
    }
    Ok(())
}

/// The pieces an upload declares: each with its hash and size.
pub type DeclaredPieces = Vec<(Piece, String, u64)>;

/// The record and the pieces an upload declares, by the attachment rules
/// (the cloud owner's `validateAttachmentMeta` and derived image rules).
pub fn declared_record(
    declaration: &UploadDeclaration,
) -> anyhow::Result<(StoredAttachment, DeclaredPieces)> {
    let mime_type = declaration.mime_type.to_lowercase();
    let class = validate_attachment_meta(
        &declaration.sha256,
        &mime_type,
        declaration.byte_count,
        &declaration.name,
        declaration.width,
        declaration.height,
        declaration.duration_ms,
    )
    .map_err(refused_meta)?;
    let mut derived = None;
    for (declared, variant) in [
        (&declaration.poster, DerivedVariant::Poster),
        (&declaration.preview, DerivedVariant::Preview),
    ] {
        if let Some(declared) = declared {
            let mut image = declared.image();
            image.mime_type = image.mime_type.to_lowercase();
            validate_derived(&image, class, variant).map_err(refused_meta)?;
            derived = Some((variant, image));
        }
    }
    let mut record = StoredAttachment {
        hash: declaration.sha256.clone(),
        mime_type,
        byte_count: declaration.byte_count,
        poster: None,
        preview: None,
    };
    let mut pieces = vec![(Piece::Original, declaration.sha256.clone(), declaration.byte_count)];
    if let Some((variant, image)) = derived {
        let piece = match variant {
            DerivedVariant::Poster => Piece::Poster,
            DerivedVariant::Preview => Piece::Preview,
        };
        pieces.push((piece, image.hash.clone(), image.byte_count));
        match variant {
            DerivedVariant::Poster => record.poster = Some(image),
            DerivedVariant::Preview => record.preview = Some(image),
        }
    }
    Ok((record, pieces))
}

fn require_participant(
    connection: &Connection,
    conversation: &str,
    actor: &str,
) -> anyhow::Result<()> {
    let head = load_head(connection, conversation)?
        .ok_or_else(|| rejected(Reject::UnknownConversation))?;
    if head.participant(actor).is_none() {
        return Err(rejected(Reject::NotParticipant));
    }
    Ok(())
}

fn new_upload_id() -> anyhow::Result<String> {
    let mut random = [0_u8; 16];
    getrandom::fill(&mut random).map_err(|_| anyhow::anyhow!("upload id randomness"))?;
    Ok(crate::sqlite_open::hex_lower(&random))
}

fn hex_digest(hasher: Sha256) -> String {
    let digest: [u8; 32] = hasher.finalize().into();
    crate::sqlite_open::hex_sha256(digest)
}

#[path = "conversation_attachments_ops.rs"]
mod ops;

impl Attachments {
    fn drop_upload_piece(piece: PendingPiece) {
        if let Sink::File { path, file } = piece.sink {
            drop(file);
            let _ = fs::remove_file(path);
        }
    }
}

#[cfg(test)]
#[path = "conversation_attachment_budget_tests.rs"]
mod budget_tests;
