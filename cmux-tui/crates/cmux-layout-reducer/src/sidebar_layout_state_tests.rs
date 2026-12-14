use super::*;
use crate::sidebar_layout_engine::{
    Content, FoldId, FoldKind, Key, Layout, ListHeader, MachineKind, RollUp, Row, SectionId,
    StatusSection, TreeFold, make,
};
use crate::sidebar_layout_fold::{
    FoldRequest, InsertRequest, Insertion, Removal, RemoveRequest, Reply, Request, respond,
};
use serde_json::json;

// Every change the handle applies is checked three ways: against the rule it replaces (`respond` of the same change
// on the whole layout, with the whole section), against the rows a caller keeps by following the deltas alone (what
// the app does), and, where the shape is one `make` is known to match, against `make` of the new sections.

fn metrics() -> Metrics {
    serde_json::from_value(json!({
        "topPadding": 8.0, "bottomPadding": 12.0, "sectionHeaderHeight": 28.0, "sectionSpacing": 12.0,
        "rowHeight": 28.0, "rowHeightWithSubtitle": 44.0, "rowSpacing": 2.0, "emptySectionHeight": 28.0
    }))
    .expect("metrics")
}

fn ws(id: &str, height: f64) -> Workspace {
    serde_json::from_value(json!({"id": id, "title": id, "height": height, "machineId": "local"}))
        .expect("workspace")
}

fn group(id: &str, members: Vec<Workspace>, collapsed: bool) -> Group {
    serde_json::from_value(json!({"id": id, "name": format!("Group {id}"), "color": "green"}))
        .map(|g: Group| Group { workspaces: members, is_collapsed: collapsed, ..g })
        .expect("group")
}

fn machine(id: &str, kind: MachineKind, nodes: Vec<Node>) -> Section {
    Section {
        kind: SectionKind::Machine { id: id.to_owned(), kind },
        is_collapsed: false,
        is_host_group: false,
        draws_as_group: false,
        nodes,
    }
}

fn shell(section: &Section) -> SectionShell {
    SectionShell { kind: section.kind.clone(), node_count: section.nodes.len() }
}

/// A node as a neighbour crosses: its kind, its id and what `folds_node` reads, nothing of its members or height.
fn stub(node: &Node) -> Node {
    match node {
        Node::Workspace(w) => {
            Node::Workspace(Workspace { done: w.done, archived: w.archived, ..ws(&w.id, 0.0) })
        }
        Node::Group(g) => Node::Group(group(&g.id, Vec::new(), false)),
        Node::Item(item) => Node::Item(item.clone()),
    }
}

/// The nodes an insert at `k` sends: the one before it, and the later ones up to the first not in `pending`.
fn neighbours(section: &Section, k: usize, pending: &[usize]) -> Vec<Neighbour> {
    let mut sent = Vec::new();
    if let Some(before) = k.checked_sub(1)
        && let Some(node) = section.nodes.get(before)
    {
        sent.push(Neighbour { index: before, node: stub(node) });
    }
    let mut after = k + 1;
    while let Some(node) = section.nodes.get(after) {
        sent.push(Neighbour { index: after, node: stub(node) });
        if !pending.contains(&after) {
            break;
        }
        after += 1;
    }
    sent
}

fn seed_bytes(layout: &Layout) -> Vec<u8> {
    let mut out = Vec::new();
    bytes::put_layout(&mut out, layout);
    out
}

fn config(o: &Options) -> Vec<u8> {
    serde_json::to_vec(&Config { metrics: metrics(), options: o.clone() }).expect("config")
}

fn request(op: &Op) -> Vec<u8> {
    serde_json::to_vec(op).expect("op")
}

/// The app's side: its own rows, kept current by the deltas alone.
#[derive(Debug, Clone, PartialEq)]
struct Client {
    layout: Layout,
    token: u64,
}

impl Client {
    fn seeded(state: &mut LayoutState, layout: Layout) -> Client {
        let token = state.seed(&seed_bytes(&layout));
        assert_ne!(token, 0, "the seed was refused");
        Client { layout, token }
    }

