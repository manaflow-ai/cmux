//! The New Message To field's rules (`HomeNewMessageDraft`): tokens, commit, delete-back, resolving
//! typed text, suggestions and the existing-conversation match.

use super::text::{self, trim_separators};
use super::types::{
    Contact, Draft, Membership, Participant, Recipient, Row, RowKind, Source, Token,
};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};

/// Why the draft cannot be sent yet (`sendBlocker`); the app words it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum SendBlocker {
    /// The first token that matched nobody.
    UnknownRecipient { text: String },
    /// No recipient yet.
    NeedsRecipient,
}

/// What the view reads off a draft.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DraftState {
    pub recipients: Vec<Recipient>,
    pub has_invalid_tokens: bool,
    pub is_empty: bool,
    pub is_group: bool,
    pub send_blocker: Option<SendBlocker>,
}

impl Draft {
    pub fn recipients(&self) -> Vec<Recipient> {
        self.tokens.iter().filter_map(|t| t.recipient.clone()).collect()
    }

    pub fn has_invalid_tokens(&self) -> bool {
        self.tokens.iter().any(|t| t.recipient.is_none())
    }

    pub fn is_empty(&self) -> bool {
        self.tokens.is_empty() && text::trim_space(&self.query).is_empty()
    }

    fn holds(&self, recipient: &Recipient) -> bool {
        self.tokens.iter().any(|t| t.recipient.as_ref() == Some(recipient))
    }

    fn chosen_contact_ids(&self) -> HashSet<&str> {
        let mut ids = HashSet::with_capacity(self.tokens.len());
        for token in &self.tokens {
            if let Some(Recipient::Contact { contact }) = &token.recipient {
                ids.insert(contact.id.as_str());
            }
        }
        ids
    }

    fn has_chosen_address(&self, address: &text::Address) -> bool {
        self.tokens.iter().any(|token| {
            matches!(&token.recipient, Some(Recipient::Address { address: chosen }) if chosen == address)
        })
    }

    pub fn state(&self) -> DraftState {
        let recipients = self.recipients();
        DraftState {
            has_invalid_tokens: self.has_invalid_tokens(),
            is_empty: self.is_empty(),
            is_group: recipients.len() > 1,
            send_blocker: self.send_blocker(),
            recipients,
        }
    }

    /// `add(_:)`: clears the query; a recipient already present is not added twice.
    pub fn add(&mut self, recipient: Recipient) {
        self.query.clear();
        if !self.holds(&recipient) {
            self.tokens
                .push(Token { text: recipient.label().to_owned(), recipient: Some(recipient) });
        }
    }

    /// `commit(contacts:)`: the query becomes a token (invalid when it matches nobody); false when empty.
    pub fn commit(&mut self, contacts: &[Contact]) -> bool {
        let typed = trim_separators(&self.query).to_owned();
        self.query.clear();
        if typed.is_empty() {
            return false;
        }
        match resolve(&typed, contacts) {
            None => self.tokens.push(Token { text: typed, recipient: None }),
            Some(recipient) if self.holds(&recipient) => {}
            Some(recipient) => {
                self.tokens
                    .push(Token { text: recipient.label().to_owned(), recipient: Some(recipient) });
            }
        }
        true
    }

    /// `deleteBackward()`: with nothing typed, the last token goes.
    pub fn delete_backward(&mut self) -> bool {
        if !self.query.is_empty() || self.tokens.is_empty() {
            return false;
        }
        self.tokens.pop();
        true
    }

    /// `remove(at:)`: an index out of range does nothing.
    pub fn remove(&mut self, index: usize) {
        if index < self.tokens.len() {
            self.tokens.remove(index);
        }
    }

