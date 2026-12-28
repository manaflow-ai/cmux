//! The settings owner's pure reducer: `apply(&State, Op)` validates an op
//! against the schema, the managed guard, the agent policy, idempotency and
//! `if_revision`, edits the JSONC text in memory and returns the next state
//! with the change it causes. No IO; `owner::ConfigStore` commits.

mod diff;
mod reads;
mod replay;
mod state;
mod write;

use serde::Serialize;
use serde_json::Value;

pub use reads::{GetView, RowView, Snapshot, managed_json};
pub use replay::REPLAY_CAPACITY;
pub use state::{FileRead, State, ThemeRead};

use crate::domains::Domains;
use crate::history::HistoryEntry;
use crate::keypath::key_path;
use crate::managed::TeamPolicyLayer;
use crate::refusal::Refusal;

/// A settings key: dotted (`appearance.density`, split by `key_path`) or an
/// explicit key path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Target {
    Key(String),
    Path(Vec<String>),
}

impl Target {
    pub fn path(&self) -> Vec<String> {
        match self {
            Target::Key(key) => key_path(key),
            Target::Path(path) => path.clone(),
        }
    }
}

/// Who asked (OWNERSHIP-PRINCIPLES `origin`; absent = cli). `File` marks a
/// change the owner found on disk; `App` the hosting app's own inputs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum Origin {
    User,
    #[default]
    Cli,
    Mcp,
    Script,
    Remote,
    App,
    File,
    /// `user` or `app` as declared by a caller that proved nothing, on a machine where a cmux app
    /// can: the person for every setting but a security one ([`crate::schema::Row::needs_person`]).
    /// Never on the wire, and recorded as `user`.
    #[serde(rename = "claimed")]
    Claimed,
}

impl Origin {
    /// Parses a wire origin; unknown or absent is `cli`.
    pub fn parse(text: Option<&str>) -> Origin {
        match text {
            Some("user") => Origin::User,
            Some("mcp") => Origin::Mcp,
            Some("script") => Origin::Script,
            Some("remote") => Origin::Remote,
            Some("app") => Origin::App,
            _ => Origin::Cli,
        }
    }

    /// The person, through the app or a declared `--origin user`.
    pub fn is_person(self) -> bool {
        matches!(self, Origin::User | Origin::App | Origin::Claimed)
    }

    /// This origin from a caller that did not prove it is the app, where the app can.
    pub fn unproved(self) -> Origin {
        if self.is_person() { Origin::Claimed } else { self }
    }

    /// What a change and its history entry name.
    pub fn recorded(self) -> Origin {
        if self == Origin::Claimed { Origin::User } else { self }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Origin::User | Origin::Claimed => "user",
            Origin::Cli => "cli",
            Origin::Mcp => "mcp",
            Origin::Script => "script",
            Origin::Remote => "remote",
            Origin::App => "app",
            Origin::File => "file",
        }
    }
}

/// Request metadata every write carries.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WriteMeta {
    pub origin: Origin,
    pub idempotency_key: Option<String>,
    pub if_revision: Option<u64>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Op {
    Set {
        target: Target,
        value: Value,
        meta: WriteMeta,
    },
    Reset {
        target: Target,
        meta: WriteMeta,
    },
    ResetAll {
        meta: WriteMeta,
    },
    /// `settings.edit`: every edit in order on the file text, then one
    /// publish and one revision (Swift `CmuxConfigFile.apply`, `setUnset` and
    /// `removeUnchanged`). A refused edit refuses the op and writes nothing.
    Edit {
        edits: Vec<Edit>,
        meta: WriteMeta,
    },
    /// `settings.undo`: restores the `before` of the newest history entry
    /// that is not an undo and was not undone yet (`history::undo_pick`).
    Undo {
        meta: WriteMeta,
    },
    /// `settings.restore`: the file becomes the text it had just before the
    /// change that produced `revision`, as one write with the checks of
    /// [`apply_with_history`].
    Restore {
        revision: u64,
        meta: WriteMeta,
    },
    /// `settings.reset_group`: every row of a section (`appearance`) or of a
    /// group in it (`appearance.sidebar`) back to its default, as one edit.
    ResetGroup {
        group: String,
        meta: WriteMeta,
    },
    /// Accept only from the hosting app's connection (the daemon checks).
    DomainsPublish {
        themes: Vec<String>,
        font_families: Vec<String>,
        sounds: Vec<String>,
    },
    /// Accept only from the hosting app's connection (the daemon checks).
    TeamPolicySet {
        layer: TeamPolicyLayer,
    },
}

/// The most edits one `settings.edit` takes.
pub const MAX_EDITS: usize = 1000;

