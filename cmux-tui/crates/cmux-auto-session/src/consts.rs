//! The numbers of `plans/cmux-next/auto-mode/DESIGN.md`. The Cloud store holds the same values;
//! change one here only with the store.

/// The holder renews its lease this often.
pub const RENEW_MS: u64 = 10_000;

/// After a renewal that went unanswered or took longer than [`RENEW_SLOW_MS`], the next
/// renewal is sent this soon instead of a whole [`RENEW_MS`] later, and again after every
/// renewal until one is answered in time. Only the laptop's own pace changes: the lease and
/// the self-stop do not, so the self-stop margin is the same. Measured in a lease simulation
/// (lossy network, 120 hours): false takeovers 2.9/h -> 1.75/h for 6.0 -> 7.5 renewals/min,
/// takeover p50/p95 unchanged.
pub const RENEW_RETRY_MS: u64 = 3_000;

/// The longest a failed import waits before it is tried again. The first retry is at the next
/// tick, as before; each failure after it doubles the wait from [`RENEW_MS`] up to this. An
/// import that can never finish (a base commit the remote does not have, a deleted branch, a
/// session that cannot start after a good clone) cost a mirror fetch or a whole clone of the
/// repository every [`RENEW_MS`], per chat: 360 an hour, 16 with this. Local to this machine;
/// the store does not know it.
pub const IMPORT_RETRY_MAX_MS: u64 = 5 * 60_000;

/// A renewal answered later than this after it was sent counts as slow (see
/// [`RENEW_RETRY_MS`]).
pub const RENEW_SLOW_MS: u64 = 2_000;

/// A lease lasts this long from its last renewal. A laptop back within it lost nothing.
pub const LEASE_MS: u64 = 45_000;

/// A laptop that has had no renewal answered for this long stops its Auto chats by itself. It is
/// under [`LEASE_MS`], so the laptop always stops before the Cloud takes the chat over.
pub const SELF_STOP_MS: u64 = 35_000;

/// A wish to move a chat by hand waits this long for its holder to give the chat. After it the
/// store drops the wish and the chat stays where it is.
pub const MOVE_MS: u64 = 120_000;

/// A Cloud machine given a chat has this long to be heard from (a renewal, or an ack of the chat
/// or of a message). After it the store gives the chat back to the laptop that stands by, or parks
/// it, blocked `no_machine`: a machine that never came up does not keep a chat "resuming" for good.
pub const ASSIGN_ACK_MS: u64 = 180_000;

/// While a turn streams, a copy goes to the Cloud at most this often.
pub const STREAM_COPY_MS: u64 = 5_000;

/// The largest snapshot chunk, in bytes (1 MiB).
pub const CHUNK_MAX_BYTES: usize = 1 << 20;

/// The most snapshot bytes one chat keeps in the Cloud (512 MiB). Past it the chat stays local.
pub const SNAPSHOT_MAX_BYTES: u64 = 512 << 20;

/// The most events one append carries.
pub const EVENTS_MAX_PER_APPEND: usize = 256;

/// The most bytes one append's body carries (1 MiB).
pub const EVENTS_MAX_BYTES: usize = 1 << 20;

/// The longest the store holds a `wait` or an `assignments` request open.
pub const WAIT_MAX_MS: u64 = 25_000;

/// The snapshot manifest version this build writes and reads.
pub const MANIFEST_VERSION: u32 = 1;

/// The header that names the writer's holder on a chunk upload.
pub const HOLDER_HEADER: &str = "x-cmux-auto-holder";

/// The header that names the writer's epoch on a chunk upload.
pub const EPOCH_HEADER: &str = "x-cmux-auto-epoch";
