//! RFD 0170 phase 3: the daemon's document store and the page the shared-document view draws.

mod common;

use cmux_team_messaging::doc_store::{
    DocAction, DocAnswer, DocPage, DocStore, DocStoreError, LockedPage, MAX_DOCS, NewDoc,
    RfdTarget, World,
};
use cmux_team_messaging::model::DocRole;
use cmux_team_messaging::shared_doc::TextEdit;
use cmux_team_messaging::{Bridge, Capability, Grants, Principal, Space, Team};

use common::*;

struct Fixture {
    teams: Vec<Team>,
    spaces: Vec<Space>,
    principals: Vec<Principal>,
}

impl Fixture {
    fn new() -> Self {
        let read_only = Grants::of(&[Capability::Read]);
        Self {
            teams: vec![team(Grants::all())],
            spaces: vec![space(&["owner", "ed", "sug", "ro", "ask", "bot", "slack"])],
            principals: vec![
                person("owner", Grants::all()),
                person("ed", Grants::all()),
                person("sug", Grants::all()),
                person("ro", read_only),
                person("ask", Grants::all()),
                person("out", Grants::all()),
                agent("bot", "owner", Grants::all()),
                bridged("slack", Bridge::Slack),
            ],
        }
    }
    fn world(&self) -> World<'_> {
        World { teams: &self.teams, spaces: &self.spaces, principals: &self.principals }
    }
    fn p(&self, id: &str) -> &Principal {
        self.principals.iter().find(|p| p.id == id).expect("fixture principal")
    }
}

fn new_doc(body: &str) -> NewDoc {
    NewDoc {
        title: "Plan".into(),
        space_id: "space-1".into(),
        thread_id: Some("thread-1".into()),
        session_id: None,
        body: body.into(),
        rfd: None,
    }
}

fn open(a: Result<DocAnswer, DocStoreError>) -> DocPage {
    match a {
        Ok(DocAnswer::Open(p)) => *p,
        other => panic!("expected an open page, got {other:?}"),
    }
}

fn locked(a: Result<DocAnswer, DocStoreError>) -> LockedPage {
    match a {
        Ok(DocAnswer::Locked(p)) => p,
        other => panic!("expected a locked page, got {other:?}"),
    }
}

fn view(conn: Option<&str>) -> DocAction {
    DocAction::Open { conn_id: conn.map(str::to_owned), lease_ms: None, known_revision: None }
}

fn grant(id: &str, who: &str, role: DocRole) -> DocAction {
    DocAction::Grant { update_id: id.into(), principal_id: who.into(), role }
}

/// A store with doc-1 by `owner`, `ed` editing and `sug`, `ro` suggesting.
fn seeded(f: &Fixture) -> (DocStore, String) {
    let mut s = DocStore::new();
    let page = open(s.create(f.world(), f.p("owner"), new_doc("hello world"), 0));
    assert!(page.is_owner && page.can_edit && page.role == DocRole::Edit);
    for (i, (who, role)) in
        [("ed", DocRole::Edit), ("sug", DocRole::Suggest), ("ro", DocRole::Suggest)]
            .iter()
            .enumerate()
    {
        open(s.act(f.world(), f.p("owner"), &page.id, grant(&format!("g{i}"), who, *role), 0));
    }
    (s, page.id)
}

#[test]
fn the_page_carries_each_roles_actions() {
    let f = Fixture::new();
    let (mut s, id) = seeded(&f);
    let sug = open(s.act(f.world(), f.p("sug"), &id, view(None), 0));
    assert_eq!(sug.role, DocRole::Suggest);
    assert!(!sug.can_edit && sug.can_suggest && !sug.is_owner);
    assert!(sug.requests.is_empty());
    // `ro` holds suggest on the document, but its grants in the space cap it at view.
    let ro = open(s.act(f.world(), f.p("ro"), &id, view(None), 0));
    assert_eq!(ro.role, DocRole::View);
    assert!(!ro.can_suggest);

    let edit = TextEdit { at: 0, delete: 5, insert: "howdy".into() };
    let proposed = open(s.act(
        f.world(),
        f.p("sug"),
        &id,
        DocAction::Propose { update_id: "u1".into(), base_revision: 0, edit },
        1,
    ));
    let row = &proposed.suggestions[0];
    assert_eq!(row.replaces.as_deref(), Some("hello"));
    assert!(row.can_withdraw && !row.can_accept && !row.stale);
    assert_eq!(row.author_name, "sug");

    let by_ed = open(s.act(f.world(), f.p("ed"), &id, view(None), 2));
    let row = &by_ed.suggestions[0];
    assert!(row.can_accept && row.can_reject && !row.can_withdraw);
    let accepted = open(s.act(
        f.world(),
        f.p("ed"),
        &id,
        DocAction::Accept { update_id: "u2".into(), suggestion_id: row.id.clone() },
        3,
    ));
    assert_eq!(accepted.body.as_deref(), Some("howdy world"));
    assert_eq!(accepted.revision, 1);
    assert!(accepted.suggestions.is_empty());
}

