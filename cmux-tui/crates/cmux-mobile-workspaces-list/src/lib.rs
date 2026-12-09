//! The iPhone Workspaces list's store and its plan, off the main thread
//! (cmux-next-ios I40 step P3). The phone binds it through uniffi in
//! `cmux-next-ios/rust/crates/cmux-mobile-link-ffi/src/workspaces_list.rs`,
//! whose module docs are the contract for the Swift list.
//!
//! - [`store`]: each Mac's sidebar document mirror (the Mac's own engine,
//!   `cmux_layout_reducer::sidebar_doc::mirror`), its live workspaces and
//!   their values under versions, the phone's group folds, and the plan.
//! - [`display`]: the display sequence, the one place the list's order is
//!   decided (the Mac's daemon cuts its snapshot from it, the store plans from it).
//! - [`paged`]: the list in pages from one snapshot, the slim row, the
//!   Mac's anchor deltas and the phone's side that applies them as given.
//! - [`order`]: one Mac's rows in its sidebar's order, from the document
//!   with the Mac's view and projection.
//! - [`plan`]: what the list shows: Needs You, Pinned and the Macs' rows,
//!   every row under a stable integer key.
//! - [`diff`]: one plan to the next as a `performBatchUpdates` batch
//!   (the structure lane), with a checker of UIKit's rules.
//! - [`frames`]: the hand-off to the main thread, once per display frame:
//!   coalesced, retargeted from what the list shows, the value lane apart.
//! - [`disk`]: the write-behind log the store keeps on disk.
//! - [`value`]: a row's value and its disk form.

pub mod diff;
pub mod disk;
pub mod display;
pub mod frames;
pub mod order;
pub mod paged;
pub mod plan;
pub mod store;
pub mod value;

pub use store::WorkspacesList;
