//! A machine's node list as keyed edits (RFD 0226 piece 6). Each node has a
//! stable key (a workspace's, group's or link's item id), so a change between
//! two lists is the inserts, removes and moves of the keys that changed, not
//! the run of rows between the first and last difference. The app applies the
//! edits in order to the list it holds, its row index and its layout.
//!
//! The kept keys that already read in the new order (the longest increasing
//! run) stay where they are; each other kept key is one move. A far move is
//! one edit, a one-step move one, a pin one remove, a new row one insert.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};

use super::project::Node;

/// One edit of a node list; each applies to the list the edits before it left.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum NodeEdit {
    Remove {
        at: usize,
    },
    Insert {
        at: usize,
        node: Node,
    },
    Move {
        from: usize,
        to: usize,
    },
    /// The node at `at` keeps its key and changed content.
    Replace {
        at: usize,
        node: Node,
    },
}

/// A node's key; two nodes of one list with one key (not expected) are told
/// apart by their order among those.
fn key(node: &Node) -> &str {
    match node {
        Node::Workspace { item, .. } => item,
        Node::Group { group } => &group.id,
        Node::Link { item } => &item.id,
    }
}

fn keyed(nodes: &[Node]) -> Vec<(&str, u32)> {
    let mut seen: HashMap<&str, u32> = HashMap::new();
    nodes
        .iter()
        .map(|node| {
            let k = key(node);
            let n = seen.entry(k).or_insert(0);
            *n += 1;
            (k, *n)
        })
        .collect()
}

/// The longest strictly increasing run of `values`, as a flag per value.
fn increasing_run(values: &[usize]) -> Vec<bool> {
    let mut tails: Vec<usize> = Vec::new(); // index of the smallest tail per length
    let mut before = vec![usize::MAX; values.len()];
    for (i, &v) in values.iter().enumerate() {
        let at = tails.partition_point(|&t| values[t] < v);
        if at > 0 {
            before[i] = tails[at - 1];
        }
        if at == tails.len() {
            tails.push(i);
        } else {
            tails[at] = i;
        }
    }
    let mut stays = vec![false; values.len()];
    let mut cursor = tails.last().copied();
    while let Some(i) = cursor {
        stays[i] = true;
        cursor = (before[i] != usize::MAX).then_some(before[i]);
    }
    stays
}

/// The edits that turn `old` into `new`.
pub fn diff_nodes(old: &[Node], new: &[Node]) -> Vec<NodeEdit> {
    if old == new {
        return Vec::new();
    }
    let (old_keys, new_keys) = (keyed(old), keyed(new));
    let new_at: HashMap<(&str, u32), usize> =
        new_keys.iter().enumerate().map(|(i, k)| (*k, i)).collect();
    let mut edits = Vec::new();
    // Removes, last first so each index is still the old one.
    let mut old_of_new: Vec<Option<usize>> = vec![None; new.len()];
    let mut kept: Vec<usize> = Vec::new(); // the new index of each kept old node, in old order
    for (i, k) in old_keys.iter().enumerate() {
        match new_at.get(k) {
            Some(&n) => {
                old_of_new[n] = Some(i);
                kept.push(n);
            }
            None => {}
        }
    }
    for (i, k) in old_keys.iter().enumerate().rev() {
        if !new_at.contains_key(k) {
            edits.push(NodeEdit::Remove { at: i });
        }
    }
    // The kept nodes that read in order stay; each other kept node is one move, placed right
    // after the kept node before it in the new order (ascending, so that one is placed already).
    let stays = increasing_run(&kept);
    let mut ranked = kept.clone();
    ranked.sort_unstable();
    let mut lifted: Vec<usize> =
        kept.iter().zip(&stays).filter(|(_, stay)| !**stay).map(|(&n, _)| n).collect();
    lifted.sort_unstable();
    let mut current = kept;
    for n in lifted {
        // Every lifted node is one of `current`, so this always finds it.
        let Some(from) = current.iter().position(|&v| v == n) else { continue };
        let moved = current.remove(from);
        let rank = ranked.partition_point(|&v| v < n);
        let to = match rank.checked_sub(1) {
            // `ranked` holds the same nodes as `current`, so the one before is always found.
            Some(before) => {
                current.iter().position(|&v| v == ranked[before]).map_or(0, |at| at + 1)
            }
            None => 0,
        };
        current.insert(to, moved);
        if from != to {
            edits.push(NodeEdit::Move { from, to });
        }
    }
    // Inserts and replaces, in new order: everything before `i` is final, and the kept node
    // of new index `i` sits at place `i`.
    for i in 0..new.len() {
        match old_of_new[i] {
            None => edits.push(NodeEdit::Insert { at: i, node: new[i].clone() }),
            Some(o) if old[o] != new[i] => {
                edits.push(NodeEdit::Replace { at: i, node: new[i].clone() })
            }
            Some(_) => {}
        }
    }
    edits
}

/// Applies `edits` to `nodes`; false when one does not fit (another base).
pub fn apply_edits(nodes: &mut Vec<Node>, edits: &[NodeEdit]) -> bool {
    for edit in edits {
        match edit {
            NodeEdit::Remove { at } if *at < nodes.len() => {
                nodes.remove(*at);
            }
            NodeEdit::Insert { at, node } if *at <= nodes.len() => nodes.insert(*at, node.clone()),
            NodeEdit::Move { from, to } if *from < nodes.len() && *to < nodes.len() => {
                let node = nodes.remove(*from);
                nodes.insert(*to, node);
            }
            NodeEdit::Replace { at, node } if *at < nodes.len() => nodes[*at] = node.clone(),
            _ => return false,
        }
    }
    true
}
