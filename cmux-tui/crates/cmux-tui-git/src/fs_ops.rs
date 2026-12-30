//! `fs-v1`: file ops of the session daemon (request file
//! `daemon-fs-for-cloud.md`). Served on Linux hosts (decision D4, widened
//! 2026-11-19): the daemon binary installs an [`FsService`] over the home
//! on a cmux Cloud host ([`Scope::Cloud`]) and on a Linux machine of the
//! person's own, a lane VM or a CI machine ([`Scope::Owner`]: only the
//! machine owner's connections may use it, `server::fs_wire`), and only
//! then advertises [`FS_CAPABILITY`]. A Mac installs none: every `fs.*` op
//! there answers `fs.unavailable`.
//!
//! Every path goes through the descriptor-relative sandbox in [`resolve`]
//! (no symlink is followed by the kernel; none leaves the roots), writes are
//! atomic ([`write`]), and transfers larger than one line use the byte
//! streams of [`stream`].

mod encoding;
mod entry;
mod error;
mod listing;
mod ops;
mod resolve;
pub mod stream;
mod sweep;
mod sys;
mod write;

use std::borrow::Cow;
use std::fmt;
use std::sync::OnceLock;

use serde::de::{self, Deserialize, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

pub use encoding::{
    DEFLATE, FS_WRITE_DEFLATE_CAPABILITY, FS_WRITE_ZSTD_CAPABILITY, ZSTD, ZSTD_WINDOW_LOG_MAX,
};
pub use entry::{Entry, EntryKind, StatResult, revision};
pub use error::FsError;
pub use listing::Page;
pub use ops::{FsService, MAX_READ_BYTES, MAX_WRITE_BYTES};
pub use resolve::Roots;
pub use write::PendingWrite;
pub use write::WriteMode;

/// The capability that carries the `fs.*` ops.
pub const FS_CAPABILITY: &str = "fs-v1";

/// The ops of `fs-v1`, exactly. A remote gate admits these and nothing else.
pub const FS_COMMANDS: [&str; 7] =
    ["fs.stat", "fs.list", "fs.read", "fs.write", "fs.mkdir", "fs.rename", "fs.delete"];

/// The capability that carries the symlink ops, served beside
/// [`FS_CAPABILITY`] by builds that have them (`cmux link sync` keeps a
/// folder's symlinks that stay inside it).
pub const FS_SYMLINK_CAPABILITY: &str = "fs-symlink-v1";

/// The ops of `fs-symlink-v1`, exactly: `fs.readlink {path}` answers
/// `{target, revision}` for the symlink at `path`; `fs.symlink {path,
/// target}` makes one there (never over anything), with a relative target
/// that stays inside its root.
pub const FS_SYMLINK_COMMANDS: [&str; 2] = ["fs.readlink", "fs.symlink"];

/// The capability that lets `fs.write` (line and stream) carry
/// `"no_follow": true`: a symlink as any component of the path, the last
/// included, is refused with `fs.symlink_in_path` instead of followed. A
/// copy that lists a folder first can then skip a per-file `fs.stat`.
pub const FS_WRITE_NOFOLLOW_CAPABILITY: &str = "fs-write-nofollow-v1";

/// The capability that lets `fs.read` (line and stream) carry
/// `"no_follow": true`: every folder on the way and the file itself are
/// opened one name at a time with `O_NOFOLLOW`, so a symlink as any
/// component, one swapped in after a client looked included, is
/// `fs.symlink_in_path` and nothing is read through it.
pub const FS_READ_NOFOLLOW_CAPABILITY: &str = "fs-read-nofollow-v1";

/// The capability that carries event-driven file watches (`fs.watch`, `fs.unwatch`)
/// delivering `fs-changed` and `fs-watch-ended` notices over the subscribe stream.
pub const FS_WATCH_CAPABILITY: &str = "fs-watch-v1";

/// The ops of `fs-watch-v1`, exactly.
pub const FS_WATCH_COMMANDS: [&str; 2] = ["fs.watch", "fs.unwatch"];

static SERVICE: OnceLock<FsService> = OnceLock::new();
static SCOPE: OnceLock<Scope> = OnceLock::new();

/// Who may use the installed file owner.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Scope {
    /// A cmux Cloud host: every peer the link's team policy let reach the daemon.
    Cloud,
    /// A machine of the person's own (not a Cloud host): the owner's connections only, the
    /// local socket (unstamped or stamped owner) and a Native dial signed for the owner. A
    /// classic paired peer, which has no shell there, never reads or writes its files.
    Owner,
}

