//! An interrupted turn can leave work behind in more than one conversation.
//! Retire each ID together with its route and approval requirement.
use super::HostState;

impl HostState {
    pub(crate) fn carried_in(&self, conversation: Option<&str>) -> Vec<String> {
        self.carry_answers
            .iter()
            .filter(|id| {
                let origin = self
                    .carry_conversations
                    .get(*id)
                    .or_else(|| self.relay_waiters.get(*id))
                    .or_else(|| {
                        self.side
                            .iter()
                            .find(|(_, floor)| {
                                floor.ids.contains(*id)
                                    || floor.logged_ahead.values().any(|known| known == *id)
                            })
                            .map(|(chat, _)| chat)
                    })
                    .or(self.conversation.as_ref());
                origin.map(String::as_str) == conversation
            })
            .cloned()
            .collect()
    }

    pub(crate) fn carried_needs_approval(&self, ids: &[String]) -> bool {
        !ids.is_empty()
            && ((self.carry_requires_approval && self.carry_approval_ids.is_empty())
                // Older hosts persisted superseded relays as waiters before
                // tracking their approval floor. A waiter is still agent work.
                || ids.iter().any(|id| {
                    self.carry_approval_ids.contains(id) || self.relay_waiters.contains_key(id)
                }))
    }

    /// An older host may already have moved a carried relay into the
    /// interrupted replacement's answer list. Its opening can name only
    /// the owner. Reconcile both fresh recoveries and persisted resumes.
    pub(crate) fn restore_relay_approval(&mut self) {
        let relay = |ids: &[String], chat: Option<&String>| {
            ids.iter().any(|id| {
                self.relay_waiters.get(id).is_some_and(|origin| {
                    chat.or(self.conversation.as_ref())
                        .is_none_or(|c| c == origin)
                })
            })
        };
        for resume in &mut self.resumes {
            if relay(&resume.answers, resume.conversation.as_ref()) {
                resume.requires_approval = true;
                // Confirming the author's opening never authenticates the
                // additional relay. Do not later clear its approval floor.
                self.inbox_owner_check.clear();
            }
        }
        for (session, reply) in &mut self.orphan_replies {
            reply.requires_approval |=
                relay(&reply.answers, self.orphan_conversations.get(session));
        }
    }

    fn import_carry_policy(&mut self) {
        // Preserve the strict floor of legacy work before adding fresh IDs.
        if self.carry_requires_approval && self.carry_approval_ids.is_empty() {
            self.carry_approval_ids
                .extend(self.carry_answers.iter().cloned());
        }
    }

    pub(crate) fn carry(&mut self, ids: &[String], ask: bool) {
        self.import_carry_policy();
        for id in ids {
            if !self.carry_answers.contains(id) {
                self.carry_answers.push(id.clone());
            }
            if ask {
                self.carry_approval_ids.insert(id.clone());
            }
        }
        self.carry_requires_approval = !self.carry_approval_ids.is_empty();
    }

    pub(crate) fn consume_carried(&mut self, ids: &[String]) {
        self.import_carry_policy();
        self.carry_answers.retain(|id| !ids.contains(id));
        self.carry_approval_ids
            .retain(|id| self.carry_answers.contains(id));
        self.carry_conversations
            .retain(|id, _| self.carry_answers.contains(id));
        self.carry_requires_approval = !self.carry_approval_ids.is_empty();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finishing_a_restricted_side_turn_keeps_homes_own_policy_after_restart() {
        for legacy in [false, true] {
            let mut state = HostState {
                conversation: Some("home".into()),
                carry_answers: vec!["h".into()],
                carry_requires_approval: legacy,
                ..Default::default()
            };
            let side = vec!["s".to_owned()];
            state.carry(&side, true);
            state.carry_conversations.insert("s".into(), "side".into());
            let mut restored: HostState =
                serde_json::from_value(serde_json::to_value(state).unwrap()).unwrap();
            let home = restored.carried_in(Some("home"));
            assert_eq!(home, ["h"]);
            assert!(restored.carried_needs_approval(&side));
            assert_eq!(restored.carried_needs_approval(&home), legacy);
            restored.consume_carried(&side);
            assert_eq!(restored.carry_requires_approval, legacy);
            assert_eq!(restored.carried_needs_approval(&home), legacy);
            assert!(restored.carry_conversations.is_empty());
            restored.consume_carried(&home);
            assert!(restored.carry_approval_ids.is_empty());
            assert!(!restored.carry_requires_approval);
        }
    }
}
