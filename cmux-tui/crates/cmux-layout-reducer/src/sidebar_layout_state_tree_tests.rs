use super::*;
use crate::sidebar_layout_engine::{ChatHistory, Layout, MachineKind, SessionTree, make};
use crate::sidebar_layout_fold::{
    InsertRequest, Insertion, Removal, RemoveRequest, Reply, Request, respond,
};
use serde_json::json;

// The session tree (lineage nesting, on by default in the app): a root no session started and that started none is
// spliced in and out as without a tree; every other row lays the list out again. Each case runs through the JSON op
// (`sidebar_layout_fold`, the whole layout and section) and through the handle (the change's own rows, the delta
// followed by a caller's copy), and where the rule splices, both must equal `make` of the new sections, row for row.

const SIZES: [usize; 2] = [200, 15_000];

fn metrics() -> Metrics {
    serde_json::from_value(json!({
        "topPadding": 8.0, "bottomPadding": 12.0, "sectionHeaderHeight": 28.0, "sectionSpacing": 12.0,
        "rowHeight": 28.0, "rowHeightWithSubtitle": 44.0, "rowSpacing": 2.0, "emptySectionHeight": 28.0
    }))
    .expect("metrics")
}

fn ws(id: &str) -> Workspace {
    serde_json::from_value(json!({"id": id, "title": id, "height": 28.0, "machineId": "local"}))
        .expect("workspace")
}

fn section(nodes: &[Node]) -> Section {
    Section {
        kind: SectionKind::Machine { id: "local".to_owned(), kind: MachineKind::Local },
        is_collapsed: false,
        is_host_group: false,
        draws_as_group: false,
        nodes: nodes.to_vec(),
    }
}

/// `count` roots `w0`..., then two sub-sessions of every tenth root (`w3`, `w13`, ...) as the LAST nodes: their rows
/// draw under their parents, above every later root's, so a row above a splice can be a later node's.
fn list(count: usize) -> (Vec<Node>, Options) {
    let mut nodes: Vec<Node> = (0..count).map(|i| Node::Workspace(ws(&format!("w{i}")))).collect();
    let mut tree = SessionTree::default();
    for parent in (3..count).step_by(10) {
        for child in 0..2 {
            let id = format!("w{parent}-s{child}");
            tree.parents.insert(id.clone(), format!("w{parent}"));
            nodes.push(Node::Workspace(ws(&id)));
        }
    }
    (nodes, Options { session_tree: Some(tree), ..Options::default() })
}

fn spliced(reply: Reply) -> Option<Layout> {
    match reply {
        Reply::Layout(layout) => layout.map(|l| *l),
        other => panic!("not a layout: {other:?}"),
    }
}

fn stub(node: &Node) -> Node {
    match node {
        Node::Workspace(w) => {
            Node::Workspace(Workspace { done: w.done, archived: w.archived, ..ws(&w.id) })
        }
        other => other.clone(),
    }
}

/// The app's side: its own rows, kept current by the deltas alone, the earlier rows' part included.
struct Client {
    layout: Layout,
    token: u64,
    /// Rows above a change whose indices a delta moved, over every delta followed.
    earlier: usize,
}

impl Client {
    fn seeded(state: &mut LayoutState, layout: Layout) -> Client {
        let mut seed = Vec::new();
        bytes::put_layout(&mut seed, &layout);
        let token = state.seed(&seed);
        assert_ne!(token, 0, "the seed was refused");
        Client { layout, token, earlier: 0 }
    }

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
        let earlier = r.u32().expect("earlier") as usize;
        let above: Vec<(u32, u32, i32)> = (0..earlier)
            .map(|_| (r.u32().expect("at"), r.u32().expect("sibling"), r.i32().expect("parent")))
            .collect();
        assert!(r.is_empty(), "bytes after the delta");
        self.layout.rows.splice(at..at + removed, rows);
        for row in self.layout.rows.iter_mut().skip(at + inserted) {
            row.y += dy;
        }
        self.layout.total_height += dy;
        for (row, (sibling, parent)) in self.layout.rows.iter_mut().skip(at + inserted).zip(indices)
        {
            row.sibling_index = sibling as usize;
            row.parent_index = usize::try_from(parent).ok();
        }
        for (position, sibling, parent) in above {
            assert!((position as usize) < at, "an earlier row at or after the change");
            let row = &mut self.layout.rows[position as usize];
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
        self.earlier += earlier;
        self.token = state.token();
    }
}

