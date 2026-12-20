//! An interrupted turn can leave work behind in more than one conversation.
//! Retire each ID together with its route and approval requirement.
use super::HostState;

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct LegacyRelayCheck {
    pub(crate) session: String,
    pub(crate) home: String,
    pub(crate) sequences: Vec<u64>,
    pub(crate) answers: Vec<String>,
}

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
    pub(crate) fn restore_relay_approval(&mut self, saved_resume: bool) {
        self.retain_relay_checks();
        let relay = |ids: &[String], chat: Option<&String>| {
            ids.iter().any(|id| {
                self.relay_waiters.get(id).is_some_and(|origin| {
                    chat.or(self.conversation.as_ref())
                        .is_none_or(|c| c == origin)
                })
            })
        };
        let sessions = &mut self.unverified_relay_sessions;
        for resume in &mut self.resumes {
            if relay(&resume.answers, resume.conversation.as_ref()) {
                // Changing a saved flag cannot lower the permissions of
                // an already-running harness. Retire only the handoff
                // originally launched without the required restriction.
                if !resume.requires_approval {
                    let target = resume.from_session.as_ref().or_else(|| {
                        // Older saves have neither a source ID nor an
                        // adopted reply. Only pair an unambiguous cut.
                        let [only] = self.orphans.as_slice() else {
                            return None;
                        };
                        let id = &only.session;
                        (saved_resume
                            && !only.owner_stopped
                            && !self.orphan_replies.contains_key(id)
                            && !self.moved_reports.contains_key(id)
                            && self.carry_answers.is_empty()
                            && match self.orphan_conversations.get(id) {
                                Some(chat) => {
                                    Some(chat)
                                        == resume
                                            .conversation
                                            .as_ref()
                                            .or(self.conversation.as_ref())
                                }
                                // A side chat may have waited behind a
                                // newer, unrelated Home turn. A missing
                                // route cannot identify a side handoff.
                                None => resume.conversation.is_none(),
                            })
                        .then_some(id)
                    });
                    if let Some(id) =
                        target.filter(|id| self.orphans.iter().any(|o| &o.session == *id))
                    {
                        if resume.from_session.is_none()
                            && !self.orphan_conversations.contains_key(id)
                            && !self.side.is_empty()
                        {
                            // A side cursor can outlive its work by weeks. It
                            // neither identifies nor excludes this Home turn.
                            if let Some(home) = &self.conversation {
                                let sequences = self
                                    .awaiting
                                    .iter()
                                    .filter(|a| resume.answers.contains(&a.id))
                                    .map(|a| a.seq)
                                    .collect();
                                self.legacy_relay_check = Some(LegacyRelayCheck {
                                    session: id.clone(),
                                    home: home.clone(),
                                    sequences,
                                    answers: resume.answers.clone(),
                                });
                            }
                        } else {
                            sessions.insert(id.clone());
                        }
                    }
                }
                resume.requires_approval = true;
                // Confirming the author's opening never authenticates the
                // additional relay. Do not later clear its approval floor.
                self.inbox_owner_check.clear();
            }
        }
        for (session, reply) in &mut self.orphan_replies {
            if !reply.requires_approval
                && relay(&reply.answers, self.orphan_conversations.get(session))
            {
                reply.requires_approval = true;
                if self.orphans.iter().any(|o| &o.session == session) {
                    sessions.insert(session.clone());
                }
            }
        }
    }

    pub(crate) fn retain_relay_checks(&mut self) {
        let sessions = &mut self.unverified_relay_sessions;
        sessions.retain(|id| self.orphans.iter().any(|o| &o.session == id));
        if self
            .legacy_relay_check
            .as_ref()
            .is_some_and(|check| !self.orphans.iter().any(|o| o.session == check.session))
        {
            self.legacy_relay_check = None;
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
    fn a_lone_unrouted_home_session_does_not_belong_to_a_side_resume() {
        use crate::state::Resume;
        use crate::turn::Orphan;
        for carry in [false, true] {
            let mut state = HostState {
                conversation: Some("home".into()),
                relay_waiters: [("report".into(), "side".into())].into(),
                orphans: vec![Orphan {
                    session: "home-owner".into(),
                    after: 1,
                    owner_stopped: false,
                }],
                resumes: vec![Resume {
                    conversation: Some("side".into()),
                    answers: vec!["report".into()],
                    ..Default::default()
                }],
                ..Default::default()
            };
            if carry {
                state.carry_answers.push("owner".into());
            }
            state.restore_relay_approval(true);
            assert!(state.resumes[0].requires_approval);
            assert!(state.unverified_relay_sessions.is_empty());
        }
    }

    #[test]
    fn a_relay_upgrade_retires_only_the_matching_live_handoff() {
        use crate::state::Resume;
        use crate::turn::Orphan;
        let orphan = |session: &str| Orphan {
            session: session.to_owned(),
            after: 0,
            owner_stopped: false,
        };
        let mut saved = HostState {
            conversation: Some("home".into()),
            relay_waiters: [("old".into(), "home".into())].into(),
            orphans: vec![orphan("other"), orphan("affected")],
            resumes: vec![Resume {
                answers: vec!["old".into()],
                ..Default::default()
            }],
            ..Default::default()
        };
        let mut ambiguous = saved.clone();
        ambiguous.restore_relay_approval(true);
        assert!(ambiguous.resumes[0].requires_approval);
        assert!(ambiguous.unverified_relay_sessions.is_empty());
        saved.resumes[0].from_session = Some("affected".into());
        saved.restore_relay_approval(true);
        let mut saved: HostState =
            serde_json::from_value(serde_json::to_value(saved).unwrap()).unwrap();
        saved.restore_relay_approval(true);
        assert_eq!(saved.unverified_relay_sessions, ["affected".into()].into());
        saved.orphans.pop();
        saved.restore_relay_approval(true);
        assert!(saved.unverified_relay_sessions.is_empty());
    }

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
