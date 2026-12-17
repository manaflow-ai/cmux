//! Batched and minimal-IPC helpers for macOS Accessibility frame reads,
//! CGWindowID window selection, and breadth-first menu bar walks.

use super::*;

fn ax_value_of_type(v: &Cf, wanted: u32) -> bool {
    // SAFETY: type checked before reading the AXValue type.
    unsafe { v.type_id() == AXValueGetTypeID() && AXValueGetType(v.ptr()) == wanted }
}

/// A successful batch slot with the expected AXValue type avoids a fallback
/// read, and an explicitly absent value stays absent without retrying.
fn frame_slot(
    slot: Option<Result<Option<Cf>, AXError>>,
    wanted_type: u32,
    read: impl FnOnce() -> Option<Cf>,
) -> Option<Cf> {
    match slot {
        Some(Ok(Some(value))) if ax_value_of_type(&value, wanted_type) => Some(value),
        Some(Ok(None)) => None,
        _ => read(),
    }
}

/// Read AXPosition and AXSize in one batch on the normal path, falling back
/// to single-attribute reads only for an incomplete, failed, or mistyped slot.
pub(super) fn frame_from_batch(
    batch: Result<Vec<Result<Option<Cf>, AXError>>, AXError>,
    read_pos: impl FnOnce() -> Option<Cf>,
    read_size: impl FnOnce() -> Option<Cf>,
) -> Option<Rect> {
    let mut slots = batch.unwrap_or_default().into_iter();
    let pos = frame_slot(slots.next(), AX_VALUE_CGPOINT, read_pos)?;
    let size = frame_slot(slots.next(), AX_VALUE_CGSIZE, read_size)?;
    frame_of(&pos, &size)
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum WindowById<T> {
    /// A real `AXWindow` with the requested CGWindowID.
    Window(T),
    /// A non-`AXWindow` element (e.g. Finder's inline rename field) with the
    /// requested CGWindowID, plus the remaining elements from `AXWindows`.
    Editor { role: String, others: Vec<T> },
    /// No element in `AXWindows` matched the requested CGWindowID.
    Missing,
}

/// Pick the `AXWindow` whose `_AXUIElementGetWindow` equals `id`, reading
/// `AXRole` only on elements that match `id` (skipping every non-matching
/// window). Keeps the first non-`AXWindow` match so callers can report an
/// inline editor without re-reading `AXWindows`.
pub(super) fn select_window_by_id<T>(
    elements: Vec<T>,
    id: u32,
    mut window_id: impl FnMut(&T) -> Option<u32>,
    mut role: impl FnMut(&T) -> Option<String>,
) -> WindowById<T> {
    let mut editor_role: Option<String> = None;
    let mut others: Vec<T> = Vec::new();
    for el in elements {
        if window_id(&el) != Some(id) {
            others.push(el);
            continue;
        }
        let r = role(&el).unwrap_or_default();
        if r == "AXWindow" {
            return WindowById::Window(el);
        }
        if editor_role.is_none() {
            editor_role = Some(r);
        }
    }
    match editor_role {
        Some(role) => WindowById::Editor { role, others },
        None => WindowById::Missing,
    }
}

/// Whether an `AXMenu` at `next_menu_depth` under `top_index` needs its
/// children's titles read up front for [`roles::is_launch_list`].
/// `is_launch_list` is only queried while `denies_any` is true, always returns
/// false for depth < 2 (top-level menus), and always returns true for the Apple
/// and App menus (`top_index` 0 or 1) without inspecting sibling titles.
fn menu_bar_needs_siblings(
    denies_any: bool,
    top_index: Option<usize>,
    next_menu_depth: usize,
) -> bool {
    denies_any && next_menu_depth >= 2 && !matches!(top_index, Some(0 | 1))
}

fn reverse_children(e: &mut Element) {
    e.children.reverse();
    for c in &mut e.children {
        reverse_children(c);
    }
}

/// Breadth-first menu bar walk reusing the role and title already fetched by
/// `describe` (no redundant `AXRole` or `AXTitle` IPCs) and reading sibling
/// titles only when [`menu_bar_needs_siblings`] says `roles::is_launch_list`
/// can inspect them.
#[allow(clippy::too_many_arguments)]
pub(super) fn walk_menu_bar_with<N, E>(
    root: N,
    budget: usize,
    max_depth: usize,
    denies_any: bool,
    first_index: usize,
    mut describe: impl FnMut(&N, usize, usize) -> Result<(Element, Vec<N>, RawNode), E>,
    mut read_title: impl FnMut(&N) -> String,
    blocked: &dyn Fn(&roles::MenuItemContext) -> bool,
) -> Result<Option<(Element, Vec<N>, bool)>, E> {
    struct Node<N> {
        raw: N,
        top_index: Option<usize>,
        menus: usize,
        siblings: std::rc::Rc<Vec<String>>,
    }
    let mut described: Vec<Element> = Vec::new();
    let mut failure: Option<E> = None;
    let start =
        Node { raw: root, top_index: None, menus: 0, siblings: std::rc::Rc::new(Vec::new()) };
    let mut kept = 0usize;
    let (slots, truncated) = roles::breadth_first(start, budget, max_depth, |n, depth| {
        // The element id is its index in self.elements: kept nodes are
        // pushed below, in this same order.
        let index = first_index + kept;
        let (element, children, raw) = match describe(&n.raw, index, depth) {
            Ok(v) => v,
            Err(e) => {
                if depth == 0 {
                    failure = Some(e);
                }
                return None;
            }
        };
        let role = raw.role.as_deref().unwrap_or("");
        if role == "AXMenuItem" {
            let title = raw.title.as_deref().unwrap_or("");
            let ctx = roles::MenuItemContext {
                title,
                top_index: n.top_index,
                depth: n.menus,
                siblings: &n.siblings,
                launch: None,
            };
            if blocked(&ctx) {
                return None;
            }
        }
        kept += 1;
        described.push(element);
        let is_menu = role == "AXMenu";
        let next_menus = n.menus + usize::from(is_menu);
        let siblings = if depth + 1 < max_depth && is_menu {
            if menu_bar_needs_siblings(denies_any, n.top_index, next_menus) {
                std::rc::Rc::new(children.iter().map(&mut read_title).collect())
            } else {
                std::rc::Rc::new(Vec::new())
            }
        } else {
            n.siblings.clone()
        };
        Some(
            children
                .into_iter()
                .enumerate()
                .map(|(i, raw)| Node {
                    raw,
                    top_index: if depth == 0 { Some(i) } else { n.top_index },
                    menus: next_menus,
                    siblings: siblings.clone(),
                })
                .collect(),
        )
    });
    if let Some(e) = failure {
        return Err(e);
    }
    let mut nodes: Vec<N> = Vec::with_capacity(slots.len());
    let mut parents: Vec<Option<usize>> = Vec::with_capacity(slots.len());
    for slot in slots {
        nodes.push(slot.node.raw);
        parents.push(slot.parent);
    }
    // Children come after their parents: push from the end in O(1), then
    // reverse each node's child list once to restore original order in O(N).
    while described.len() > 1 {
        let i = described.len() - 1;
        let Some(element) = described.pop() else { break };
        if let Some(p) = parents[i] {
            described[p].children.push(element);
        }
    }
    Ok(described.pop().map(|mut root_el| {
        reverse_children(&mut root_el);
        (root_el, nodes, truncated)
    }))
}

#[cfg(test)]
#[path = "ax_ipc_tests.rs"]
mod tests;
