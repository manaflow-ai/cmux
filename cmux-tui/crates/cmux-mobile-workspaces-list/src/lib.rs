//! The iPhone Workspaces list's store and its plan, off the main thread
//! (cmux-next-ios I40 step P3). The phone binds it through uniffi in
//! `cmux-next-ios/rust/crates/cmux-mobile-link-ffi/src/workspaces_list.rs`,
//! whose module docs are the contract for the Swift list.
//!
//! - [`store`]: each Mac's sidebar document mirror (the Mac's own engine,
//!   `cmux_layout_reducer::sidebar_doc::mirror`), its live workspaces and
//!   their values under versions, the phone's group folds, and the plan.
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
//! - [`doc_follow`]: one Mac's sidebar document kept current by its changed rows, for the list
//!   the app draws in Swift today.
//! - [`row_drop`]: a row dropped in the list: the Mac's target, ops and the document after.
//! - [`personal_follow`]: one Mac's `list-personal` reply kept current by the change sets on
//!   `personal-changed`.

pub mod diff;
pub mod disk;
pub mod doc_follow;
pub mod frames;
mod json_scan;
pub mod order;
pub mod personal_follow;
pub mod plan;
pub mod row_drop;
pub mod store;
mod store_plan;
pub mod value;
mod value_eq;
mod value_eq_key;

pub use store::WorkspacesList;
