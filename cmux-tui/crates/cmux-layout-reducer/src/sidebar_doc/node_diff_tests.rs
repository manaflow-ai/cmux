//! [`node_diff`]: the edits fold back to the new list for any pair of lists,
//! and a single-row change is one or two edits at any list length.

use super::model::*;
use super::node_diff::{NodeEdit, apply_edits, diff_nodes};
use super::project::Node;

fn node(id: usize, rev: usize) -> Node {
    // The revision rides in the item id's workspace ref so a changed node differs by content.
    let reference = WorkspaceRef::new("s", &format!("w{id}-{rev}"));
    Node::Workspace { reference, item: format!("i{id}") }
}

fn list(ids: &[usize]) -> Vec<Node> {
    ids.iter().map(|&id| node(id, 0)).collect()
}

fn folds(old: &[Node], new: &[Node]) -> Vec<NodeEdit> {
    let edits = diff_nodes(old, new);
    let mut folded = old.to_vec();
    assert!(apply_edits(&mut folded, &edits), "edits fit their base");
    assert_eq!(folded, new, "edits {edits:?}");
    edits
}

/// A small deterministic generator, so a failure replays.
struct Lcg(u64);
impl Lcg {
    fn next(&mut self, below: usize) -> usize {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        ((self.0 >> 33) as usize) % below
    }
}

#[test]
fn any_two_lists_fold_back() {
    let mut rng = Lcg(7);
    for _ in 0..3_000 {
        let old_len = rng.next(14);
        let mut old_ids: Vec<usize> = (0..old_len).collect();
        let mut new_ids = old_ids.clone();
        for i in (1..new_ids.len()).rev() {
            let j = rng.next(i + 1);
            if rng.next(3) > 0 {
                new_ids.swap(i, j);
            }
        }
        new_ids.retain(|_| rng.next(5) > 0);
        for _ in 0..rng.next(4) {
            let at = rng.next(new_ids.len() + 1);
            new_ids.insert(at, 100 + rng.next(1000));
        }
        new_ids.dedup();
        old_ids.dedup();
        let old = list(&old_ids);
        let mut new = list(&new_ids);
        for n in new.iter_mut() {
            if rng.next(6) == 0 {
                if let Node::Workspace { item, .. } = n.clone() {
                    let id: usize = item[1..].parse().unwrap();
                    *n = node(id, 1);
                }
            }
        }
        folds(&old, &new);
    }
}

#[test]
fn one_row_changes_are_one_edit_at_any_length() {
    for n in [50usize, 1_000, 11_000] {
        let ids: Vec<usize> = (0..n).collect();
        let old = list(&ids);
        let mid = n / 2;

        let mut removed = ids.clone();
        removed.remove(mid);
        assert_eq!(folds(&old, &list(&removed)), vec![NodeEdit::Remove { at: mid }]);

        let mut inserted = ids.clone();
        inserted.insert(mid, 99_999);
        assert_eq!(folds(&old, &list(&inserted)).len(), 1);

        let mut far = ids.clone();
        let first = far.remove(0);
        far.push(first);
        assert_eq!(folds(&old, &list(&far)), vec![NodeEdit::Move { from: 0, to: n - 1 }]);

        let mut back = ids.clone();
        let last = back.pop().unwrap();
        back.insert(0, last);
        assert_eq!(folds(&old, &list(&back)), vec![NodeEdit::Move { from: n - 1, to: 0 }]);

        let mut step = ids.clone();
        step.swap(mid, mid + 1);
        assert_eq!(folds(&old, &list(&step)).len(), 1);

        let mut changed = list(&ids);
        changed[mid] = node(mid, 1);
        assert_eq!(folds(&old, &changed), vec![NodeEdit::Replace { at: mid, node: node(mid, 1) }]);
    }
}

#[test]
fn an_edit_past_the_list_does_not_fit() {
    let mut nodes = list(&[1, 2]);
    assert!(!apply_edits(&mut nodes, &[NodeEdit::Remove { at: 2 }]));
    assert!(!apply_edits(&mut nodes, &[NodeEdit::Move { from: 0, to: 2 }]));
}
