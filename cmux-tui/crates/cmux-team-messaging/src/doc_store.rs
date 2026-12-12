//! RFD 0170 phase 3: the shared documents one daemon holds, and the typed page the shared-document
//! view draws as it is given.
//!
//! [`DocStore`] keeps each document's [`DocState`] beside its live [`DocRoom`] and answers one call
//! at a time for one viewer: list the documents it can read, open one (joining or renewing its
//! presence lease), apply an action, ask for access, or approve or decline an asker. Every rule is
//! the crate's: the role, what each role may do, who may ask, and what a revoke cuts off are
//! [`DocState`] and [`DocRoom`]'s answers, and the page carries each as a flag (`canAccept`,
//! `canWithdraw`, `canRequest`...) so a view never decides one.
//!
//! - **Bounded.** At most [`MAX_DOCS`] documents, [`MAX_LIST`] rows per list, a title of at most
//!   [`MAX_TITLE`] characters; a body and an update keep [`crate::shared_doc`]'s caps. An open that
//!   names the revision it already has is answered without the body.
//! - **Re-checked per call.** Every call reads the role again from the directory it is given, and
//!   sweeps the document's expired leases first, so a revoke, a removed member or a lapsed lease
//!   is seen on the very next call. A connection the room cut off answers `locked` on its next open.
//! - **In memory.** Documents live as long as the daemon; presence is a lease and never stored.
//!
//! Nothing here does I/O or reads a clock: callers pass `now_ms`.

use std::collections::BTreeMap;
use std::fmt;

use serde::{Deserialize, Serialize};

use crate::doc_room::{AccessRequest, DocRoom, RoomError, RoomEvent, Viewer};
use crate::model::{DocRole, Principal, SharedDocument, Space, Team};
use crate::refs::{RefKind, RefSource, StableRef};
use crate::shared_doc::{
    Actor, Applied, DocError, DocKind, DocOp, DocState, DocUpdate, PrPlan, Scope, Suggestion,
    TextEdit,
};

/// Documents one store holds.
pub const MAX_DOCS: usize = 256;
/// Rows one list answers.
pub const MAX_LIST: usize = 64;
/// The longest title, in characters.
pub const MAX_TITLE: usize = 120;
/// The longest id a call names (document, connection, update, principal), in bytes.
pub const MAX_ID: usize = 128;
/// The longest RFD repo or path a draft names, in bytes.
pub const MAX_PATH: usize = 512;

/// The team directory a call is answered against.
#[derive(Debug, Clone, Copy)]
pub struct World<'a> {
    pub teams: &'a [Team],
    pub spaces: &'a [Space],
    pub principals: &'a [Principal],
}

impl<'a> World<'a> {
    fn principal(&self, id: &str) -> Option<&'a Principal> {
        self.principals.iter().find(|p| p.id == id)
    }

    fn actor(&self, p: &'a Principal) -> Actor<'a> {
        Actor { principal: p, owner: p.owner_person_id.as_deref().and_then(|o| self.principal(o)) }
    }

    fn scope(&self, team_id: &str, space_id: &str) -> Option<Scope<'a>> {
        let team = self.teams.iter().find(|t| t.id == team_id)?;
        let space = self.spaces.iter().find(|s| s.id == space_id && s.team_id == team_id)?;
        Some(Scope { team, space })
    }

    fn name(&self, id: &str) -> String {
        self.principal(id).map_or_else(|| id.to_owned(), |p| p.display_name.clone())
    }
}

/// An RFD draft's target: its accepted suggestions land as a PR on `path` in `repo`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RfdTarget {
    pub repo: String,
    pub path: String,
}

/// A new document, attached to a thread or a session in `space_id`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NewDoc {
    pub title: String,
    pub space_id: String,
    #[serde(default)]
    pub thread_id: Option<String>,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub rfd: Option<RfdTarget>,
}