/// One list shown both ways: the JSON op's whole layout, and the handle with a caller's copy.
struct Shown {
    nodes: Vec<Node>,
    o: Options,
    state: LayoutState,
    client: Client,
    keycaps: Option<bool>,
}

impl Shown {
    fn new(nodes: Vec<Node>, o: Options, keycaps: Option<bool>) -> Shown {
        let mut state = LayoutState::new();
        let config = Config { metrics: metrics(), options: o.clone() };
        assert!(state.configure(&serde_json::to_vec(&config).expect("config")));
        let client = Client::seeded(&mut state, make(&[section(&nodes)], &metrics(), &o));
        Shown { nodes, o, state, client, keycaps }
    }

    fn full(&self) -> Layout {
        make(&[section(&self.nodes)], &metrics(), &self.o)
    }

    /// Both answers to one change agree: spliced (the same rows, which are `make`'s) or refused (nothing changed).
    /// Whether it spliced; the handle and the copy then hold the new rows, else they are seeded with `make`'s.
    fn settle(&mut self, what: &str, json: Option<Layout>, op: &Op) -> bool {
        let before = self.client.layout.clone();
        let outcome = self.state.apply(self.client.token, &serde_json::to_vec(op).expect("op"));
        let full = self.full();
        match json {
            Some(answer) => {
                assert_eq!(answer, full, "{what}: the JSON op's rows are not make's");
                assert_eq!(
                    outcome,
                    Outcome::Applied,
                    "{what}: the handle refused what the JSON op spliced"
                );
                self.client.follow(&self.state);
                assert_eq!(self.state.layout().expect("rows").layout(), &full, "{what}: held rows");
                assert_eq!(self.client.layout, full, "{what}: followed rows");
                true
            }
            None => {
                assert_eq!(
                    outcome,
                    Outcome::Refused,
                    "{what}: the handle spliced what the JSON op refused"
                );
                assert_eq!(
                    self.state.layout().expect("rows").layout(),
                    &before,
                    "{what}: a refusal changed rows"
                );
                self.client = Client::seeded(&mut self.state, full);
                false
            }
        }
    }

    /// Adds `new` as node `k`; whether it was spliced.
    fn insert(&mut self, k: usize, new: Workspace) -> bool {
        let what = format!("insert {} at {k} of {}", new.id, self.nodes.len());
        self.nodes.insert(k, Node::Workspace(new.clone()));
        let now = section(&self.nodes);
        let json = spliced(respond(&Request::InsertLoose(Box::new(InsertRequest {
            layout: self.client.layout.clone(),
            insertion: Insertion { section: now.clone(), node: k, workspace: Some(new.clone()) },
            metrics: metrics(),
            options: self.o.clone(),
            pending: HashSet::new(),
            keycaps: self.keycaps,
        }))));
        let beside = [k.checked_sub(1), Some(k + 1)];
        let nodes = beside
            .into_iter()
            .flatten()
            .filter_map(|i| now.nodes.get(i).map(|n| Neighbour { index: i, node: stub(n) }))
            .collect();
        let op = Op::Insert(Box::new(InsertOp {
            section: SectionShell { kind: now.kind.clone(), node_count: now.nodes.len() },
            node: k,
            workspace: new,
            nodes,
            pending: Vec::new(),
            active: None,
            keycaps: self.keycaps,
        }));
        self.settle(&what, json, &op)
    }

    /// Closes node `k`; whether it was spliced.
    fn remove(&mut self, k: usize) -> bool {
        let Node::Workspace(closed) = self.nodes.remove(k) else { panic!("not a loose row") };
        let what = format!("close {} at {k} of {}", closed.id, self.nodes.len() + 1);
        let now = section(&self.nodes);
        let json = spliced(respond(&Request::RemoveLoose(Box::new(RemoveRequest {
            layout: self.client.layout.clone(),
            removal: Removal { section: now.clone(), node: k, workspace: closed.clone() },
            metrics: metrics(),
            options: self.o.clone(),
            keycaps: self.keycaps,
        }))));
        let op = Op::Remove(Box::new(RemoveOp {
            section: SectionShell { kind: now.kind.clone(), node_count: now.nodes.len() },
            node: k,
            workspace: Workspace { done: closed.done, archived: closed.archived, ..ws(&closed.id) },
            active: None,
            keycaps: self.keycaps,
        }));
        self.settle(&what, json, &op)
    }