/// Installs the daemon's file owner for a Cloud host (once per process; a
/// second call is ignored and returns false).
pub fn install(service: FsService) -> bool {
    install_scoped(service, Scope::Cloud)
}

/// Installs the daemon's file owner for `scope` (once per process; a second
/// call is ignored and returns false). The scope is published before the
/// service, so whoever sees the service ([`installed`]) also sees its final
/// scope: a handler reads the service once, then checks the connection, and
/// answers from that same read (never a service under a looser policy).
pub fn install_scoped(service: FsService, scope: Scope) -> bool {
    if SCOPE.set(scope).is_err() || SERVICE.set(service).is_err() {
        return false;
    }
    true
}

/// True when the installed file owner serves the machine owner's connections only
/// ([`Scope::Owner`]).
#[must_use]
pub fn owner_only() -> bool {
    SCOPE.get() == Some(&Scope::Owner)
}

/// The installed owner, when this daemon serves `fs-v1`.
#[must_use]
pub fn installed() -> Option<&'static FsService> {
    SERVICE.get()
}

/// The capabilities to advertise in `identify`, when served: `fs-v1`,
/// `fs-symlink-v1`, `fs-write-deflate-v1` and `fs-write-zstd-v1` (compressed
/// `fs.write` bytes, [`encoding`]), [`FS_WRITE_NOFOLLOW_CAPABILITY`] and
/// [`FS_READ_NOFOLLOW_CAPABILITY`].
#[must_use]
pub fn advertised() -> Vec<&'static str> {
    if installed().is_some() {
        vec![
            FS_CAPABILITY,
            FS_SYMLINK_CAPABILITY,
            FS_WRITE_DEFLATE_CAPABILITY,
            FS_WRITE_ZSTD_CAPABILITY,
            FS_WRITE_NOFOLLOW_CAPABILITY,
            FS_READ_NOFOLLOW_CAPABILITY,
            FS_WATCH_CAPABILITY,
        ]
    } else {
        Vec::new()
    }
}

#[inline]
fn lookup_fs_command(cmd: &str) -> Option<&'static str> {
    FS_COMMANDS
        .iter()
        .chain(&FS_SYMLINK_COMMANDS)
        .chain(&FS_WATCH_COMMANDS)
        .copied()
        .find(|known| *known == cmd)
}

enum CmdField {
    Matched(&'static str),
    Other,
}

impl<'de> Deserialize<'de> for CmdField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct CmdVisitor;
        impl<'de> Visitor<'de> for CmdVisitor {
            type Value = CmdField;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(lookup_fs_command(v).map_or(CmdField::Other, CmdField::Matched))
            }

            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(CmdField::Other)
            }

            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(CmdField::Other)
            }

            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(CmdField::Other)
            }

            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(CmdField::Other)
            }

            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(CmdField::Other)
            }

            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(CmdField::Other)
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(CmdField::Other)
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(CmdField::Other)
            }
        }
        deserializer.deserialize_any(CmdVisitor)
    }
}

struct FrameCmd(Option<&'static str>);

impl<'de> Deserialize<'de> for FrameCmd {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct FrameVisitor;
        impl<'de> Visitor<'de> for FrameVisitor {
            type Value = FrameCmd;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut has_protocol = false;
                let mut cmd: Option<&'static str> = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key == "protocol" {
                        has_protocol = true;
                        let _ = map.next_value::<IgnoredAny>()?;
                    } else if key == "cmd" {
                        cmd = match map.next_value::<CmdField>()? {
                            CmdField::Matched(known) => Some(known),
                            CmdField::Other => None,
                        };
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(FrameCmd(if has_protocol { None } else { cmd }))
            }
        }
        deserializer.deserialize_map(FrameVisitor)
    }
}

/// The `cmd` of `line` when it is one of [`FS_COMMANDS`] or
/// [`FS_SYMLINK_COMMANDS`], exactly.
#[must_use]
pub fn frame_command(line: &str) -> Option<&'static str> {
    // Every fs command starts with `"fs."`; skip non-fs frames without JSON parsing
    // unless a backslash could hide Unicode escapes (e.g. `"fs.\u0073tat"`).
    if !line.contains("fs.") && !line.contains('\\') {
        return None;
    }
    serde_json::from_str::<FrameCmd>(line).ok()?.0
}