    /// `suggestions(contacts:limit:)`: the typed address, then contacts a word of whose name starts
    /// with the text, then those whose name holds it; chosen ones left out.
    pub fn suggestions(&self, contacts: &[Contact], limit: usize) -> Vec<Recipient> {
        let typed = trim_separators(&self.query);
        if typed.is_empty() || limit == 0 {
            return Vec::new();
        }
        let chosen_ids = self.chosen_contact_ids();
        let mut result = Vec::with_capacity(limit.min(contacts.len().saturating_add(1)));
        if let Some(address) = text::address(typed)
            && !self.has_chosen_address(&address)
        {
            result.push(Recipient::Address { address });
            if result.len() >= limit {
                return result;
            }
        }
        let needle = text::FoldedNeedle::new(typed);
        let mut inside: Vec<&Contact> = Vec::new();
        for contact in contacts {
            if chosen_ids.contains(contact.id.as_str()) {
                continue;
            }
            let starts = contact
                .name
                .split(char::is_whitespace)
                .any(|word| !word.is_empty() && needle.is_prefix_of(word));
            if starts {
                result.push(Recipient::contact(contact));
                if result.len() >= limit {
                    return result;
                }
            } else if inside.len() < limit.saturating_sub(result.len())
                && needle.is_in(&contact.name)
            {
                inside.push(contact);
            }
        }
        let remaining = limit.saturating_sub(result.len());
        result.extend(inside.into_iter().take(remaining).map(Recipient::contact));
        result
    }

    /// `chiefShortcuts(contacts:limit:)`: Chiefs not yet chosen.
    pub fn chief_shortcuts(&self, contacts: &[Contact], limit: usize) -> Vec<Contact> {
        let chosen = self.chosen_contact_ids();
        contacts
            .iter()
            .filter(|c| c.source == Source::Agent && !chosen.contains(c.id.as_str()))
            .take(limit)
            .cloned()
            .collect()
    }

    /// `idleSuggestions(contacts:chiefLimit:)`: the Chief shortcuts, then the team.
    pub fn idle_suggestions(&self, contacts: &[Contact], chief_limit: usize) -> Vec<Contact> {
        let chosen = self.chosen_contact_ids();
        let mut result: Vec<Contact> = contacts
            .iter()
            .filter(|c| c.source == Source::Agent && !chosen.contains(c.id.as_str()))
            .take(chief_limit)
            .cloned()
            .collect();
        result.extend(
            contacts
                .iter()
                .filter(|c| c.source == Source::Team && !chosen.contains(c.id.as_str()))
                .cloned(),
        );
        result
    }

