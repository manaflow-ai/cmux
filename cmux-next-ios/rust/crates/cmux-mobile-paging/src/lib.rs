//! The phone's paging core: what the iPhone's long lists use to page against a Mac.
//!
//! - [`paged_window`]: the phone's side of the daemon's stateless list window (`workspace.list`,
//!   `notification.list`, `home.list` with `window`). It builds each request (the held prefix as
//!   chunks, the rows it keeps with their digests, `keep`, `need`), applies each reply (segments,
//!   bodies, `stale`, `left`, sticky rows) and says what the list should do as PagedList edits. It
//!   hashes and digests exactly as the daemon's `list_window.rs` does (`tests/daemon_parity.rs`
//!   compiles that file and checks it).
//! - [`feed_pager`]: the Feed's merge of its sources by watermark, with hysteresis, late rows only
//!   off screen, clamped keys and the "N new" pill.
//! - [`edits`]: the edits between two drawn orders, in PagedList's vocabulary.
//! - [`wire`]: the hashes, digests and chunks the requests and replies carry.
//!
//! Swift reaches it through `cmux-mobile-link-ffi` (`PagedWindowCore`, `FeedPagerCore`); the
//! paging design is `artifacts/infinite-lists/paging-design.md` (r3) in the team's notes, and the
//! wire is the daemon's `list_window.rs`.

pub mod edits;
pub mod feed_pager;
pub mod paged_window;
pub mod wire;

#[cfg(test)]
mod test_rng;
