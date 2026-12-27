//! Reparents open sub-sessions from an old parent onto its account-switch successor session
//! (`hub/fork.rs`). When a user switches a live chat onto another account via an account-switch
//! fork (`routeId`), in-flight and open child sub-sessions keep reporting turn results, work-below
//! indicators, and permission asks to the new successor session rather than the retired parent.
//!
//! Closed historical sub-sessions remain on the old parent, and ordinary forks (Fork Conversation,
//! Edit & Resend, through-seq forks, and subagent forks) never reparent.

use std::collections::{HashSet, VecDeque};

use super::super::*;

impl Hub {
    /// Reparents open sub-sessions when a fork is a top-level account-switch fork.
    pub(in crate::hub) fn reparent_if_account_switch(
        &self,
        old_parent: &Session,
        new_parent: &Session,
        account_switch: bool,
    ) {
        if account_switch && new_parent.read_meta(|m| m.subsession.is_none()) {
            self.reparent_open_subsessions(old_parent, new_parent);
        }
    }

    /// Settles a newly started child's width reservation and follows any account-switch reparent
    /// chain recorded for `parent` while `start_reserved` was in flight (`hub/subsessions.rs`).
    /// Returns the child's effective parent after following any successors.
    pub(in crate::hub) fn settle_and_follow_reparent(
        &self,
        slot: crate::hub::subsession_index::Reservation<'_>,
        parent: &Arc<Session>,
        child: &Arc<Session>,
    ) -> Arc<Session> {
        let (settled_parent_id, mut next) = slot.settle(child);
        let mut current = if settled_parent_id == parent.id {
            parent.clone()
        } else {
            self.session_get(&settled_parent_id).unwrap_or_else(|| parent.clone())
        };
        for _ in 0..16 {
            let Some(next_id) = next else { break };
            if next_id == current.id {
                break;
            }
            let Some(successor) = self.session_get(&next_id) else { break };
            self.reparent_child_set(&current, &successor, std::slice::from_ref(&child.id));
            current = successor;
            next = self.subsessions.reparent_target(&current.id);
        }
        current
    }

    /// Moves every open (non-closed) sub-session of `old_parent` onto `new_parent`, recording
    /// `old_parent -> new_parent` atomically with the open-children snapshot so starts already in
    /// flight follow `new_parent` when they settle.
    pub(in crate::hub) fn reparent_open_subsessions(
        &self,
        old_parent: &Session,
        new_parent: &Session,
    ) {
        if old_parent.id == new_parent.id {
            return;
        }
        let child_ids =
            self.subsessions.record_reparent_and_open_children(&old_parent.id, &new_parent.id);
        if child_ids.is_empty() {
            return;
        }
        self.reparent_child_set(old_parent, new_parent, &child_ids);
    }

    fn reparent_child_set(&self, old_parent: &Session, new_parent: &Session, child_ids: &[String]) {
        let mut moved_children: Vec<Arc<Session>> = Vec::new();
        let mut wake_runs = false;
        for child_id in child_ids {
            let Some(child) = self.session_get(child_id) else { continue };
            let (moved, runs_changed) = {
                let mut meta = child.meta.lock().unwrap_or_else(|e| e.into_inner());
                if meta.status == SessionStatus::Closed {
                    (false, false)
                } else if let Some(link) = meta.subsession.as_mut()
                    && link.started_by == old_parent.id
                {
                    link.started_by = new_parent.id.clone();
                    let short_name = link.short_name.clone();
                    let status = meta.status;
                    if let Some(lineage) = meta.lineage.as_mut() {
                        if lineage.parent == old_parent.id {
                            lineage.parent = new_parent.id.clone();
                        }
                        if lineage.root == old_parent.id {
                            lineage.root = new_parent.id.clone();
                        }
                    }
                    if meta.parent_id.as_deref() == Some(old_parent.id.as_str()) {
                        meta.parent_id = Some(new_parent.id.clone());
                    }
                    self.subsessions.reparent(
                        &old_parent.id,
                        &new_parent.id,
                        &child.id,
                        &short_name,
                        status,
                    );
                    // Transfer run/wait slots while still holding `child.meta` so `take_run_slot`
                    // and `mark_waiting_for_slot` (same lock order) cannot strand a slot on
                    // `old_parent`.
                    let runs_changed = self.subsession_runs.reparent_locked(
                        &old_parent.id,
                        &new_parent.id,
                        &child.id,
                    );
                    (true, runs_changed)
                } else {
                    (false, false)
                }
            };
            if runs_changed {
                wake_runs = true;
            }
            if moved {
                let had_lane_link = self.lane_links(|links| {
                    if let Some(link) = links.get_mut(&child.id)
                        && link.parent == old_parent.id
                    {
                        link.parent = new_parent.id.clone();
                        true
                    } else {
                        false
                    }
                });
                if had_lane_link {
                    self.lane_links_save();
                    let set = serde_json::Map::from_iter([(
                        super::super::lane_reports::TAG.to_owned(),
                        json!(new_parent.id),
                    )]);
                    self.set_tags(&child, Some(&set), &[], None);
                }
                self.save_meta(&child);
                self.events.row_changed_told(&child);
                moved_children.push(child);
            }
        }
        if wake_runs {
            self.subsession_runs.wake();
        }
        if moved_children.is_empty() {
            return;
        }
        // Update `lineage.root` on open descendants whose root was `old_parent`.
        let mut seen: HashSet<String> =
            HashSet::from([old_parent.id.clone(), new_parent.id.clone()]);
        let mut queue: VecDeque<String> = VecDeque::new();
        for child in &moved_children {
            seen.insert(child.id.clone());
            queue.extend(self.subsessions.open_children(&child.id));
        }
        while let Some(desc_id) = queue.pop_front() {
            if !seen.insert(desc_id.clone()) {
                continue;
            }
            let Some(desc) = self.session_get(&desc_id) else { continue };
            let updated = {
                let mut meta = desc.meta.lock().unwrap_or_else(|e| e.into_inner());
                if meta.status != SessionStatus::Closed
                    && let Some(lineage) = meta.lineage.as_mut()
                    && lineage.root == old_parent.id
                {
                    lineage.root = new_parent.id.clone();
                    true
                } else {
                    false
                }
            };
            if updated {
                self.save_meta(&desc);
                self.events.row_changed_told(&desc);
            }
            queue.extend(self.subsessions.open_children(&desc_id));
        }
        self.refresh_work_below(old_parent);
        self.refresh_work_below(new_parent);
        self.refresh_asks_below(old_parent);
        self.refresh_asks_below(new_parent);
        self.events.row_changed_told(old_parent);
        self.events.row_changed_told(new_parent);
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "subsessions_reparent_tests.rs"]
mod tests;