/// One thing a viewer does on a document. `update_id` (where asked) is the idempotency key: the same
/// id is the same change.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "action")]
pub enum DocAction {
    /// Read the page. With `conn_id`, join the room or renew that connection's lease.
    #[serde(rename_all = "camelCase")]
    Open {
        #[serde(default)]
        conn_id: Option<String>,
        #[serde(default)]
        lease_ms: Option<u32>,
        /// The revision the view already has: the answer leaves the body out when it is current.
        #[serde(default)]
        known_revision: Option<u64>,
    },
    #[serde(rename_all = "camelCase")]
    Leave { conn_id: String },
    #[serde(rename_all = "camelCase")]
    Propose { update_id: String, base_revision: u64, edit: TextEdit },
    #[serde(rename_all = "camelCase")]
    Accept { update_id: String, suggestion_id: String },
    #[serde(rename_all = "camelCase")]
    Reject { update_id: String, suggestion_id: String },
    #[serde(rename_all = "camelCase")]
    Withdraw { update_id: String, suggestion_id: String },
    #[serde(rename_all = "camelCase")]
    Edit { update_id: String, base_revision: u64, edit: TextEdit },
    #[serde(rename_all = "camelCase")]
    Grant { update_id: String, principal_id: String, role: DocRole },
    #[serde(rename_all = "camelCase")]
    Revoke { update_id: String, principal_id: String },
    /// Ask the owner for access.
    Request,
    /// The owner lets an asker in, with `role` (view when absent).
    #[serde(rename_all = "camelCase")]
    Approve {
        update_id: String,
        principal_id: String,
        #[serde(default)]
        role: Option<DocRole>,
    },
    #[serde(rename_all = "camelCase")]
    Decline { principal_id: String },
}

/// Why a call was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DocStoreError {
    /// No such document, or the viewer is outside its space: one answer for both.
    NotVisible,
    /// The store holds [`MAX_DOCS`] documents.
    Full,
    /// A field is empty, too long or malformed.
    Bad(&'static str),
    /// The viewer cannot create a document in that space (it needs `post`).
    CannotCreate,
    Doc(DocError),
    Room(RoomError),
}

impl DocStoreError {
    /// A stable reason for an RPC error's data.
    pub fn reason(&self) -> &'static str {
        match self {
            Self::NotVisible => "doc_not_visible",
            Self::Full => "doc_store_full",
            Self::Bad(_) => "doc_bad_param",
            Self::CannotCreate => "doc_cannot_create",
            Self::Doc(e) | Self::Room(RoomError::Doc(e)) => match e {
                DocError::NoAccess => "doc_no_access",
                DocError::NotAllowed { .. } => "doc_not_allowed",
                DocError::OwnerOnly => "doc_owner_only",
                DocError::NotAuthor => "doc_not_author",
                DocError::ActorMismatch => "doc_actor_mismatch",
                DocError::TooLarge { .. } => "doc_too_large",
                DocError::TooManyPending { .. } => "doc_too_many_suggestions",
                DocError::UnknownSuggestion => "doc_unknown_suggestion",
                DocError::SuggestionExists => "doc_suggestion_exists",
                DocError::InvalidTransition { .. } => "doc_suggestion_resolved",
                DocError::Stale { .. } => "doc_stale",
                DocError::BadEdit => "doc_bad_edit",
                DocError::DraftEditsAreSuggestions => "doc_draft_suggestions_only",
            },
            Self::Room(e) => match e {
                RoomError::NoAccess { .. } => "doc_no_access",
                RoomError::RoomFull { .. } => "doc_room_full",
                RoomError::TooManyConnections { .. } => "doc_too_many_connections",
                RoomError::ConnTaken => "doc_connection_taken",
                RoomError::UnknownConnection => "doc_unknown_connection",
                RoomError::CannotRequest => "doc_cannot_request",
                RoomError::AlreadyHasAccess => "doc_already_has_access",
                RoomError::AlreadyRequested => "doc_already_requested",
                RoomError::Declined => "doc_request_declined",
                RoomError::TooManyRequests { .. } => "doc_too_many_requests",
                RoomError::NoSuchRequest => "doc_no_such_request",
                RoomError::Doc(_) => "doc_no_access",
            },
        }
    }
}

impl fmt::Display for DocStoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Bad(what) => write!(f, "bad {what}"),
            Self::Doc(e) => write!(f, "{e}"),
            Self::Room(e) => write!(f, "{e}"),
            other => write!(f, "{other:?}"),
        }
    }
}

impl std::error::Error for DocStoreError {}

impl From<DocError> for DocStoreError {
    fn from(e: DocError) -> Self {
        Self::Doc(e)
    }
}

impl From<RoomError> for DocStoreError {
    fn from(e: RoomError) -> Self {
        Self::Room(e)
    }
}

/// One row of a document list.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DocRow {
    pub id: String,
    pub title: String,
    pub space_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    pub rfd_draft: bool,
    pub role: DocRole,
    pub revision: u64,
    pub pending: usize,
    pub viewers: usize,
}

/// A suggestion as the page shows it, with what the viewer may do to it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SuggestionRow {
    pub id: String,
    pub author_id: String,
    pub author_name: String,
    pub base_revision: u64,
    pub edit: TextEdit,
    /// The text it replaces, when it was written on the current revision.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub replaces: Option<String>,
    /// Written on an older revision: it stays pending and cannot be accepted.
    pub stale: bool,
    pub can_accept: bool,
    pub can_reject: bool,
    pub can_withdraw: bool,
}