#[test]
fn a_replayed_update_is_the_same_change() {
    let f = Fixture::new();
    let (mut s, id) = seeded(&f);
    let edit = || DocAction::Edit {
        update_id: "e1".into(),
        base_revision: 0,
        edit: TextEdit { at: 0, delete: 0, insert: "> ".into() },
    };
    let once = open(s.act(f.world(), f.p("ed"), &id, edit(), 0));
    let twice = open(s.act(f.world(), f.p("ed"), &id, edit(), 0));
    assert_eq!(once.revision, 1);
    assert_eq!(twice.revision, 1);
    assert_eq!(twice.body.as_deref(), Some("> hello world"));
}

#[test]
fn a_known_revision_leaves_the_body_out() {
    let f = Fixture::new();
    let (mut s, id) = seeded(&f);
    let again = DocAction::Open { conn_id: None, lease_ms: None, known_revision: Some(0) };
    assert_eq!(open(s.act(f.world(), f.p("ed"), &id, again, 0)).body, None);
    let stale = DocAction::Open { conn_id: None, lease_ms: None, known_revision: Some(7) };
    assert!(open(s.act(f.world(), f.p("ed"), &id, stale, 0)).body.is_some());
}

#[test]
fn presence_is_a_lease_and_revoke_locks_the_next_open() {
    let f = Fixture::new();
    let (mut s, id) = seeded(&f);
    let page = open(s.act(f.world(), f.p("ed"), &id, view(Some("ed-1")), 0));
    assert_eq!(page.viewers.len(), 1);
    assert_eq!(page.viewers[0].principal_id, "ed");
    // Renewed inside the lease, it stays; another principal cannot take the connection id.
    open(s.act(f.world(), f.p("ed"), &id, view(Some("ed-1")), 20_000));
    let taken = s.act(f.world(), f.p("sug"), &id, view(Some("ed-1")), 20_000);
    assert_eq!(taken.err().map(|e| e.reason()), Some("doc_connection_taken"));
    // Nor end it.
    let left = open(s.act(
        f.world(),
        f.p("sug"),
        &id,
        DocAction::Leave { conn_id: "ed-1".into() },
        20_000,
    ));
    assert_eq!(left.viewers.len(), 1);

    let revoked = open(s.act(
        f.world(),
        f.p("owner"),
        &id,
        DocAction::Revoke { update_id: "r1".into(), principal_id: "ed".into() },
        21_000,
    ));
    assert!(revoked.viewers.is_empty(), "{revoked:?}");
    assert!(
        revoked.events.iter().any(|e| format!("{e:?}").contains("Disconnect")),
        "{:?}",
        revoked.events
    );
    // Still in the space, with no role now: it may ask again.
    let after = locked(s.act(f.world(), f.p("ed"), &id, view(Some("ed-1")), 22_000));
    assert!(after.can_request);

    // A lease nobody renews lapses on the next call.
    open(s.act(f.world(), f.p("sug"), &id, view(Some("sug-1")), 30_000));
    let later = open(s.act(f.world(), f.p("owner"), &id, view(None), 61_000));
    assert!(later.viewers.is_empty(), "{later:?}");
}

