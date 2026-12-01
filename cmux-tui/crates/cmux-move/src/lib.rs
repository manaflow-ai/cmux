//! One move primitive for a session: `move(unit, dest)`.
//!
//! A session is three things on disk: the agent's store (its transcript and state folder), its
//! checkout, and the lane data volume the checkout lives on. Moving any of them is the same job:
//! pick the fastest path that keeps live sessions running, do it, and write down what it cost.
//!
//! Paths, fastest first ([`route`]):
//! - same filesystem: a reflink clone (no bytes copied);
//! - disk to disk on one host: a live mount swap ([`swap`]): the volume is (pre)copied onto the new
//!   filesystem, then every live mount on it (FUSE checkouts) is carried over with `MS_MOVE`, the old
//!   filesystem is detached lazily and the new one moved into its place. Processes keep their open
//!   files and working directories; nothing is killed;
//! - host to host: pause, ship a delta from the last restore point, resume (not in this crate yet).
//!
//! Every move returns a [`Receipt`]: bytes, seconds, pause time.
//!
//! This crate generalizes scw-1's 2026-12-01 hand script `lane_swap.py`, which carried 102 live FUSE
//! checkout mounts onto a new XFS reflink volume with no kill.

pub mod copy;
pub mod mountinfo;
pub mod plan;
pub mod receipt;
pub mod route;
pub mod swap;

pub use mountinfo::{Mount, Propagation};
pub use plan::{Plan, SwapRequest};
pub use receipt::Receipt;
pub use route::{Dest, Path as MovePath, Unit};
