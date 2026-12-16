//! Structured metadata for buried element ids and live-replacement lookup
//! on stale-element refusals.

use super::*;

/// What a buried element was, so a stale-id refusal can name it and point to
/// live replacement candidates in the latest walk without auto-clicking them.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct GoneEntry {
    pub(super) summary: String,
    pub(super) role: String,
    pub(super) label: String,
    pub(super) identifier: String,
    pub(super) identity: Option<u64>,
    pub(super) menu_bar: bool,
}

/// One live element in the latest walk that plausibly replaced a gone id.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Replacement {
    pub id: u32,
    pub role: String,
    pub name: String,
    pub summary: String,
}

impl WindowIds {
    pub(super) fn bury_entry(&mut self, id: u32, e: Entry) {
        let gone = GoneEntry {
            summary: e.summary(),
            role: e.role,
            label: e.label,
            identifier: strong_identifier(&e.identifier).to_string(),
            identity: e.identity,
            menu_bar: e.menu_bar,
        };
        self.gone.insert(id, gone);
        self.gone_order.push_back(id);
        while self.gone_order.len() > MAX_GONE {
            if let Some(old) = self.gone_order.pop_front() {
                self.gone.remove(&old);
            }
        }
    }

    /// Live elements in the latest walk that plausibly replaced a buried `id`
    /// (same role and menu-bar scope, matching by label, strong identifier, or
    /// platform identity), ranked strongest first. Never suggests unnamed
    /// elements on role alone.
    pub fn replacements(&self, id: u32, limit: usize) -> Vec<Replacement> {
        if limit == 0 {
            return Vec::new();
        }
        let Some(gone) = self.gone.get(&id) else {
            return Vec::new();
        };
        let mut matches: Vec<(u8, bool, u32, &Entry)> = self
            .entries
            .iter()
            .filter(|(_, e)| {
                e.walk == self.walk && e.role == gone.role && e.menu_bar == gone.menu_bar
            })
            .filter_map(|(&cand_id, e)| {
                let label_match = !gone.label.is_empty() && e.label == gone.label;
                let ident_match = !gone.identifier.is_empty()
                    && strong_identifier(&e.identifier) == gone.identifier;
                let identity_match = gone.identity.is_some() && e.identity == gone.identity;
                let rank = if label_match && ident_match {
                    0
                } else if label_match {
                    1
                } else if ident_match {
                    2
                } else if identity_match {
                    3
                } else {
                    return None;
                };
                Some((rank, e.disabled, cand_id, e))
            })
            .collect();
        matches.sort_by_key(|&(rank, disabled, cand_id, _)| (rank, disabled, cand_id));
        matches.truncate(limit);
        matches
            .into_iter()
            .map(|(_, _, cand_id, e)| Replacement {
                id: cand_id,
                role: e.role.clone(),
                name: if e.name.is_empty() { e.label.clone() } else { e.name.clone() },
                summary: e.summary(),
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn el(id: &str, role: &str, name: &str) -> Element {
        Element { id: id.into(), role: role.into(), name: name.into(), ..Element::default() }
    }
    fn with(mut e: Element, children: Vec<Element>) -> Element {
        e.children = children;
        e
    }
    fn ident(mut e: Element, h: u64) -> Element {
        e.identity = Some(h);
        e
    }
    fn tree(root: Element) -> UiTree {
        UiTree { window_id: "w".into(), root, truncated: false }
    }
    fn id_of(t: &UiTree, name: &str) -> Option<u32> {
        fn go(e: &Element, name: &str) -> Option<u32> {
            if e.name == name {
                return e.id.parse().ok();
            }
            e.children.iter().find_map(|c| go(c, name))
        }
        go(&t.root, name)
    }

    #[test]
    fn replacements_rank_exact_label_over_identifier_and_identity_and_skip_unnamed() {
        let mut reg = Registry::default();
        let mut ac = ident(el("1.1", "button", "AC"), 0xAA);
        ac.identifier = "clear-btn".into();
        let unnamed = el("1.2", "button", "");
        let mut t1 = tree(with(el("1.0", "window", "Calculator"), vec![ac, unnamed]));
        reg.assign("w", &mut t1, false, Some(1));
        let ac_id = id_of(&t1, "AC").expect("AC id");
        let unnamed_id: u32 = t1.root.children[1].id.parse().expect("unnamed id");

        // Walk 2: AC temporarily toggles to "C" on the same AX element & identifier.
        let mut c_btn = ident(el("2.1", "button", "C"), 0xAA);
        c_btn.identifier = "clear-btn".into();
        let unnamed2 = el("2.2", "button", "");
        let mut t2 = tree(with(el("2.0", "window", "Calculator"), vec![c_btn, unnamed2]));
        reg.assign("w", &mut t2, false, Some(1));
        let c_id = id_of(&t2, "C").expect("C id");
        assert_ne!(ac_id, c_id);
        // While showing "C", stale ac_id surfaces c_id (identifier/identity match).
        let reps = reg.window("w").unwrap().replacements(ac_id, 3);
        assert_eq!(reps.len(), 1);
        assert_eq!(reps[0].id, c_id);
        assert_eq!(reps[0].name, "C");
        // Unnamed button without identifier/identity never gets spurious matches.
        assert!(reg.window("w").unwrap().replacements(unnamed_id, 3).is_empty());

        // Walk 3: After "=", button toggles back to "AC" (new id) while another
        // button shares only the old identity. Exact role+label+identifier wins rank 0.
        let mut ac_back = el("3.1", "button", "AC");
        ac_back.identifier = "clear-btn".into();
        let other_same_identity = ident(el("3.2", "button", "Other"), 0xAA);
        let mut t3 =
            tree(with(el("3.0", "window", "Calculator"), vec![other_same_identity, ac_back]));
        reg.assign("w", &mut t3, false, Some(1));
        let ac_back_id = id_of(&t3, "AC").expect("new AC id");
        let other_id = id_of(&t3, "Other").expect("other id");
        let reps = reg.window("w").unwrap().replacements(ac_id, 3);
        assert_eq!(reps.iter().map(|r| r.id).collect::<Vec<_>>(), vec![ac_back_id, other_id]);
        assert_eq!(reps[0].name, "AC");
    }
}