/// One edit of [`Op::Edit`].
#[derive(Debug, Clone, PartialEq)]
pub struct Edit {
    pub target: Target,
    pub kind: EditKind,
}

/// What an [`Edit`] does. Each one passes the checks of `settings.set` or
/// `settings.reset`. A conditional edit reads the file text as the edits
/// before it in the same op left it; when its condition does not hold it
/// writes nothing and is not checked.
#[derive(Debug, Clone, PartialEq)]
pub enum EditKind {
    /// `settings.set` of the value.
    Set(Value),
    /// `settings.set` of the value without its default removal: a schema
    /// row set to its default keeps the key. The app sends it, having
    /// decided keep or remove itself (Swift `isUnsetValue`, the layers
    /// below the file, `unsetIsNotDefaultKeys`, build defaults).
    SetExact(Value),
    /// `settings.set` of the value only while the file has no value at the
    /// path (JSON null is a value). Swift `setUnset`.
    SetUnset(Value),
    /// `settings.reset`.
    Reset,
    /// `settings.reset` only while the file's value at the path is still
    /// this one (numbers compare as Swift's `JSONValue` does). Swift
    /// `removeUnchanged`, the stored-defaults pass.
    ResetUnchanged(Value),
}

impl EditKind {
    pub fn wire_name(&self) -> &'static str {
        match self {
            EditKind::Set(_) => "set",
            EditKind::SetExact(_) => "set_exact",
            EditKind::SetUnset(_) => "set_unset",
            EditKind::Reset => "reset",
            EditKind::ResetUnchanged(_) => "reset_unchanged",
        }
    }

    /// The value it sets or expects.
    pub fn value(&self) -> Option<&Value> {
        match self {
            EditKind::Set(value)
            | EditKind::SetExact(value)
            | EditKind::SetUnset(value)
            | EditKind::ResetUnchanged(value) => Some(value),
            EditKind::Reset => None,
        }
    }
}

/// One `settings-changed` event: the revision it produced and the dotted
/// keys whose effective or file value changed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Change {
    pub revision: u64,
    pub keys: Vec<String>,
    pub origin: Origin,
}

/// The result of an op as the requester sees it. A replay returns the
/// committed outcome with `replayed: true`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Outcome {
    pub revision: u64,
    pub keys: Vec<String>,
    pub replayed: bool,
    /// `settings.edit`: the indexes of the edits that applied (a conditional
    /// edit whose condition did not hold is left out). Empty for other ops.
    pub applied: Vec<usize>,
}

/// What `apply` produced. `write` is the new cmux.json text the IO layer
/// must publish before it adopts `state`.
#[derive(Debug, Clone)]
pub struct Applied {
    pub state: State,
    pub changes: Vec<Change>,
    pub outcome: Outcome,
    pub write: Option<String>,
    /// The revision a `settings.undo` took back (its history entry records it).
    pub undoes: Option<u64>,
}

/// The reducer, without a settings history: `settings.undo` has nothing to
/// undo and `settings.restore` knows no revision.
pub fn apply(state: &State, op: Op) -> Result<Applied, Refusal> {
    apply_with_history(state, op, &[])
}

/// The reducer with the owner's settings history (oldest first), which
/// `settings.undo` and `settings.restore` read. A restore (and an undo) is
/// one write of an earlier file text: refused while the file does not
/// parse, idempotency and `if_revision` honored, a managed key's file value
/// may change while the managed value still wins, and an origin other than
/// the person may change only the rows `settings.set` lets it change.
pub fn apply_with_history(
    state: &State,
    op: Op,
    history: &[HistoryEntry],
) -> Result<Applied, Refusal> {
    match op {
        Op::Set { .. }
        | Op::Reset { .. }
        | Op::ResetAll { .. }
        | Op::Edit { .. }
        | Op::Undo { .. }
        | Op::Restore { .. }
        | Op::ResetGroup { .. } => write::apply_write(state, op, history),
        Op::DomainsPublish { themes, font_families, sounds } => {
            let mut next = state.clone();
            next.domains = Domains::published(themes, font_families, sounds);
            next.recompute();
            Ok(state::finish(state, next, Origin::App))
        }
        Op::TeamPolicySet { layer } => {
            let current = &state.team;
            // A stale read must not roll back a newer version of the same team's policy.
            let stale = !layer.team_id.is_empty()
                && layer.team_id == current.team_id
                && layer.version < current.version;
            if layer == *current || stale {
                return Ok(state::finish(state, state.clone(), Origin::App));
            }
            let mut next = state.clone();
            next.team = layer;
            next.recompute();
            Ok(state::finish(state, next, Origin::App))
        }
    }
}