    /// Applies a delta as the app does: replace, move, renumber, set the header.
    fn follow(&mut self, state: &LayoutState) {
        let mut r = Reader::new(state.reply());
        let at = r.u32().expect("at") as usize;
        let removed = r.u32().expect("removed") as usize;
        let inserted = r.u32().expect("inserted") as usize;
        let dy = r.f64().expect("dy");
        let total = r.f64().expect("total");
        let count = r.u32().expect("count") as usize;
        let header = r.i32().expect("header");
        let child_count = r.u32().expect("child count") as usize;
        let collapsed = r.u8().expect("collapsed") != 0;
        let renumbered = r.u32().expect("renumbered") as usize;
        let indices: Vec<(u32, i32)> = (0..renumbered)
            .map(|_| (r.u32().expect("sibling"), r.i32().expect("parent")))
            .collect();
        let rows = r.rows(inserted).expect("rows");
        assert!(r.is_empty(), "bytes after the delta");
        self.layout.rows.splice(at..at + removed, rows);
        if dy != 0.0 {
            for row in self.layout.rows.iter_mut().skip(at + inserted) {
                row.y += dy;
            }
            self.layout.total_height += dy;
        }
        for (row, (sibling, parent)) in self.layout.rows.iter_mut().skip(at + inserted).zip(indices)
        {
            row.sibling_index = sibling as usize;
            row.parent_index = usize::try_from(parent).ok();
        }
        if header >= 0 {
            let row = &mut self.layout.rows[header as usize];
            row.child_count = child_count;
            row.is_collapsed = collapsed;
        }
        assert_eq!(self.layout.rows.len(), count, "row count");
        assert_eq!(self.layout.total_height, total, "total height");
        self.token = state.token();
    }
}

fn spliced(reply: Reply) -> Option<Layout> {
    match reply {
        Reply::Layout(layout) => layout.map(|l| *l),
        other => panic!("not a layout: {other:?}"),
    }
}

/// One op through the handle, checked against `oracle` (the old rule's answer for the same change). True when it
/// applied; a refusal leaves the handle's rows and the client's as they were.
fn check(state: &mut LayoutState, client: &mut Client, op: &Op, oracle: Option<Layout>) -> bool {
    let before = client.clone();
    let outcome = state.apply(client.token, &request(op));
    match oracle {
        Some(expected) => {
            assert_eq!(outcome, Outcome::Applied, "{op:?}");
            client.follow(state);
            assert_eq!(state.layout().expect("rows").layout(), &expected, "held rows after {op:?}");
            assert_eq!(client.layout, expected, "followed rows after {op:?}");
            true
        }
        None => {
            assert_eq!(outcome, Outcome::Refused, "{op:?}");
            assert_eq!(state.token(), before.token, "a refusal changed the token");
            assert_eq!(state.layout().expect("rows").layout(), &before.layout);
            assert!(state.reply().is_empty());
            false
        }
    }
}

fn insert_op(section: &Section, k: usize, pending: &[usize], active: Option<&str>) -> Op {
    let Some(Node::Workspace(workspace)) = section.nodes.get(k) else { panic!("not a loose row") };
    Op::Insert(Box::new(InsertOp {
        section: shell(section),
        node: k,
        workspace: workspace.clone(),
        nodes: neighbours(section, k, pending),
        pending: pending.to_vec(),
        active: active.map(str::to_owned),
        keycaps: None,
    }))
}

fn insert_oracle(
    layout: &Layout,
    section: &Section,
    k: usize,
    pending: &[usize],
    o: &Options,
) -> Option<Layout> {
    let Some(Node::Workspace(workspace)) = section.nodes.get(k) else { panic!("not a loose row") };
    spliced(respond(&Request::InsertLoose(Box::new(InsertRequest {
        layout: layout.clone(),
        insertion: Insertion {
            section: section.clone(),
            node: k,
            workspace: Some(workspace.clone()),
        },
        metrics: metrics(),
        options: o.clone(),
        pending: pending.iter().copied().collect(),
        keycaps: None,
    }))))
}

fn remove_op(section: &Section, k: usize, workspace: &Workspace, active: Option<&str>) -> Op {
    Op::Remove(Box::new(RemoveOp {
        section: shell(section),
        node: k,
        // What crosses of a closed row: its id and what `folds` reads.
        workspace: Workspace {
            done: workspace.done,
            archived: workspace.archived,
            ..ws(&workspace.id, 0.0)
        },
        active: active.map(str::to_owned),
        keycaps: None,
    }))
}

fn remove_oracle(
    layout: &Layout,
    section: &Section,
    k: usize,
    workspace: &Workspace,
    o: &Options,
) -> Option<Layout> {
    spliced(respond(&Request::RemoveLoose(Box::new(RemoveRequest {
        layout: layout.clone(),
        removal: Removal { section: section.clone(), node: k, workspace: workspace.clone() },
        metrics: metrics(),
        options: o.clone(),
        keycaps: None,
    }))))
}

/// `section` as a fold sends it: the group and the groups under it.
fn fold_section(section: &Section, id: &str) -> Section {
    let nodes = section
        .nodes
        .iter()
        .filter(|n| matches!(n, Node::Group(g) if g.id == id || g.parent.as_deref() == Some(id)))
        .cloned()
        .collect();
    Section { nodes, ..section.clone() }
}