    /// `existingConversation(in:me:)`: the first row (in the order given) with exactly these people.
    pub fn existing_conversation<'a>(&self, rows: &'a [Row], me: Option<&str>) -> Option<&'a str> {
        if self.has_invalid_tokens() {
            return None;
        }
        let mut wanted_index: HashMap<WantedKey<'_>, usize> =
            HashMap::with_capacity(self.tokens.len());
        let mut first_key: Option<WantedKey<'_>> = None;
        for token in &self.tokens {
            let Some(recipient) = &token.recipient else {
                continue;
            };
            let key = match recipient {
                Recipient::Contact { contact } => WantedKey::Id(contact.id.as_str()),
                Recipient::Address { address } => WantedKey::Address(address.value.as_str()),
            };
            let next_idx = wanted_index.len();
            wanted_index.entry(key).or_insert_with(|| {
                if first_key.is_none() {
                    first_key = Some(key);
                }
                next_idx
            });
        }
        let wanted_len = wanted_index.len();
        if wanted_len == 0 {
            return None;
        }
        if wanted_len == 1
            && let Some(single) = first_key
        {
            return rows
                .iter()
                .find(|row| {
                    if row.kind == RowKind::Group {
                        return false;
                    }
                    let mut count = 0usize;
                    let mut matched = false;
                    for p in &row.participants {
                        if Some(p.id.as_str()) == me {
                            continue;
                        }
                        count = count.saturating_add(1);
                        if count > 1 {
                            return false;
                        }
                        matched = participant_matches_key(p, single);
                    }
                    count == 1 && matched
                })
                .map(|row| row.id.as_str());
        }
        let mut seen_fallback: HashSet<usize> = HashSet::new();
        rows.iter()
            .find(|row| {
                if row.kind != RowKind::Group {
                    return false;
                }
                let mut count = 0usize;
                if wanted_len <= 64 {
                    let mut mask = 0u64;
                    for p in &row.participants {
                        if Some(p.id.as_str()) == me {
                            continue;
                        }
                        count = count.saturating_add(1);
                        if count > wanted_len {
                            return false;
                        }
                        let Some(idx) = lookup_participant_index(p, &wanted_index) else {
                            return false;
                        };
                        let bit = 1u64.checked_shl(u32::try_from(idx).unwrap_or(64)).unwrap_or(0);
                        mask |= bit;
                    }
                    count == wanted_len && mask.count_ones() as usize == wanted_len
                } else {
                    seen_fallback.clear();
                    for p in &row.participants {
                        if Some(p.id.as_str()) == me {
                            continue;
                        }
                        count = count.saturating_add(1);
                        if count > wanted_len {
                            return false;
                        }
                        let Some(idx) = lookup_participant_index(p, &wanted_index) else {
                            return false;
                        };
                        seen_fallback.insert(idx);
                    }
                    count == wanted_len && seen_fallback.len() == wanted_len
                }
            })
            .map(|row| row.id.as_str())
    }

    /// `sendBlocker`.
    pub fn send_blocker(&self) -> Option<SendBlocker> {
        if let Some(invalid) = self.tokens.iter().find(|t| t.recipient.is_none()) {
            return Some(SendBlocker::UnknownRecipient { text: invalid.text.clone() });
        }
        self.tokens.iter().all(|t| t.recipient.is_none()).then_some(SendBlocker::NeedsRecipient)
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum WantedKey<'a> {
    Id(&'a str),
    Address(&'a str),
}

#[inline]
fn participant_matches_key(participant: &Participant, wanted: WantedKey<'_>) -> bool {
    if participant.membership == Membership::Invited
        && let Some(address) = participant.invited_contact.as_deref().and_then(text::address)
    {
        return matches!(wanted, WantedKey::Address(v) if v == address.value);
    }
    matches!(wanted, WantedKey::Id(id) if id == participant.id)
}

#[inline]
fn lookup_participant_index(
    participant: &Participant,
    wanted: &HashMap<WantedKey<'_>, usize>,
) -> Option<usize> {
    if participant.membership == Membership::Invited
        && let Some(address) = participant.invited_contact.as_deref().and_then(text::address)
    {
        return wanted.get(&WantedKey::Address(address.value.as_str())).copied();
    }
    wanted.get(&WantedKey::Id(participant.id.as_str())).copied()
}

/// `HomeNewMessageDraft.resolve(_:contacts:)`: an address, else a contact by id or whole name, else the
/// one contact whose name starts with the text.
pub fn resolve(raw: &str, contacts: &[Contact]) -> Option<Recipient> {
    let typed = trim_separators(raw);
    if typed.is_empty() {
        return None;
    }
    if let Some(address) = text::address(typed) {
        return Some(Recipient::Address { address });
    }
    let needle = text::FoldedNeedle::new(typed);
    let mut first_prefix: Option<&Contact> = None;
    let mut ambiguous_prefix = false;
    for contact in contacts {
        if contact.id == typed || needle.is_equal(&contact.name) {
            return Some(Recipient::contact(contact));
        }
        if !ambiguous_prefix && needle.is_prefix_of(&contact.name) {
            if first_prefix.is_some() {
                ambiguous_prefix = true;
            } else {
                first_prefix = Some(contact);
            }
        }
    }
    if ambiguous_prefix { None } else { first_prefix.map(Recipient::contact) }
}

// MARK: Requests

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DraftRequest {
    #[serde(default)]
    pub draft: Draft,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AddRequest {
    #[serde(default)]
    pub draft: Draft,
    pub recipient: Recipient,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoveRequest {
    #[serde(default)]
    pub draft: Draft,
    pub index: usize,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ContactsRequest {
    #[serde(default)]
    pub draft: Draft,
    #[serde(default)]
    pub contacts: Vec<Contact>,
    pub limit: Option<usize>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResolveRequest {
    pub text: String,
    #[serde(default)]
    pub contacts: Vec<Contact>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExistingRequest {
    #[serde(default)]
    pub draft: Draft,
    #[serde(default)]
    pub rows: Vec<Row>,
    pub me: Option<String>,
}

/// A draft op's reply when it changes the draft: the new draft and whether it did anything.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Changed {
    pub draft: Draft,
    pub changed: bool,
}