/// What a viewer with a role sees.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DocPage {
    pub id: String,
    pub title: String,
    pub kind: DocKind,
    pub space_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    pub owner_id: String,
    pub owner_name: String,
    pub revision: u64,
    pub role: DocRole,
    /// Left out when the view named this revision as the one it has.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub body: Option<String>,
    pub is_owner: bool,
    pub can_edit: bool,
    pub can_suggest: bool,
    pub suggestions: Vec<SuggestionRow>,
    pub viewers: Vec<Viewer>,
    /// The askers, for the owner only.
    pub requests: Vec<AccessRequest>,
    /// Who holds a role besides the owner, for the owner only (each one a revoke).
    pub grants: Vec<GrantRow>,
    /// The room's events from this call (joins, leaves, disconnects, grants), for the transport.
    pub events: Vec<RoomEvent>,
    /// An accepted RFD-draft suggestion: the PR it lands through.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pr_plan: Option<PrPlan>,
}

/// One granted role on a document.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GrantRow {
    pub principal_id: String,
    pub name: String,
    pub role: DocRole,
}

/// What a viewer without a role sees: the title, and whether it may ask.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LockedPage {
    pub id: String,
    pub title: String,
    pub can_request: bool,
    pub requested: bool,
    pub events: Vec<RoomEvent>,
}

/// One call's answer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "access")]
pub enum DocAnswer {
    Open(Box<DocPage>),
    Locked(LockedPage),
}

#[derive(Debug, Clone)]
struct Entry {
    state: DocState,
    room: DocRoom,
    team_id: String,
    space_id: String,
    title: String,
}

/// Every shared document of one daemon, with its live room.
#[derive(Debug, Clone, Default)]
pub struct DocStore {
    docs: BTreeMap<String, Entry>,
    next: u64,
}

fn check_id(id: &str, what: &'static str) -> Result<(), DocStoreError> {
    if id.is_empty() || id.len() > MAX_ID || id.chars().any(char::is_control) {
        return Err(DocStoreError::Bad(what));
    }
    Ok(())
}

