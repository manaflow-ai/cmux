//! cmux app host: one process per running app, one QuickJS-ng VM inside it.
//!
//! The daemon's app supervisor (`cmux-tui-core::apps`) spawns
//! `cmux-app-host` with one end of a Unix socketpair as fd 3, stdin, stdout
//! and stderr on `/dev/null`. The host applies its OS sandbox
//! ([`sandbox`]) before it reads anything, then speaks JSON lines on fd 3
//! (plans/cmux-next/app-platform.md section 13.1). The VM runs the embedded
//! runtime (`js/dist/cmux-app-runtime.js`) and the app's main script and
//! implements the runtime ABI (`js/ABI.md`) natively ([`vm`]).
//!
//! # Protocol (fd 3, one JSON object per line, tag `t`)
//!
//! Supervisor to host ([`protocol::ToHost`]):
//!
//! | `t` | fields | effect |
//! | --- | --- | --- |
//! | `init` | `app {id, version}`, `settings`, `api_version`, `ops`, `known_ops`, `locale?`, `strings`, `main`, `state?` | first message; calls `__cmuxAppInit` (`state` seeds `cmux.state`), then evaluates `main` (so its top level reads settings); answers `ready` or `init-failed` |
//! | `mount` | `mount`, `export`, `ctx` | `__cmuxAppMount`; the first `scene` batches, then `mounted {mount, error?}` |
//! | `unmount` | `mount` | `__cmuxAppUnmount` |
//! | `dispatch` | `mount`, `node`, `event`, `payload` | `__cmuxAppDispatch`; the supervisor puts the gesture token in `payload.gesture` |
//! | `tick` | `mount`, `now_ms` | `__cmuxAppTick`: a widget mount's host-owned clock (`cmux.widget/1`) |
//! | `resolve` | `cb`, `ok`, `body` | answers a `call` (`__cmuxAppResolve`) |
//! | `event` | `sub`, `body` | delivers to a subscription or an open stream (`__cmuxAppEvent`; a stream's body is `{item}` or, once, `{end}`) |
//! | `settings` | `values` | `__cmuxAppSetSettings` |
//! | `run` | `cb`, `export`, `args` | `__cmuxAppRunCommand`; answered by `done` |
//! | `shutdown` | | exit 0 |
//!
//! Host to supervisor ([`protocol::FromHost`]):
//!
//! | `t` | fields |
//! | --- | --- |
//! | `ready` | `runtime` (runtime version) |
//! | `init-failed` | `error` (the host exits 70) |
//! | `mounted` | `mount`, `error?` |
//! | `call` | `cb`, `name`, `params`, `options` (the supervisor checks scope and grant, fills selectors and idempotency keys, validates `options.gesture`) |
//! | `subscribe` / `unsubscribe` | `sub`, `stream`, `filter` / `sub` (also closes an open stream) |
//! | `open` | `cb`, `sub`, `name`, `params`, `options`: opens a stream op; `cb` resolves like a call, items follow as `event`s |
//! | `consumed` | `sub`: the VM handled one item ([`protocol::STREAM_WINDOW`] in flight) |
//! | `scene` | `mount`, `ops` (ABI scene ops) |
//! | `log` | `level`, `message` |
//! | `state` | `values`: every `cmux.state` value, one object (64 KiB, 256 keys; over the cap the host logs and sends nothing) |
//! | `done` | `cb`, `ok`, `body` |
//! | `fatal` | `reason` (`memory`, `interrupt`, `cpu-budget`, `engine`), `entry`; the host exits 70 right after |
//!
//! Limits per VM ([`vm::Limits`]): 32 MiB of engine memory, 250 ms per entry
//! point (job-queue drain included), 2 s of VM time in any 10 s
//! ([`vm::CpuBudget`]; none for `--profile script`), 64 calls pending; a call past the cap
//! is answered locally with `app.limit`. Timers live in the host: the read on
//! fd 3 blocks until the next timer is due, never longer, never shorter.
//! Exit codes: [`host_loop::exit`].

#[cfg(feature = "engine")]
pub mod entry;
#[cfg(feature = "engine")]
pub mod host_loop;
pub mod layout;
pub mod motion;
pub mod motion_profile;
pub mod particles;
pub mod protocol;
#[cfg(feature = "engine")]
pub mod sandbox;
#[cfg(unix)]
pub mod script;
#[cfg(feature = "engine")]
pub mod vm;

pub use protocol::{AppInfo, FatalReason, FromHost, ToHost};
#[cfg(feature = "engine")]
pub use vm::{AppVm, CpuBudget, InitParams, Limits, VmError};