fn fold_op(section: &Section, g: &Group, collapsed: bool, active: Option<&str>) -> Op {
    Op::Fold(Box::new(FoldOp {
        group: g.clone(),
        collapsed,
        section: fold_section(section, &g.id),
        active: active.map(str::to_owned),
    }))
}

fn fold_oracle(
    layout: &Layout,
    section: &Section,
    g: &Group,
    collapsed: bool,
    o: &Options,
) -> Option<Layout> {
    spliced(respond(&Request::Fold(Box::new(FoldRequest {
        layout: layout.clone(),
        group: g.clone(),
        collapsed,
        section: section.clone(),
        metrics: metrics(),
        options: o.clone(),
    }))))
}

// MARK: - The byte form

#[test]
fn a_layout_survives_its_bytes() {
    let local = machine(
        "local",
        MachineKind::Local,
        vec![
            Node::Workspace(ws("a", 28.0)),
            Node::Group(group("g", vec![ws("g0", 44.0), ws("g1", 28.0)], false)),
            Node::Group(group("h", vec![ws("h0", 28.0)], true)),
            Node::Workspace(Workspace { done: true, ..ws("d", 28.0) }),
        ],
    );
    let remote = machine("ssh-1", MachineKind::Ssh, vec![Node::Workspace(ws("r", 28.0))]);
    let o = Options { folds_done: true, shows_sole_machine_header: true, ..Options::default() };
    let mut layout = make(&[local, remote], &metrics(), &o);
    // Every key kind and optional field, whatever `make` drew.
    let fold = FoldId {
        section: SectionId::Custom("sec".to_owned()),
        group: Some("g".to_owned()),
        kind: FoldKind::Archived,
        folder: Some("~/code".to_owned()),
    };
    let keys = [
        Key::Section(SectionId::Pinned),
        Key::EmptySection(SectionId::Custom("sec".to_owned())),
        Key::EmptyGroup("g".to_owned()),
        Key::Folder(SectionId::Machine("local".to_owned()), String::new()),
        Key::Status(StatusSection::CiFailing),
        Key::Item("item".to_owned()),
        Key::Block("sec".to_owned()),
        Key::DoneFold(fold.clone()),
        Key::ShowMore(FoldId { group: None, kind: FoldKind::Projects, folder: None, ..fold }),
        Key::ListHeader(ListHeader::Recents),
        Key::ListHeader(ListHeader::Projects),
    ];
    for (i, key) in keys.into_iter().enumerate() {
        let mut row = Row::new(key, 1000.5 + i as f64, 28.0, SectionId::Pinned);
        row.parent_index = (i % 2 == 0).then_some(i);
        row.is_last_in_group = i % 3 == 0;
        row.titles_projects = i % 4 == 0;
        row.stands_for_group = i % 5 == 0;
        row.depth = i;
        row.content = (i % 2 == 1).then(|| Content {
            tree_depth: i,
            tree_fold: [None, Some(TreeFold::Expanded), Some(TreeFold::Collapsed)][i % 3],
            roll_up: (i % 4 == 1).then_some(RollUp {
                blocked: 1,
                failed: 2,
                running: 3,
                unread: 4,
                total: 10,
            }),
        });
        layout.rows.push(row);
    }
    layout.gap_y = Some(12.5);
    layout.gap_height = 28.0;
    layout.gap_shift = 30.0;
    layout.earlier_chats_y = Some(900.0);
    let seed = seed_bytes(&layout);
    let mut reader = Reader::new(&seed);
    assert_eq!(reader.layout().as_ref(), Some(&layout));
    assert!(reader.is_empty());
    // Cut short anywhere, the bytes are refused, never read past their end.
    for end in 0..seed.len() {
        assert!(Reader::new(&seed[..end]).layout().is_none(), "{end} of {} bytes", seed.len());
    }
}

#[test]
fn a_seed_that_is_not_a_layout_holds_no_rows() {
    let mut state = LayoutState::new();
    assert_eq!(state.seed(b"not a layout"), 0);
    assert!(state.layout().is_none());
    let mut seed = seed_bytes(&make(&[], &metrics(), &Options::default()));
    assert_ne!(state.seed(&seed), 0);
    seed.push(0);
    assert_eq!(state.seed(&seed), 0, "bytes after the layout");
}

// MARK: - The wire the app writes