impl DocStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn len(&self) -> usize {
        self.docs.len()
    }

    pub fn is_empty(&self) -> bool {
        self.docs.is_empty()
    }

    /// The documents `viewer` can read, in `space_id` (or every space) and, when named, on
    /// `thread_id` or `session_id`; at most [`MAX_LIST`].
    pub fn list(
        &mut self,
        world: World<'_>,
        viewer: &Principal,
        space_id: Option<&str>,
        thread_id: Option<&str>,
        session_id: Option<&str>,
        now_ms: u64,
    ) -> Vec<DocRow> {
        let actor = world.actor(viewer);
        let mut rows = Vec::new();
        for (id, e) in &mut self.docs {
            if rows.len() >= MAX_LIST {
                break;
            }
            if space_id.is_some_and(|s| s != e.space_id)
                || thread_id.is_some_and(|t| e.state.doc.thread_id.as_deref() != Some(t))
                || session_id.is_some_and(|s| e.state.doc.session_id.as_deref() != Some(s))
            {
                continue;
            }
            let Some(scope) = world.scope(&e.team_id, &e.space_id) else { continue };
            let Some(role) = e.state.role_of(scope, actor) else { continue };
            e.room.expire(now_ms);
            rows.push(DocRow {
                id: id.clone(),
                title: e.title.clone(),
                space_id: e.space_id.clone(),
                thread_id: e.state.doc.thread_id.clone(),
                session_id: e.state.doc.session_id.clone(),
                rfd_draft: matches!(e.state.kind, DocKind::RfdDraft { .. }),
                role,
                revision: e.state.revision(),
                pending: e.state.pending_len(),
                viewers: e.room.people(),
            });
        }
        rows
    }

    /// Create a document owned by `viewer`, who needs `post` in the space; answers its page.
    pub fn create(
        &mut self,
        world: World<'_>,
        viewer: &Principal,
        new: NewDoc,
        now_ms: u64,
    ) -> Result<DocAnswer, DocStoreError> {
        let title = new.title.trim();
        if title.is_empty()
            || title.chars().count() > MAX_TITLE
            || title.chars().any(char::is_control)
        {
            return Err(DocStoreError::Bad("title"));
        }
        if new.body.len() > crate::shared_doc::MAX_DOC_BYTES {
            return Err(DocError::TooLarge {
                bytes: new.body.len(),
                max: crate::shared_doc::MAX_DOC_BYTES,
            }
            .into());
        }
        let (kind, attached) = match (&new.thread_id, &new.session_id) {
            (Some(t), None) => (RefKind::Thread, t),
            (None, Some(s)) => (RefKind::Session, s),
            _ => return Err(DocStoreError::Bad("threadId or sessionId (exactly one)")),
        };
        check_id(attached, "threadId or sessionId")?;
        let doc_kind = match new.rfd {
            None => DocKind::Shared,
            Some(RfdTarget { repo, path }) => {
                if repo.is_empty()
                    || path.is_empty()
                    || repo.len() > MAX_PATH
                    || path.len() > MAX_PATH
                {
                    return Err(DocStoreError::Bad("rfd"));
                }
                DocKind::RfdDraft { repo, path }
            }
        };
        let space =
            world.spaces.iter().find(|s| s.id == new.space_id).ok_or(DocStoreError::NotVisible)?;
        let scope = world.scope(&space.team_id, &space.id).ok_or(DocStoreError::NotVisible)?;
        let actor = world.actor(viewer);
        let grants = crate::permission::effective(viewer, actor.owner, scope.team, scope.space);
        match crate::shared_doc::role_ceiling(&grants) {
            None => return Err(DocStoreError::NotVisible),
            Some(DocRole::Edit) => {}
            Some(_) => return Err(DocStoreError::CannotCreate),
        }
        if self.docs.len() >= MAX_DOCS {
            return Err(DocStoreError::Full);
        }
        self.next += 1;
        let id = format!("doc-{}", self.next);
        let owner_ref = StableRef::new(kind, RefSource::Cmux, attached, title)
            .map_err(|_| DocStoreError::Bad("threadId or sessionId"))?;
        let doc = SharedDocument {
            id: id.clone(),
            owner_ref,
            thread_id: new.thread_id.clone(),
            session_id: new.session_id.clone(),
            revision: 0,
            sync_cursor: 0,
            roles: BTreeMap::new(),
            presence_scope: space.id.clone(),
        };
        let entry = Entry {
            state: DocState::new(doc, &viewer.id, doc_kind, new.body),
            room: DocRoom::new(),
            team_id: space.team_id.clone(),
            space_id: space.id.clone(),
            title: title.to_owned(),
        };
        self.docs.insert(id.clone(), entry);
        self.act(
            world,
            viewer,
            &id,
            DocAction::Open { conn_id: None, lease_ms: None, known_revision: None },
            now_ms,
        )
    }

    /// Apply `action` on document `id` for `viewer` and answer the page as it is after it.
    pub fn act(
        &mut self,
        world: World<'_>,
        viewer: &Principal,
        id: &str,
        action: DocAction,
        now_ms: u64,
    ) -> Result<DocAnswer, DocStoreError> {
        let e = self.docs.get_mut(id).ok_or(DocStoreError::NotVisible)?;
        let scope = world.scope(&e.team_id, &e.space_id).ok_or(DocStoreError::NotVisible)?;
        let actor = world.actor(viewer);
        // A principal outside the space never learns the document exists.
        let in_space = crate::shared_doc::role_ceiling(&crate::permission::effective(
            viewer,
            actor.owner,
            scope.team,
            scope.space,
        ))
        .is_some();
        if !in_space {
            return Err(DocStoreError::NotVisible);
        }
        let mut events = e.room.expire(now_ms);
        let mut pr_plan = None;
        let mut known = None;
        let update = |update_id: &str, op: DocOp| -> Result<DocUpdate, DocStoreError> {
            check_id(update_id, "updateId")?;
            Ok(DocUpdate { id: update_id.to_owned(), actor_id: viewer.id.clone(), op })
        };
        match action {
            DocAction::Open { conn_id, lease_ms, known_revision } => {
                known = known_revision;
                if let Some(conn_id) = conn_id {
                    check_id(&conn_id, "connId")?;
                    let lease = lease_ms.unwrap_or(crate::doc_room::DEFAULT_LEASE_MS);
                    // A join on a connection the principal already holds renews it, with its role
                    // read again.
                    match e.room.join(&e.state, scope, actor, &conn_id, lease, now_ms) {
                        Ok(ev) => events.push(ev),
                        Err(RoomError::NoAccess { .. }) => {}
                        Err(other) => return Err(other.into()),
                    }
                }
            }
            DocAction::Leave { conn_id } => {
                if e.room.conn_principal(&conn_id) == Some(viewer.id.as_str()) {
                    events.extend(e.room.leave(&conn_id));
                }
            }
            DocAction::Request => {
                events.push(e.room.request_access(&e.state, scope, viewer, now_ms)?);
            }
            DocAction::Approve { update_id, principal_id, role } => {
                check_id(&update_id, "updateId")?;
                events.extend(e.room.approve(
                    &mut e.state,
                    scope,
                    actor,
                    &update_id,
                    &principal_id,
                    role,
                )?);
            }
            DocAction::Decline { principal_id } => {
                events.push(e.room.decline(&e.state, viewer, &principal_id)?);
            }
            other => {
                let u = match other {
                    DocAction::Propose { update_id, base_revision, edit } => {
                        let suggestion_id = format!("s-{update_id}");
                        update(&update_id, DocOp::Propose { suggestion_id, base_revision, edit })?
                    }
                    DocAction::Accept { update_id, suggestion_id } => {
                        update(&update_id, DocOp::Accept { suggestion_id })?
                    }
                    DocAction::Reject { update_id, suggestion_id } => {
                        update(&update_id, DocOp::Reject { suggestion_id })?
                    }
                    DocAction::Withdraw { update_id, suggestion_id } => {
                        update(&update_id, DocOp::Withdraw { suggestion_id })?
                    }
                    DocAction::Edit { update_id, base_revision, edit } => {
                        update(&update_id, DocOp::Edit { base_revision, edit })?
                    }
                    DocAction::Grant { update_id, principal_id, role } => {
                        update(&update_id, DocOp::Grant { principal_id, role })?
                    }
                    DocAction::Revoke { update_id, principal_id } => {
                        update(&update_id, DocOp::Revoke { principal_id })?
                    }
                    _ => return Err(DocStoreError::Bad("action")),
                };
                let (applied, ev) = e.room.apply(&mut e.state, scope, actor, &u)?;
                events.extend(ev);
                if let Applied::LandsThroughPr(plan) = applied {
                    pr_plan = Some(plan);
                }
            }
        }
        Ok(page(e, world, scope, viewer, events, pr_plan, known))
    }
}