#[test]
fn access_requests_reach_the_owner_only() {
    let f = Fixture::new();
    let (mut s, id) = seeded(&f);
    let page = locked(s.act(f.world(), f.p("ask"), &id, view(None), 0));
    assert!(page.can_request && !page.requested);
    let asked = locked(s.act(f.world(), f.p("ask"), &id, DocAction::Request, 1));
    assert!(asked.requested && !asked.can_request);
    let again = s.act(f.world(), f.p("ask"), &id, DocAction::Request, 2);
    assert_eq!(again.err().map(|e| e.reason()), Some("doc_already_requested"));

    assert!(open(s.act(f.world(), f.p("ed"), &id, view(None), 3)).requests.is_empty());
    let owner = open(s.act(f.world(), f.p("owner"), &id, view(None), 3));
    assert_eq!(owner.requests.len(), 1);
    assert_eq!(owner.requests[0].principal_id, "ask");
    let not_owner = s.act(
        f.world(),
        f.p("ed"),
        &id,
        DocAction::Approve { update_id: "a0".into(), principal_id: "ask".into(), role: None },
        4,
    );
    assert_eq!(not_owner.err().map(|e| e.reason()), Some("doc_owner_only"));
    let approved = open(s.act(
        f.world(),
        f.p("owner"),
        &id,
        DocAction::Approve { update_id: "a1".into(), principal_id: "ask".into(), role: None },
        5,
    ));
    assert!(approved.requests.is_empty());
    assert!(approved.grants.iter().any(|g| g.principal_id == "ask" && g.role == DocRole::View));
    assert!(approved.grants.iter().all(|g| g.principal_id != "owner"), "the owner is not a grant");
    assert!(open(s.act(f.world(), f.p("ed"), &id, view(None), 5)).grants.is_empty(), "owner only");
    assert_eq!(open(s.act(f.world(), f.p("ask"), &id, view(None), 6)).role, DocRole::View);
}

#[test]
fn declined_agents_and_bridges_cannot_ask() {
    let f = Fixture::new();
    let mut s = DocStore::new();
    let id = open(s.create(f.world(), f.p("owner"), new_doc("x"), 0)).id;
    locked(s.act(f.world(), f.p("ask"), &id, DocAction::Request, 0));
    let owner = open(s.act(
        f.world(),
        f.p("owner"),
        &id,
        DocAction::Decline { principal_id: "ask".into() },
        1,
    ));
    assert!(owner.requests.is_empty(), "a declined request leaves the owner's list");
    let page = locked(s.act(f.world(), f.p("ask"), &id, view(None), 2));
    assert!(!page.can_request);
    let again = s.act(f.world(), f.p("ask"), &id, DocAction::Request, 3);
    assert_eq!(again.err().map(|e| e.reason()), Some("doc_request_declined"));
    // A bridged principal either never sees the document (no read in the space) or sees it locked
    // with no way to ask; it never gets the text.
    for who in ["slack"] {
        match s.act(f.world(), f.p(who), &id, view(None), 4) {
            Ok(DocAnswer::Locked(page)) => assert!(!page.can_request, "{who}"),
            Err(e) => assert_eq!(e.reason(), "doc_not_visible", "{who}"),
            other => panic!("{who}: expected no text, got {other:?}"),
        }
        let ask = s.act(f.world(), f.p(who), &id, DocAction::Request, 5);
        assert!(ask.is_err(), "{who} cannot ask");
    }
    // The owner's agent holds no role until granted one, then reads with it (capped by the owner's).
    locked(s.act(f.world(), f.p("bot"), &id, view(None), 5));
    let grant = DocAction::Grant {
        update_id: "u-bot".into(),
        principal_id: "bot".into(),
        role: DocRole::Edit,
    };
    open(s.act(f.world(), f.p("owner"), &id, grant, 6));
    assert_eq!(open(s.act(f.world(), f.p("bot"), &id, view(None), 7)).role, DocRole::Edit);
}