#[test]
fn the_ops_read_the_json_the_app_writes() {
    let insert = json!({
        "op": "insert",
        "section": {"kind": {"machine": {"id": "local", "kind": "local"}}, "nodeCount": 3},
        "node": 1,
        "workspace": {"id": "new", "done": false, "archived": false, "height": 28.0, "treeFold": "collapsed"},
        "nodes": [
            {"index": 0, "node": {"workspace": {"id": "a", "done": false, "archived": false, "height": 0}}},
            {"index": 2, "node": {"group": {"id": "g"}}},
        ],
        "pending": [],
        "active": "new",
    });
    let Op::Insert(op) = serde_json::from_value(insert).expect("insert") else {
        panic!("not an insert")
    };
    assert_eq!((op.node, op.section.node_count, op.active.as_deref()), (1, 3, Some("new")));
    assert_eq!(op.workspace.tree_fold, Some(TreeFold::Collapsed));
    assert!(
        matches!(op.nodes.as_slice(), [a, g] if a.index == 0 && matches!(g.node, Node::Group(_)))
    );
    let remove = json!({
        "op": "remove", "section": {"kind": {"machine": {"id": "ssh-1", "kind": "ssh"}}, "nodeCount": 0},
        "node": 4, "workspace": {"id": "gone", "done": true, "archived": false, "height": 0},
    });
    let Op::Remove(op) = serde_json::from_value(remove).expect("remove") else {
        panic!("not a removal")
    };
    assert_eq!((op.node, op.workspace.done, op.active.as_deref()), (4, true, None));
    let fold = json!({
        "op": "fold", "collapsed": true,
        "group": {"id": "g", "name": "G", "color": "green", "isCollapsed": false, "workspaces": [], "items": [],
                  "depth": 0, "isArchived": false},
        "section": {"kind": "pinned", "isCollapsed": false, "isHostGroup": false, "drawsAsGroup": false,
                    "nodes": [{"item": {"id": "link", "archived": false}}]},
    });
    assert!(matches!(serde_json::from_value(fold).expect("fold"), Op::Fold(op) if op.collapsed));
    let config = json!({"metrics": metrics(), "options": {"foldsDone": true, "settled": ["a"]}});
    let mut state = LayoutState::new();
    assert!(state.configure(&serde_json::to_vec(&config).expect("config")));
    assert!(!state.configure(b"{}"));
}

// MARK: - Insert, remove, move, fold, resize

fn close_nodes() -> Vec<Node> {
    let mut nodes: Vec<Node> =
        (0..10).map(|i| Node::Workspace(ws(&format!("w{i}"), 28.0))).collect();
    nodes.push(Node::Group(group("g", vec![ws("g0", 28.0), ws("g1", 44.0)], false)));
    nodes.push(Node::Workspace(ws("after", 44.0)));
    nodes.push(Node::Workspace(Workspace { done: true, ..ws("done", 28.0) }));
    nodes
}

fn started(sections: &[Section], o: &Options) -> (LayoutState, Client) {
    let mut state = LayoutState::new();
    assert!(state.configure(&config(o)));
    let client = Client::seeded(&mut state, make(sections, &metrics(), o));
    (state, client)
}

#[test]
fn an_insert_a_removal_a_move_a_fold_and_a_resize_match_make() {
    let o = Options { folds_done: true, ..Options::default() };
    let m = metrics();
    let remote = machine("ssh-1", MachineKind::Ssh, vec![Node::Workspace(ws("r0", 28.0))]);
    let mut nodes = close_nodes();
    let local = |nodes: &[Node]| machine("local", MachineKind::Local, nodes.to_vec());
    let full = |nodes: &[Node]| make(&[local(nodes), remote.clone()], &m, &o);
    let (mut state, mut client) = started(&[local(&nodes), remote.clone()], &o);

    // Insert (a create, which takes the selection): node 3.
    nodes.insert(3, Node::Workspace(ws("new", 44.0)));
    let section = local(&nodes);
    let selecting = Options { active_workspace_id: Some("new".to_owned()), ..o.clone() };
    let oracle = insert_oracle(&client.layout, &section, 3, &[], &selecting);
    assert!(check(&mut state, &mut client, &insert_op(&section, 3, &[], Some("new")), oracle));
    assert_eq!(client.layout, full(&nodes));

    // Remove (a close): node 0.
    let Node::Workspace(closed) = nodes.remove(0) else { panic!("not a loose row") };
    let section = local(&nodes);
    let oracle = remove_oracle(&client.layout, &section, 0, &closed, &o);
    assert!(check(&mut state, &mut client, &remove_op(&section, 0, &closed, None), oracle));
    assert_eq!(client.layout, full(&nodes));

    // Move: node 1 to node 8, a removal then an insert.
    let Node::Workspace(moved) = nodes.remove(1) else { panic!("not a loose row") };
    let section = local(&nodes);
    let oracle = remove_oracle(&client.layout, &section, 1, &moved, &o);
    assert!(check(&mut state, &mut client, &remove_op(&section, 1, &moved, None), oracle));
    nodes.insert(8, Node::Workspace(moved));
    let section = local(&nodes);
    let oracle = insert_oracle(&client.layout, &section, 8, &[], &o);
    assert!(check(&mut state, &mut client, &insert_op(&section, 8, &[], None), oracle));
    assert_eq!(client.layout, full(&nodes));

    // Fold and open the group.
    for collapsed in [true, false, true] {
        for node in &mut nodes {
            if let Node::Group(g) = node {
                g.is_collapsed = collapsed;
            }
        }
        let section = local(&nodes);
        let g = section
            .nodes
            .iter()
            .find_map(|n| if let Node::Group(g) = n { Some(g) } else { None })
            .expect("group");
        let oracle = fold_oracle(&client.layout, &section, g, collapsed, &o);
        assert!(check(&mut state, &mut client, &fold_op(&section, g, collapsed, None), oracle));
        assert_eq!(client.layout, full(&nodes), "collapsed={collapsed}");
    }

    // A row's new height.
    let at = client
        .layout
        .rows
        .iter()
        .position(|r| r.key == Key::Workspace("w5".to_owned()))
        .expect("row");
    assert_eq!(state.resize(client.token, at, 44.0), Outcome::Applied);
    for node in &mut nodes {
        if let Node::Workspace(w) = node
            && w.id == "w5"
        {
            w.height = 44.0;
        }
    }
    let resized = full(&nodes);
    assert_eq!(state.layout().expect("rows").layout(), &resized);
    assert_eq!(
        state.resize(client.token, at, 28.0),
        Outcome::Stale,
        "the resize answered a new token"
    );
    assert_eq!(state.resize(state.token(), resized.rows.len(), 28.0), Outcome::Refused);

    // And the rows after a resize still splice.
    client = Client { layout: resized, token: state.token() };
    nodes.insert(0, Node::Workspace(ws("first", 28.0)));
    let section = local(&nodes);
    let oracle = insert_oracle(&client.layout, &section, 0, &[], &o);
    assert!(check(&mut state, &mut client, &insert_op(&section, 0, &[], None), oracle));
    assert_eq!(client.layout, full(&nodes));
}