fn page(
    e: &Entry,
    world: World<'_>,
    scope: Scope<'_>,
    viewer: &Principal,
    events: Vec<RoomEvent>,
    pr_plan: Option<PrPlan>,
    known: Option<u64>,
) -> DocAnswer {
    let actor = world.actor(viewer);
    let Ok(view) = e.state.read(scope, actor) else {
        let requested = e.room.pending_requests().iter().any(|r| r.principal_id == viewer.id);
        return DocAnswer::Locked(LockedPage {
            id: e.state.doc.id.clone(),
            title: e.title.clone(),
            can_request: actor.owner.is_none() && e.room.can_request(&e.state, scope, viewer),
            requested,
            events,
        });
    };
    let is_owner = viewer.id == e.state.owner_id;
    let draft = matches!(e.state.kind, DocKind::RfdDraft { .. });
    let role = view.role;
    let row = |s: &Suggestion| {
        let stale = s.base_revision != view.revision;
        let end = s.edit.at.saturating_add(s.edit.delete);
        let replaces = (!stale).then(|| view.body.get(s.edit.at..end).map(str::to_owned)).flatten();
        SuggestionRow {
            id: s.id.clone(),
            author_id: s.author_id.clone(),
            author_name: world.name(&s.author_id),
            base_revision: s.base_revision,
            edit: s.edit.clone(),
            replaces,
            stale,
            can_accept: role >= DocRole::Edit && !stale,
            can_reject: role >= DocRole::Edit,
            can_withdraw: s.author_id == viewer.id,
        }
    };
    DocAnswer::Open(Box::new(DocPage {
        id: e.state.doc.id.clone(),
        title: e.title.clone(),
        kind: e.state.kind.clone(),
        space_id: e.space_id.clone(),
        thread_id: e.state.doc.thread_id.clone(),
        session_id: e.state.doc.session_id.clone(),
        owner_id: e.state.owner_id.clone(),
        owner_name: world.name(&e.state.owner_id),
        revision: view.revision,
        role,
        body: (known != Some(view.revision)).then(|| view.body.to_owned()),
        is_owner,
        can_edit: role >= DocRole::Edit && !draft,
        can_suggest: role >= DocRole::Suggest,
        suggestions: view.pending.iter().map(|s| row(s)).collect(),
        viewers: e.room.viewers(),
        requests: if is_owner {
            e.room.pending_requests().into_iter().cloned().collect()
        } else {
            Vec::new()
        },
        grants: if is_owner {
            let roles = e.state.doc.roles.iter().filter(|(id, _)| **id != e.state.owner_id);
            roles
                .map(|(id, role)| GrantRow {
                    principal_id: id.clone(),
                    name: world.name(id),
                    role: *role,
                })
                .collect()
        } else {
            Vec::new()
        },
        events,
        pr_plan,
    }))
}
