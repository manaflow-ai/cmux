//! Which Chiefs answer a message: the owner's `settings.wake_policy`
//! (plans/cmux-next/chief-group-chats-DESIGN.md section 3).
//!
//! The rule mirrors home-core `wakesFor`, which the owner runs: a Chief that is @mentioned, or
//! whose message is replied to, always answers; otherwise the policy decides. A Chief's own message
//! never wakes a Chief by the policy, so two Chiefs cannot loop (the owner's turn budget also stops
//! them).

use crate::compose::types::ReplyPolicy;
use serde::Deserialize;

/// A conversation member, in the shape CmuxHomeCore's `Participant` encodes (other keys ignored).
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Participant {
    pub id: String,
    /// `human` or `agent`.
    pub kind: String,
    /// `chief` or `agent`, for an agent.
    #[serde(default)]
    pub agent_class: Option<String>,
    /// `active` (the default) or `invited`.
    #[serde(default)]
    pub membership: Option<String>,
}

impl Participant {
    fn active(&self) -> bool {
        self.membership.as_deref().is_none_or(|m| m == "active")
    }

    fn is_chief(&self) -> bool {
        self.kind == "agent" && self.agent_class.as_deref() == Some("chief")
    }
}

/// `chat.chiefResponders`' request.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Request {
    #[serde(default)]
    pub policy: ReplyPolicy,
    /// The conversation's current members.
    pub participants: Vec<Participant>,
    /// Who wrote the message.
    pub author: String,
    /// The participants the message @mentions.
    #[serde(default)]
    pub mentioned: Vec<String>,
    /// The author of the message it replies to, if any.
    #[serde(default)]
    pub replied_to: Option<String>,
}

/// The ids of the Chiefs that answer, in the conversation's order.
pub fn responders(request: &Request) -> Vec<String> {
    let current: Vec<&Participant> = request.participants.iter().filter(|p| p.active()).collect();
    let humans = current.iter().filter(|p| p.kind == "human").count();
    let agents = current.iter().filter(|p| p.kind == "agent").count();
    let from_human =
        current.iter().find(|p| p.id == request.author).is_some_and(|p| p.kind == "human");
    let one_to_one = humans == 1 && agents == 1;
    current
        .iter()
        .filter(|p| p.is_chief())
        .filter(|chief| {
            if chief.id == request.author {
                return false;
            }
            if request.mentioned.contains(&chief.id)
                || request.replied_to.as_deref() == Some(&chief.id)
            {
                return true;
            }
            from_human
                && match request.policy {
                    ReplyPolicy::All => true,
                    ReplyPolicy::Auto => one_to_one,
                    ReplyPolicy::Mentions => false,
                }
        })
        .map(|chief| chief.id.clone())
        .collect()
}