#[test]
fn a_refusal_changes_nothing() {
    let o = Options { folds_done: true, ..Options::default() };
    let nodes = close_nodes();
    let sections = vec![machine("local", MachineKind::Local, nodes.clone())];
    let (mut state, mut client) = started(&sections, &o);
    // A row already drawn.
    let op = insert_op(&sections[0], 0, &[], None);
    assert!(!check(&mut state, &mut client, &op, None));
    // A row that folds behind Done.
    let mut with_done = nodes.clone();
    with_done.insert(0, Node::Workspace(Workspace { done: true, ..ws("d2", 28.0) }));
    let section = machine("local", MachineKind::Local, with_done);
    let oracle = insert_oracle(&client.layout, &section, 0, &[], &o);
    assert!(oracle.is_none());
    assert!(!check(&mut state, &mut client, &insert_op(&section, 0, &[], None), oracle));
    // A neighbour the rule reads and the caller did not send: refused, not guessed.
    let mut added = nodes;
    added.insert(2, Node::Workspace(ws("n", 28.0)));
    let section = machine("local", MachineKind::Local, added);
    let Op::Insert(mut unsent) = insert_op(&section, 2, &[], None) else { panic!("not an insert") };
    unsent.nodes.clear();
    assert!(!check(&mut state, &mut client, &Op::Insert(unsent), None));
    // The same insert with its neighbours splices.
    let oracle = insert_oracle(&client.layout, &section, 2, &[], &o);
    assert!(check(&mut state, &mut client, &insert_op(&section, 2, &[], None), oracle));
    assert_eq!(state.apply(client.token, b"{\"op\":\"paint\"}"), Outcome::Invalid);
}