    fn node(&self, id: &str) -> usize {
        self.nodes
            .iter()
            .position(|n| matches!(n, Node::Workspace(w) if w.id == id))
            .unwrap_or_else(|| panic!("no node {id}"))
    }
}

#[test]
fn a_root_is_spliced_in_and_out_under_the_session_tree() {
    for count in SIZES {
        let (nodes, o) = list(count);
        let mut shown = Shown::new(nodes, o, Some(false));
        // Before a root, first, in the middle and near the end: the row stands right before that root's.
        for (n, k) in [0, 1, count / 2, count - 1].into_iter().enumerate() {
            assert!(
                shown.insert(k, ws(&format!("new{n}"))),
                "rows {count}: a root at {k} laid the list out"
            );
        }
        // Rows above those splices are later nodes' (the sub-sessions): the delta moved their indices too.
        assert!(shown.client.earlier > 0, "rows {count}: no earlier row was renumbered");
        // The last node, after a root that draws nothing under it.
        let Some(Node::Workspace(last)) = shown.nodes.last().cloned() else {
            panic!("no last node")
        };
        let tree = shown.o.session_tree.as_mut().expect("tree");
        tree.parents.remove(&last.id);
        let o = shown.o.clone();
        let mut shown = Shown::new(shown.nodes, o, Some(false));
        let end = shown.nodes.len();
        assert!(shown.insert(end, ws("tail")), "rows {count}: the last root laid the list out");
        // A close of a root with no sub-session: first, in the middle, one spliced in, the last.
        let moved = shown.client.earlier;
        for id in ["w0", &format!("w{}", count / 2 + 1), "new1", "tail"] {
            let k = shown.node(id);
            assert!(shown.remove(k), "rows {count}: closing {id} laid the list out");
        }
        assert!(shown.client.earlier > moved, "rows {count}: a close renumbered no earlier row");
    }
}

#[test]
fn a_row_in_a_lineage_lays_the_list_out_again() {
    for count in SIZES {
        // A new row a listed session started.
        let (nodes, mut o) = list(count);
        o.session_tree.as_mut().expect("tree").parents.insert("child".to_owned(), "w0".to_owned());
        let mut shown = Shown::new(nodes, o, Some(false));
        assert!(!shown.insert(5, ws("child")), "rows {count}: a sub-session was spliced in");
        assert_eq!(shown.client.layout, shown.full());

        // A new row that started a listed session.
        let (nodes, mut o) = list(count);
        o.session_tree.as_mut().expect("tree").parents.insert("w8".to_owned(), "parent".to_owned());
        let mut shown = Shown::new(nodes, o, Some(false));
        assert!(!shown.insert(5, ws("parent")), "rows {count}: a parent was spliced in");

        // The last node after a root with a sub-session under it, and right before a sub-session's node.
        let (nodes, o) = list(count);
        let mut shown = Shown::new(nodes, o, Some(false));
        let end = shown.nodes.len();
        assert!(!shown.insert(end, ws("after-a-sub-session")), "rows {count}");
        assert!(!shown.insert(count, ws("before-a-sub-session")), "rows {count}");

        // A close that changes its parent's child count (a sub-session), and a close of a root with sub-sessions.
        let (nodes, o) = list(count);
        let mut shown = Shown::new(nodes, o, Some(false));
        let child = shown.node("w3-s0");
        assert!(!shown.remove(child), "rows {count}: a sub-session's close was spliced");
        let (nodes, o) = list(count);
        let mut shown = Shown::new(nodes, o, Some(false));
        let parent = shown.node("w13");
        assert!(!shown.remove(parent), "rows {count}: a parent's close was spliced");
    }
}

#[test]
fn keycaps_and_the_chat_history_lay_the_list_out_again() {
    for count in SIZES {
        // Not said: the caller cannot follow the earlier rows, and the rule does not guess.
        let (nodes, o) = list(count);
        let mut shown = Shown::new(nodes, o, None);
        assert!(!shown.insert(1, ws("new")), "rows {count}: keycaps unknown was spliced");
        assert!(!shown.remove(0), "rows {count}: keycaps unknown was spliced");
        // Shown: a new row renumbers them.
        let (nodes, o) = list(count);
        let mut shown = Shown::new(nodes, o, Some(true));
        assert!(!shown.insert(1, ws("new")), "rows {count}: a row was spliced under keycaps");
        assert!(!shown.remove(0), "rows {count}: a row was spliced under keycaps");
        // A chat history: a new row moves it.
        let (nodes, mut o) = list(count);
        o.chat_history = Some(ChatHistory::default());
        let mut shown = Shown::new(nodes, o, Some(false));
        assert!(
            !shown.insert(1, ws("new")),
            "rows {count}: a row was spliced beside the chat history"
        );
        assert!(!shown.remove(0), "rows {count}: a row was spliced beside the chat history");
    }
}