#[test]
fn outside_the_space_the_document_does_not_exist() {
    let f = Fixture::new();
    let (mut s, id) = seeded(&f);
    let out = s.act(f.world(), f.p("out"), &id, view(None), 0);
    assert_eq!(out.err().map(|e| e.reason()), Some("doc_not_visible"));
    let missing = s.act(f.world(), f.p("ed"), "doc-999", view(None), 0);
    assert_eq!(missing.err().map(|e| e.reason()), Some("doc_not_visible"));
    assert!(s.list(f.world(), f.p("out"), None, None, None, 0).is_empty());
    assert!(s.list(f.world(), f.p("ask"), None, None, None, 0).is_empty(), "no role, no row");
    let rows = s.list(f.world(), f.p("sug"), Some("space-1"), Some("thread-1"), None, 0);
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].role, DocRole::Suggest);
    assert!(s.list(f.world(), f.p("sug"), None, Some("thread-2"), None, 0).is_empty());
}

#[test]
fn creating_needs_post_a_title_and_one_attachment() {
    let f = Fixture::new();
    let mut s = DocStore::new();
    let ro = s.create(f.world(), f.p("ro"), new_doc(""), 0);
    assert_eq!(ro.err().map(|e| e.reason()), Some("doc_cannot_create"));
    let out = s.create(f.world(), f.p("out"), new_doc(""), 0);
    assert_eq!(out.err().map(|e| e.reason()), Some("doc_not_visible"));
    let untitled = s.create(f.world(), f.p("ed"), NewDoc { title: "  ".into(), ..new_doc("") }, 0);
    assert_eq!(untitled.err().map(|e| e.reason()), Some("doc_bad_param"));
    let both = NewDoc { session_id: Some("s1".into()), ..new_doc("") };
    assert_eq!(
        s.create(f.world(), f.p("ed"), both, 0).err().map(|e| e.reason()),
        Some("doc_bad_param")
    );
    for _ in 0..MAX_DOCS {
        open(s.create(f.world(), f.p("ed"), new_doc(""), 0));
    }
    let full = s.create(f.world(), f.p("ed"), new_doc(""), 0);
    assert_eq!(full.err().map(|e| e.reason()), Some("doc_store_full"));
}

#[test]
fn an_rfd_draft_takes_suggestions_and_lands_through_a_pr() {
    let f = Fixture::new();
    let mut s = DocStore::new();
    let rfd = RfdTarget { repo: "cmuxterm-hq".into(), path: "docs/rfd/0170.md".into() };
    let page =
        open(s.create(f.world(), f.p("owner"), NewDoc { rfd: Some(rfd), ..new_doc("draft") }, 0));
    assert!(!page.can_edit && page.can_suggest, "{page:?}");
    let edit = TextEdit { at: 5, delete: 0, insert: " two".into() };
    let direct = s.act(
        f.world(),
        f.p("owner"),
        &page.id,
        DocAction::Edit { update_id: "e".into(), base_revision: 0, edit: edit.clone() },
        0,
    );
    assert_eq!(direct.err().map(|e| e.reason()), Some("doc_draft_suggestions_only"));
    let proposed = open(s.act(
        f.world(),
        f.p("owner"),
        &page.id,
        DocAction::Propose { update_id: "p".into(), base_revision: 0, edit },
        0,
    ));
    let accepted = open(s.act(
        f.world(),
        f.p("owner"),
        &page.id,
        DocAction::Accept {
            update_id: "a".into(),
            suggestion_id: proposed.suggestions[0].id.clone(),
        },
        0,
    ));
    let plan = accepted.pr_plan.expect("an accepted draft suggestion opens a PR");
    assert_eq!(plan.path, "docs/rfd/0170.md");
    assert_eq!(accepted.body.as_deref(), Some("draft two"));
}

#[test]
fn a_stale_suggestion_shows_stale_and_cannot_be_accepted() {
    let f = Fixture::new();
    let (mut s, id) = seeded(&f);
    let edit = TextEdit { at: 0, delete: 0, insert: "A".into() };
    open(s.act(
        f.world(),
        f.p("sug"),
        &id,
        DocAction::Propose { update_id: "p".into(), base_revision: 0, edit: edit.clone() },
        0,
    ));
    open(s.act(
        f.world(),
        f.p("ed"),
        &id,
        DocAction::Edit { update_id: "e".into(), base_revision: 0, edit },
        0,
    ));
    let page = open(s.act(f.world(), f.p("ed"), &id, view(None), 0));
    let row = &page.suggestions[0];
    assert!(row.stale && !row.can_accept && row.can_reject && row.replaces.is_none());
}