#[test]
fn a_stale_token_seeds_again_instead_of_answering() {
    let o = Options::default();
    let mut nodes: Vec<Node> =
        (0..6).map(|i| Node::Workspace(ws(&format!("w{i}"), 28.0))).collect();
    let section = |nodes: &[Node]| machine("local", MachineKind::Local, nodes.to_vec());
    let (mut state, mut client) = started(&[section(&nodes)], &o);
    let kept = client.clone();

    // One copy of the rows takes a change.
    nodes.insert(2, Node::Workspace(ws("n", 28.0)));
    let now = section(&nodes);
    let oracle = insert_oracle(&client.layout, &now, 2, &[], &o);
    assert!(check(&mut state, &mut client, &insert_op(&now, 2, &[], None), oracle));

    // The copy that did not (the app dropped the change, or laid the list out again): nothing is answered from the
    // other rows, and nothing changes.
    let mut other: Vec<Node> =
        (0..6).map(|i| Node::Workspace(ws(&format!("w{i}"), 28.0))).collect();
    let Node::Workspace(closed) = other.remove(4) else { panic!("not a loose row") };
    let op = remove_op(&section(&other), 4, &closed, None);
    assert_eq!(state.apply(kept.token, &request(&op)), Outcome::Stale);
    assert_eq!(state.resize(kept.token, 0, 99.0), Outcome::Stale);
    assert_eq!(state.layout().expect("rows").layout(), &client.layout);
    assert_eq!(state.token(), client.token);

    // It seeds its own rows and is answered about those.
    let mut stale = Client::seeded(&mut state, kept.layout);
    let oracle = remove_oracle(&stale.layout, &section(&other), 4, &closed, &o);
    assert!(check(&mut state, &mut stale, &op, oracle));
    assert_eq!(stale.layout, make(&[section(&other)], &metrics(), &o));
    // And now the first copy is the stale one.
    assert_eq!(state.resize(client.token, 0, 99.0), Outcome::Stale);

    // No token before a seed, none without a config, none after `clear`.
    let mut fresh = LayoutState::new();
    assert_eq!(fresh.apply(0, &request(&op)), Outcome::Stale);
    let token = fresh.seed(&seed_bytes(&stale.layout));
    assert_eq!(fresh.apply(token, &request(&op)), Outcome::Stale, "no config");
    state.clear();
    assert_eq!(state.token(), 0);
    assert_eq!(state.apply(stale.token, &request(&op)), Outcome::Stale);
}

#[test]
fn a_batch_sends_only_the_nodes_its_inserts_read() {
    let o = Options::default();
    let mut nodes: Vec<Node> =
        (0..8).map(|i| Node::Workspace(ws(&format!("w{i}"), 28.0))).collect();
    let section = |nodes: &[Node]| machine("local", MachineKind::Local, nodes.to_vec());
    let (mut state, mut client) = started(&[section(&nodes)], &o);
    // Three rows added next to each other and one further down, spliced first node first.
    for (k, id) in [(2, "n0"), (3, "n1"), (4, "n2"), (9, "n3")] {
        nodes.insert(k, Node::Workspace(ws(id, 44.0)));
    }
    let now = section(&nodes);
    let mut pending = vec![2, 3, 4, 9];
    while !pending.is_empty() {
        let k = pending.remove(0);
        let op = insert_op(&now, k, &pending, None);
        let Op::Insert(sent) = &op else { panic!("not an insert") };
        assert!(sent.nodes.len() <= pending.len() + 2, "node {k} sent {} nodes", sent.nodes.len());
        let oracle = insert_oracle(&client.layout, &now, k, &pending, &o);
        assert!(check(&mut state, &mut client, &op, oracle), "node {k}");
    }
    assert_eq!(client.layout, make(&[now], &metrics(), &o));
}

// MARK: - Random lists

/// A small deterministic generator (xorshift): the cases are the same on every run.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }

    fn below(&mut self, n: usize) -> usize {
        if n == 0 { 0 } else { (self.next() % n as u64) as usize }
    }

    fn chance(&mut self, percent: usize) -> bool {
        self.below(100) < percent
    }

    fn height(&mut self) -> f64 {
        if self.chance(30) { 44.0 } else { 28.0 }
    }
}

fn random_nodes(rng: &mut Rng, prefix: &str, serial: &mut usize) -> Vec<Node> {
    let count = 1 + rng.below(14);
    (0..count)
        .map(|_| {
            *serial += 1;
            let id = format!("{prefix}{serial}");
            if rng.chance(20) {
                let members =
                    (0..rng.below(4)).map(|i| ws(&format!("{id}-m{i}"), rng.height())).collect();
                Node::Group(group(&id, members, rng.chance(30)))
            } else {
                Node::Workspace(Workspace { done: rng.chance(10), ..ws(&id, rng.height()) })
            }
        })
        .collect()
}