#[test]
fn without_a_tree_keycaps_change_nothing_but_the_earlier_part() {
    // No session tree: the rule is as it was whatever `keycaps` says, and a caller that says gets an empty part.
    for keycaps in [None, Some(false), Some(true)] {
        let nodes: Vec<Node> = (0..20).map(|i| Node::Workspace(ws(&format!("w{i}")))).collect();
        let (mut state, o) = (LayoutState::new(), Options::default());
        let config = Config { metrics: metrics(), options: o.clone() };
        assert!(state.configure(&serde_json::to_vec(&config).expect("config")));
        let mut seed = Vec::new();
        bytes::put_layout(&mut seed, &make(&[section(&nodes)], &metrics(), &o));
        let token = state.seed(&seed);
        let op = json!({
            "op": "remove", "node": 4, "keycaps": keycaps,
            "section": {"kind": {"machine": {"id": "local", "kind": "local"}}, "nodeCount": 19},
            "workspace": {"id": "w4", "height": 0},
        });
        assert_eq!(state.apply(token, &serde_json::to_vec(&op).expect("op")), Outcome::Applied);
        let mut after = nodes.clone();
        after.remove(4);
        assert_eq!(
            state.layout().expect("rows").layout(),
            &make(&[section(&after)], &metrics(), &o)
        );
        // 45 bytes of delta and 15 later rows' indices; then the earlier part's count, 0, only when asked.
        let part = if keycaps.is_some() { 4 } else { 0 };
        assert_eq!(state.reply().len(), 45 + 15 * 8 + part, "keycaps {keycaps:?}");
        assert!(state.reply().ends_with(&[0, 0, 0, 0][..part]));
    }
}

/// A small deterministic generator (xorshift): the cases are the same on every run.
struct Rng(u64);

impl Rng {
    fn below(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        if n == 0 { 0 } else { (self.0 % n as u64) as usize }
    }
}

/// Random lineages (parents before and after their sub-sessions in node order, chains, folded parents, started rows
/// hidden, a parent that is not listed) and random creates and closes: wherever the rule splices, `settle` holds the rows to `make`'s.
#[test]
fn random_lineages_splice_as_make_lays_them_out() {
    let (mut spliced, mut refused) = (0usize, 0usize);
    for case in 0..400u64 {
        let mut rng = Rng(0x9E37_79B9_7F4A_7C15 ^ (case + 1).wrapping_mul(0xD1B5_4A32_D192_ED03));
        let count = 2 + rng.below(24);
        let nodes: Vec<Node> = (0..count).map(|i| Node::Workspace(ws(&format!("w{i}")))).collect();
        let mut tree = SessionTree::default();
        for i in 0..count {
            match rng.below(10) {
                0..=2 => {
                    let parent = rng.below(count);
                    // No cycles: a session's parent has a smaller number, wherever its node is.
                    if parent < i {
                        tree.parents.insert(format!("w{i}"), format!("w{parent}"));
                    }
                }
                3 => {
                    tree.parents.insert(format!("w{i}"), "gone".to_owned());
                }
                _ => {}
            }
            if rng.below(8) == 0 {
                tree.collapsed.insert(format!("w{i}"));
            }
        }
        tree.folds_deep = rng.below(4) == 0;
        tree.hides_started = rng.below(3) == 0;
        // Node order is not lineage order: shuffle.
        let mut nodes = nodes;
        for i in (1..nodes.len()).rev() {
            nodes.swap(i, rng.below(i + 1));
        }
        let o = Options { session_tree: Some(tree), ..Options::default() };
        let mut shown = Shown::new(nodes, o, Some(false));
        for step in 0..12 {
            let applied = if rng.below(2) == 0 || shown.nodes.len() < 2 {
                let k = rng.below(shown.nodes.len() + 1);
                shown.insert(k, ws(&format!("n{case}-{step}")))
            } else {
                let k = rng.below(shown.nodes.len());
                shown.remove(k)
            };
            if applied {
                spliced += 1;
            } else {
                refused += 1;
            }
        }
    }
    assert!(spliced > 500 && refused > 500, "spliced {spliced}, refused {refused}");
}
