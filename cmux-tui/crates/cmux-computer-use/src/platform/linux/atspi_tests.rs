//! Deterministic call-count and tree behavior checks for the AT-SPI walk.

use super::*;
use std::cell::RefCell;

#[derive(Default)]
struct Fixture {
    states: HashMap<Obj, u64>,
    children: HashMap<Obj, Vec<Obj>>,
    state_reads: RefCell<Vec<Obj>>,
    described: RefCell<Vec<Obj>>,
    child_reads: RefCell<Vec<Obj>>,
    count_reads: RefCell<Vec<Obj>>,
}

fn obj(n: usize) -> Obj {
    Obj { bus: ":1.42".into(), path: format!("/node/{n}") }
}

const SHOWING: u64 = 1 << ST_SHOWING;
const ENABLED: u64 = 1 << ST_ENABLED;
const FOCUSABLE: u64 = 1 << ST_FOCUSABLE;
const FOCUSED: u64 = 1 << ST_FOCUSED;

impl TreeSource for Fixture {
    fn states(&self, obj: &Obj) -> u64 {
        self.state_reads.borrow_mut().push(obj.clone());
        self.states.get(obj).copied().unwrap_or_default()
    }

    fn describe(&self, obj: &Obj, _: Coords) -> Element {
        self.described.borrow_mut().push(obj.clone());
        let id = obj.id();
        Element {
            identity: Some(crate::observe::hash_identity(&id)),
            id,
            role: "button".into(),
            actions: vec!["press".into()],
            ..Element::default()
        }
    }

    fn children(&self, obj: &Obj) -> DResult<Vec<Obj>> {
        self.child_reads.borrow_mut().push(obj.clone());
        Ok(self.children.get(obj).cloned().unwrap_or_default())
    }

    fn child_count(&self, obj: &Obj) -> i32 {
        self.count_reads.borrow_mut().push(obj.clone());
        self.children.get(obj).map_or(0, |kids| kids.len() as i32)
    }
}

impl Fixture {
    fn read(&self, root: &Obj, options: TreeOptions) -> (Element, Walk) {
        let mut walk = Walk {
            issued: HashSet::new(),
            count: 0,
            truncated: false,
            options,
            coords: Coords::None,
        };
        let tree = walk.node(self, root, 0, self.states(root));
        (tree, walk)
    }
}

#[test]
fn atspi_large_tree_reads_state_once_per_candidate() {
    let root = obj(0);
    let mut fixture = Fixture::default();
    let children: Vec<_> = (1..=1200).map(obj).collect();
    for (i, child) in children.iter().enumerate() {
        let state = if i % 6 == 0 { 0 } else { SHOWING | ENABLED };
        fixture.states.insert(child.clone(), state);
    }
    fixture.children.insert(root.clone(), children.clone());
    let (tree, walk) = fixture.read(&root, TreeOptions::default());
    let visible: Vec<_> = children
        .iter()
        .enumerate()
        .filter(|(i, _)| i % 6 != 0)
        .map(|(_, child)| child.id())
        .collect();
    assert_eq!(tree.children.iter().map(|el| el.id.clone()).collect::<Vec<_>>(), visible);
    assert_eq!(walk.count, 1001);
    assert_eq!(walk.issued.len(), 1001);
    assert!(!walk.truncated);
    assert_eq!(fixture.state_reads.borrow().len(), 1201);
    assert_eq!(fixture.described.borrow().len(), 1001);
    assert_eq!(fixture.state_reads.borrow().iter().collect::<HashSet<_>>().len(), 1201);
    assert!(visible.iter().all(|id| walk.issued.contains(id)));
    assert!(!walk.issued.contains(&obj(1).id()));
}

#[test]
fn atspi_walk_rereads_state_and_replaces_issued_ids() {
    let root = obj(0);
    let one = obj(1);
    let two = obj(2);
    let mut fixture = Fixture::default();
    fixture.children.insert(root.clone(), vec![one.clone(), two.clone()]);
    fixture.states.insert(one.clone(), SHOWING | FOCUSABLE | FOCUSED);
    fixture.states.insert(two.clone(), SHOWING | ENABLED);
    let (first, first_walk) = fixture.read(&root, TreeOptions::default());
    let first_one = first.children.iter().find(|el| el.id == one.id());
    assert!(
        first_one
            .is_some_and(|el| { el.focused && el.disabled && el.actions == ["press", "focus"] })
    );
    fixture.states.insert(one.clone(), SHOWING | ENABLED);
    fixture.states.insert(two.clone(), 0);
    fixture.state_reads.borrow_mut().clear();
    let (second, second_walk) = fixture.read(&root, TreeOptions::default());
    assert_eq!(second.children.len(), 1);
    assert!(second.children.first().is_some_and(|el| {
        el.id == one.id() && !el.focused && !el.disabled && el.actions == ["press"]
    }));
    assert_eq!(
        first_one.and_then(|el| el.identity),
        second.children.first().and_then(|el| el.identity)
    );
    assert!(first_walk.issued.contains(&two.id()));
    assert!(!second_walk.issued.contains(&two.id()));
    assert_eq!(*fixture.state_reads.borrow(), vec![root, one, two]);
}

#[test]
fn atspi_walk_respects_depth_and_node_budgets() {
    let root = obj(0);
    let one = obj(1);
    let two = obj(2);
    let hidden = obj(3);
    let descendant = obj(4);
    let mut fixture = Fixture::default();
    fixture.children.insert(root.clone(), vec![hidden.clone(), one.clone(), two.clone()]);
    fixture.children.insert(one.clone(), vec![descendant.clone()]);
    fixture.children.insert(hidden.clone(), vec![descendant.clone()]);
    for el in [&one, &two, &descendant] {
        fixture.states.insert(el.clone(), SHOWING | ENABLED);
    }

    let (tree, walk) = fixture.read(&root, TreeOptions { max_depth: 2, ..TreeOptions::default() });
    assert!(walk.truncated);
    assert_eq!(tree.children.len(), 2);
    assert!(tree.children.iter().all(|el| el.children.is_empty()));
    assert_eq!(*fixture.child_reads.borrow(), vec![root.clone()]);
    assert_eq!(*fixture.count_reads.borrow(), vec![one.clone(), two.clone()]);
    assert!(!fixture.state_reads.borrow().contains(&descendant));

    fixture.state_reads.borrow_mut().clear();
    let (_, walk) = fixture.read(&root, TreeOptions { max_nodes: 2, ..TreeOptions::default() });
    assert!(walk.truncated);
    assert_eq!(walk.count, 2);
    assert_eq!(*fixture.state_reads.borrow(), vec![root, hidden, one]);
    assert!(!walk.issued.contains(&descendant.id()));
    assert!(!walk.issued.contains(&two.id()));
}
