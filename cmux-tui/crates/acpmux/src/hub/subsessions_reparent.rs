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

    /// Moves every open (non-closed) sub-session of `old_parent` onto `new_parent`, updating
    /// `subsession.started_by`, `lineage`, `parent_id`, the open/live sub-session index, active
    /// run/wait slots, work-below/asks-below indicators, and watcher summaries.
    pub(in crate::hub) fn reparent_open_subsessions(
        &self,
        old_parent: &Session,
        new_parent: &Session,
    ) {
        if old_parent.id == new_parent.id {
            return;
        }
        let child_ids = self.subsessions.open_children(&old_parent.id);
        if child_ids.is_empty() {
            return;
        }
        let mut moved_any = false;
        let mut moved_children: Vec<Arc<Session>> = Vec::new();
        for child_id in child_ids {
            let Some(child) = self.session_get(&child_id) else { continue };
            let moved = {
                let mut meta = child.meta.lock().unwrap_or_else(|e| e.into_inner());
                if meta.status == SessionStatus::Closed {
                    false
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
                    true
                } else {
                    false
                }
            };
            if moved {
                moved_any = true;
                self.subsession_runs.reparent(&old_parent.id, &new_parent.id, &child.id);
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
        if !moved_any {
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