#[test]
fn random_changes_match_the_rules_on_the_whole_layout() {
    let m = metrics();
    let (mut applied, mut refused) = ([0usize; 4], 0usize);
    for case in 0..300u64 {
        let mut rng = Rng(0x9E37_79B9_7F4A_7C15 ^ (case + 1).wrapping_mul(0xD1B5_4A32_D192_ED03));
        let mut serial = 0;
        let o = Options {
            folds_done: rng.chance(50),
            shows_sole_machine_header: rng.chance(50),
            flattens_machines: rng.chance(30),
            ..Options::default()
        };
        let kinds = [MachineKind::Local, MachineKind::Ssh, MachineKind::Ssh];
        let mut sections: Vec<Section> = (0..1 + rng.below(3))
            .map(|s| {
                machine(
                    &format!("m{s}"),
                    kinds[s],
                    random_nodes(&mut rng, &format!("s{s}n"), &mut serial),
                )
            })
            .collect();
        let (mut state, mut client) = started(&sections, &o);
        for step in 0..24 {
            let s = rng.below(sections.len());
            let active = rng.chance(30).then(|| format!("s{s}n{}", 1 + rng.below(serial)));
            let active = active.as_deref();
            let with_active =
                Options { active_workspace_id: active.map(str::to_owned), ..o.clone() };
            let context = format!("case {case} step {step}");
            let spliced = match rng.below(4) {
                0 => {
                    // One to three rows added in one set, spliced first node first.
                    let mut added: Vec<usize> = Vec::new();
                    for _ in 0..1 + rng.below(3) {
                        serial += 1;
                        let k = rng.below(sections[s].nodes.len() + 1);
                        let node = Workspace {
                            done: rng.chance(5),
                            ..ws(&format!("s{s}n{serial}"), rng.height())
                        };
                        sections[s].nodes.insert(k, Node::Workspace(node));
                        for a in &mut added {
                            if *a >= k {
                                *a += 1;
                            }
                        }
                        added.push(k);
                    }
                    added.sort_unstable();
                    let mut all = true;
                    while !added.is_empty() && all {
                        let k = added.remove(0);
                        let op = insert_op(&sections[s], k, &added, active);
                        let oracle =
                            insert_oracle(&client.layout, &sections[s], k, &added, &with_active);
                        all = check(&mut state, &mut client, &op, oracle);
                    }
                    all.then_some(0)
                }
                1 => {
                    let loose: Vec<usize> = (0..sections[s].nodes.len())
                        .filter(|&k| matches!(sections[s].nodes[k], Node::Workspace(_)))
                        .collect();
                    if loose.is_empty() {
                        continue;
                    }
                    let k = loose[rng.below(loose.len())];
                    let Node::Workspace(closed) = sections[s].nodes.remove(k) else { continue };
                    let op = remove_op(&sections[s], k, &closed, active);
                    let oracle =
                        remove_oracle(&client.layout, &sections[s], k, &closed, &with_active);
                    check(&mut state, &mut client, &op, oracle).then_some(1)
                }
                2 => {
                    let groups: Vec<usize> = (0..sections[s].nodes.len())
                        .filter(|&k| matches!(sections[s].nodes[k], Node::Group(_)))
                        .collect();
                    if groups.is_empty() {
                        continue;
                    }
                    let k = groups[rng.below(groups.len())];
                    let Node::Group(g) = &mut sections[s].nodes[k] else { continue };
                    g.is_collapsed = !g.is_collapsed;
                    let g = g.clone();
                    let op = fold_op(&sections[s], &g, g.is_collapsed, active);
                    let oracle =
                        fold_oracle(&client.layout, &sections[s], &g, g.is_collapsed, &with_active);
                    check(&mut state, &mut client, &op, oracle).then_some(2)
                }
                _ => {
                    // A drawn workspace row takes another height (the layout has no gap and no chat history).
                    let drawn: Vec<(usize, String)> = client
                        .layout
                        .rows
                        .iter()
                        .enumerate()
                        .filter_map(|(i, r)| {
                            if let Key::Workspace(id) = &r.key {
                                Some((i, id.clone()))
                            } else {
                                None
                            }
                        })
                        .collect();
                    if drawn.is_empty() {
                        continue;
                    }
                    let (at, id) = drawn[rng.below(drawn.len())].clone();
                    let height = if client.layout.rows[at].height == 28.0 { 44.0 } else { 28.0 };
                    assert_eq!(
                        state.resize(client.token, at, height),
                        Outcome::Applied,
                        "{context}"
                    );
                    // The app's own `resizeRow`.
                    let dy = height - client.layout.rows[at].height;
                    client.layout.rows[at].height = height;
                    for row in client.layout.rows.iter_mut().skip(at + 1) {
                        row.y += dy;
                    }
                    client.layout.total_height += dy;
                    client.token = state.token();
                    for node in sections.iter_mut().flat_map(|section| section.nodes.iter_mut()) {
                        match node {
                            Node::Workspace(w) if w.id == id => w.height = height,
                            Node::Group(g) => {
                                for w in g.workspaces.iter_mut().filter(|w| w.id == id) {
                                    w.height = height;
                                }
                            }
                            _ => {}
                        }
                    }
                    assert_eq!(state.layout().expect("rows").layout(), &client.layout, "{context}");
                    Some(3)
                }
            };
            match spliced {
                Some(kind) => applied[kind] += 1,
                None => {
                    // The app lays the list out in full and the next splice seeds.
                    refused += 1;
                    client = Client::seeded(&mut state, make(&sections, &m, &o));
                }
            }
        }
    }
    assert!(applied.iter().all(|&n| n > 50), "applied {applied:?}, refused {refused}");
    assert!(refused > 20, "applied {applied:?}, refused {refused}");
}

// MARK: - What crosses

