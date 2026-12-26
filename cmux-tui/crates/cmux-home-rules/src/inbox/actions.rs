//! `HomeGroupActions`' decisions (CmuxNextHomeEngine): what the group info sheet allows, whom
//! the user can add, and which person or Chief a typed name means. Swift keeps the store, the
//! ops it sends and the words; it passes the facts CmuxHomeCore computes (`isMyChiefLine`).

use super::model::{Contact, ContactSource, Membership, Participant, ParticipantKind};
use serde::{Deserialize, Serialize};

/// The facts of one conversation's row the info sheet decides from.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct InfoFacts {
    /// `row.kind == .group`.
    pub is_group: bool,
    /// `row.summary.declaredKind == .chief`.
    pub declared_chief: bool,
    /// `row.summary.owner == .cloud`.
    pub owner_cloud: bool,
    /// `row.summary.isMyChiefLine(me:)` (false without a `me`).
    pub my_chief_line: bool,
    pub me: Option<String>,
    pub participants: Vec<Participant>,
}

/// What the info sheet allows.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Info {
    /// The members' ids, me first, the rest in order.
    pub members: Vec<String>,
    /// The Chiefs Reply row shows (the owner's setting, its default when it names none).
    pub shows_chief_replies: bool,
    pub can_add_people: bool,
    pub can_rename: bool,
    /// `HomeGroupActions.isMyCloudChief`: people are added and removed there though it is no group.
    pub is_my_cloud_chief: bool,
}

/// `HomeGroupActions.isMyCloudChief`: my Cloud Chief's own conversation, which I share with teammates.
pub fn is_my_cloud_chief(facts: &InfoFacts) -> bool {
    facts.owner_cloud && facts.me.is_some() && facts.my_chief_line
}

/// `HomeGroupActions.info`'s decisions.
pub fn info(facts: &InfoFacts) -> Info {
    let me = facts.me.as_deref();
    let is_me = |p: &&Participant| Some(p.id.as_str()) == me;
    let members = facts
        .participants
        .iter()
        .filter(is_me)
        .chain(facts.participants.iter().filter(|p| !is_me(p)))
        .map(|p| p.id.clone())
        .collect();
    // Someone else's Chief conversation shared with me: only its owner sets anything there.
    let group = facts.is_group && !facts.declared_chief;
    let mine = is_my_cloud_chief(facts);
    Info {
        members,
        shows_chief_replies: group
            && facts.owner_cloud
            && facts.participants.iter().any(Participant::is_chief),
        can_add_people: mine || group,
        can_rename: group,
        is_my_cloud_chief: mine,
    }
}

/// `HomeGroupActions.addable`: the indices of the contacts not already in the conversation;
/// a Chief's conversation takes people only.
pub fn addable(contacts: &[Contact], present: &[String], people_only: bool) -> Vec<usize> {
    contacts
        .iter()
        .enumerate()
        .filter(|(_, c)| {
            !(present.contains(&c.id) || people_only && c.source == ContactSource::Agent)
        })
        .map(|(i, _)| i)
        .collect()
}

/// `HomeGroupActions.names(in:)`: a comma-separated list's names, trimmed, without empties.
pub fn names(list: &str) -> Vec<String> {
    list.split(',').map(str::trim).filter(|n| !n.is_empty()).map(str::to_owned).collect()
}

/// A person a name may mean.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Named {
    pub id: String,
    pub name: String,
}

/// `localizedCaseInsensitiveCompare == .orderedSame`: equal, case aside.
fn same_ignoring_case(a: &str, b: &str) -> bool {
    a == b || crate::compose::text::case_equal(a, b)
}

/// `HomeGroupActions.match`: the person `text` names, by id, else by a non-empty name (any case).
pub fn find(text: &str, people: &[Named]) -> Option<String> {
    if let Some(p) = people.iter().find(|p| p.id == text) {
        return Some(p.id.clone());
    }
    people
        .iter()
        .find(|p| !p.name.is_empty() && same_ignoring_case(&p.name, text))
        .map(|p| p.id.clone())
}

/// `HomeGroupActions.member`: the member of a conversation `text` names.
pub fn member(text: &str, participants: &[Participant]) -> Option<String> {
    let people: Vec<Named> =
        participants.iter().map(|p| Named { id: p.id.clone(), name: p.visible_name() }).collect();
    find(text, &people)
}

/// `HomeGroupActions.contact`: the contact `text` names, else an active person or Chief (not me)
/// of another conversation of mine with that name.
pub fn contact(
    text: &str,
    contacts: &[Contact],
    participants: &[Participant],
    me: Option<&str>,
) -> Option<String> {
    let named: Vec<Named> =
        contacts.iter().map(|c| Named { id: c.id.clone(), name: c.name.clone() }).collect();
    if let Some(id) = find(text, &named) {
        return Some(id);
    }
    let known: Vec<Named> = participants
        .iter()
        .filter(|p| {
            Some(p.id.as_str()) != me
                && (p.kind == ParticipantKind::Human || p.is_chief())
                && p.membership == Membership::Active
        })
        .map(|p| Named { id: p.id.clone(), name: p.visible_name() })
        .collect();
    find(text, &known)
}
