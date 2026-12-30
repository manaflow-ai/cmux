//! Device-wide chat index: read-only adapters for each harness's session store.
//!
//! Each adapter turns one store root into `ChatEntry` rows: metadata only
//! (id, title, folder, times, message count, source path). Transcripts stay
//! where the harness wrote them; nothing here writes into a harness store.
//! `transcript` reads one chat's turns on demand, never into the index.
//! acpmux owns root discovery, the merged index, the watcher and the RPC.

#[cfg(feature = "index")]
mod adapters;
#[cfg(feature = "index")]
mod entry;
#[cfg(feature = "index")]
mod index;
#[cfg(feature = "index")]
mod json_scan;
#[cfg(feature = "index")]
mod lines;
#[cfg(feature = "index")]
mod roots;
#[cfg(feature = "index")]
mod scan;
#[cfg(feature = "index")]
mod sqlite;
#[cfg(feature = "index")]
mod stamp;
#[cfg(feature = "index")]
mod store_file;
#[cfg(feature = "index")]
mod text;
pub mod time;
#[cfg(feature = "index")]
pub mod transcript;

#[cfg(feature = "index")]
#[doc(hidden)]
pub use adapters::forget_codex_reads;
#[cfg(feature = "index")]
pub use adapters::{
    CodexThreadRow, PathRole, classify_path, codex_thread_rows, find_opencode_session,
    session_folders,
};
#[cfg(feature = "index")]
pub use entry::{AdapterKind, ChatEntry, ChatKey, Resume, TitleSource};
#[cfg(feature = "index")]
pub use index::{ChatChange, ChatIndex, IndexedChat};
#[cfg(feature = "index")]
pub use roots::{
    ChatRoot, Discovery, DiscoveryInput, Platform, RecordedRoots, RefusedRoot, RootSource,
    RootSpec, default_roots, discover, discover_on,
};
#[cfg(feature = "index")]
pub use scan::{AdapterConfig, FileRead, RootScan, read_file, scan_root};
#[cfg(feature = "index")]
pub use sqlite::{SqlitePresence, sqlite_has_any_row};
#[cfg(feature = "index")]
pub use stamp::{Change, FileStamp, FileState, HeadPrint, KeptRead, Tally};
/// A private state file (0600, written whole and renamed into place), as the index saves its own.
#[cfg(feature = "index")]
pub use store_file::{write_json_private, write_private};
#[cfg(feature = "index")]
pub use text::{title_line, without_client_context};
pub use time::parse_rfc3339_ms;