/// `count` loose rows on one computer, a group every 50.
fn large(prefix: &str, count: usize) -> Vec<Node> {
    (0..count)
        .map(|i| {
            if i % 50 == 25 {
                let members = vec![
                    ws(&format!("{prefix}g{i}-0"), 28.0),
                    ws(&format!("{prefix}g{i}-1"), 28.0),
                ];
                Node::Group(group(&format!("{prefix}g{i}"), members, false))
            } else {
                Node::Workspace(ws(&format!("{prefix}w{i}"), 28.0))
            }
        })
        .collect()
}

#[test]
fn one_change_crosses_with_its_own_rows_at_any_size() {
    let o = Options::default();
    let mut sizes = Vec::new();
    for count in [200usize, 2_000, 15_000] {
        let mut nodes = large("", count);
        let section = |nodes: &[Node]| machine("local", MachineKind::Local, nodes.to_vec());
        let (mut state, mut client) = started(&[section(&nodes)], &o);
        let seed = seed_bytes(&client.layout);
        let rows = client.layout.rows.len();

        // An insert near the end: the request names three nodes whatever the list's size.
        let k = count - 3;
        nodes.insert(k, Node::Workspace(ws("new", 44.0)));
        let now = section(&nodes);
        let op = insert_op(&now, k, &[], Some("new"));
        let insert = request(&op).len();
        assert_eq!(state.apply(client.token, &request(&op)), Outcome::Applied);
        let mut r = Reader::new(state.reply());
        let header: Vec<u32> = (0..3).map(|_| r.u32().expect("header")).collect();
        assert_eq!(header.get(1..), Some(&[0u32, 1][..]), "one row in, none out");
        let insert_reply = state.reply().len();
        client.follow(&state);

        // A removal near the end.
        let Node::Workspace(closed) = nodes.remove(k + 1) else { panic!("not a loose row") };
        let now = section(&nodes);
        let op = remove_op(&now, k + 1, &closed, None);
        let remove = request(&op).len();
        assert_eq!(state.apply(client.token, &request(&op)), Outcome::Applied);
        let remove_reply = state.reply().len();
        client.follow(&state);

        // A fold of a group of two.
        let (g, collapsed) = now
            .nodes
            .iter()
            .rev()
            .find_map(|n| if let Node::Group(g) = n { Some((g.clone(), true)) } else { None })
            .expect("group");
        let op = fold_op(&now, &g, collapsed, None);
        let fold = request(&op).len();
        assert_eq!(state.apply(client.token, &request(&op)), Outcome::Applied);
        let fold_reply = state.reply().len();
        client.follow(&state);
        assert_eq!(state.layout().expect("rows").layout(), &client.layout);

        // The later rows of the section cross as two integers each, and only those: a change near the end of the
        // list answers a few dozen bytes at any size.
        assert!(
            insert_reply < 400 && remove_reply < 400 && fold_reply < 400,
            "{count}: {insert_reply} {remove_reply} {fold_reply}"
        );
        // A seed is about 60 bytes a row (a short id each), and no JSON.
        assert!(seed.len() < rows * 80, "{count}: {} bytes for {rows} rows", seed.len());
        sizes.push((insert, remove, fold));
    }
    // The requests grow only by the digits of a node index and of the ids.
    let (small, big) = (sizes[0], sizes[2]);
    assert!(big.0 <= small.0 + 32 && big.1 <= small.1 + 32 && big.2 <= small.2 + 32, "{sizes:?}");
    assert!(small.0 < 1_500 && small.1 < 600, "{sizes:?}");
}

#[test]
fn an_insert_at_the_top_renumbers_the_section_in_integers() {
    let o = Options::default();
    let mut nodes = large("", 2_000);
    let section = |nodes: &[Node]| machine("local", MachineKind::Local, nodes.to_vec());
    let other = machine("ssh-1", MachineKind::Ssh, large("r", 300));
    let (mut state, mut client) = started(&[section(&nodes), other.clone()], &o);
    let section_rows = client
        .layout
        .rows
        .iter()
        .filter(|r| r.section == SectionId::Machine("local".to_owned()))
        .count();
    nodes.insert(0, Node::Workspace(ws("top", 28.0)));
    let now = section(&nodes);
    let op = insert_op(&now, 0, &[], None);
    let oracle = insert_oracle(&client.layout, &now, 0, &[], &o);
    assert!(check(&mut state, &mut client, &op, oracle));
    // 45 bytes of header, 8 per later row of the section (not of the other computer's), one row.
    let reply = state.reply().len();
    assert!(
        reply > 8 * (section_rows - 2) && reply <= 45 + 8 * section_rows + 80,
        "{reply} bytes for {section_rows} section rows"
    );
    assert_eq!(client.layout, make(&[now, other], &metrics(), &o));
}
