//! Durable in-memory + atomic-snapshot store backing `cmuxd-conversations`.

use crate::types::{
    CONVERSATIONS_SNAPSHOT_FILE, ConversationError, CreateLedgerEntry, CreateOutcome,
    ImportOutcome, ImportedMessage, InboxOp, InboxState, LedgerEntry, OpOutcome, OpResult,
    PersistedConversations, StoredConversation, is_device_id,
};
use crate::{now_rfc3339_millis, now_unix_ms};
use cmux_conversation::{
    Change, CreateRequest, Message, Op, OpRequest, Participant, Reject, Summary, check_typing,
    create, encode_id, summary, valid_token, validate_parts,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

static RANDOM_COUNTER: AtomicU64 = AtomicU64::new(1);

/// In-memory conversation store with crash-safe atomic JSON snapshot persistence.
#[derive(Debug)]
pub struct ConversationStoreInner {
    pub(crate) data: PersistedConversations,
    state_dir: Option<PathBuf>,
}

impl ConversationStoreInner {
    /// Open or create the conversation store inside `state_dir` (in-memory if `None`).
    pub fn open(state_dir: Option<&Path>) -> Self {
        let data = state_dir
            .and_then(|dir| {
                let path = dir.join(CONVERSATIONS_SNAPSHOT_FILE);
                let bytes = fs::read(path).ok()?;
                serde_json::from_slice::<PersistedConversations>(&bytes).ok()
            })
            .unwrap_or(PersistedConversations {
                schema_version: 2,
                ..Default::default()
            });
        Self {
            data,
            state_dir: state_dir.map(Path::to_path_buf),
        }
    }

    /// Persist the snapshot atomically (`tmp -> fsync -> chmod 0600 -> rename`).
    pub fn persist(&self) {
        let Some(ref dir) = self.state_dir else {
            return;
        };
        if fs::create_dir_all(dir).is_err() {
            return;
        }
        let Ok(bytes) = serde_json::to_vec(&self.data) else {
            return;
        };
        let target = dir.join(CONVERSATIONS_SNAPSHOT_FILE);
        let tmp = dir.join(format!(
            "{CONVERSATIONS_SNAPSHOT_FILE}.tmp.{}",
            std::process::id()
        ));
        let Ok(mut f) = fs::File::create(&tmp) else {
            return;
        };
        if f.write_all(&bytes).is_err() || f.sync_all().is_err() {
            let _ = fs::remove_file(&tmp);
            return;
        }
        drop(f);
        #[cfg(unix)]
        crate::fs_unix::chmod_owner_only(&tmp);
        if fs::rename(&tmp, &target).is_err() {
            let _ = fs::remove_file(&tmp);
        }
    }

    /// List all summaries ordered newest `updated_at DESC, id DESC`.
    pub fn list_summaries(&self) -> Vec<Summary> {
        let mut out: Vec<Summary> = self
            .data
            .conversations
            .values()
            .map(|c| summary(&c.head, c.messages.last()))
            .collect();
        out.sort_by(|a, b| {
            b.updated_at
                .cmp(&a.updated_at)
                .then_with(|| b.id.cmp(&a.id))
        });
        out
    }

    /// Read caller's own inbox states map (`conversation_id -> InboxState`).
    pub fn inbox_states(&self, principal: &str) -> HashMap<String, InboxState> {
        self.data
            .inbox_states
            .get(principal)
            .cloned()
            .unwrap_or_default()
    }

    /// Create a conversation idempotently via `cmux_conversation::create`.
    pub fn create(
        &mut self,
        idempotency_key: &str,
        actor: &str,
        title: &str,
        participants: &[Participant],
    ) -> Result<CreateOutcome, ConversationError> {
        if !valid_token(idempotency_key) {
            return Err(ConversationError::BadRequest(
                "bad request: idempotency_key".into(),
            ));
        }
        if participants.iter().any(|p| is_device_id(&p.id)) {
            return Err(ConversationError::Rejected(Reject::InvalidParticipant));
        }
        let fp = sha256_json(&json!({
            "actor": actor,
            "title": title,
            "participants": participants,
        }));
        if let Some(existing) = self.data.create_ledger.get(idempotency_key) {
            if existing.fingerprint == fp {
                if let Some(conv) = self.data.conversations.get(&existing.conversation) {
                    return Ok(CreateOutcome {
                        summary: summary(&conv.head, conv.messages.last()),
                        replayed: true,
                    });
                }
            } else {
                let keyed = self
                    .data
                    .conversations
                    .get(&existing.conversation)
                    .filter(|c| c.head.participant(actor).is_some())
                    .map(|c| c.head.id.clone());
                return Err(ConversationError::IdempotencyConflict {
                    conversation: keyed,
                });
            }
        }

        let now_ms = now_unix_ms();
        let now = cmux_conversation::format_rfc3339_millis(now_ms);
        let id = encode_id("conv_", now_ms, random_bytes::<10>());
        let req = CreateRequest {
            id: &id,
            actor,
            title,
            participants,
            now: &now,
        };
        let head = create(&req).map_err(ConversationError::Rejected)?;
        let out_summary = summary(&head, None);
        self.data.conversations.insert(
            id.clone(),
            StoredConversation {
                head,
                messages: Vec::new(),
                op_ledger: HashMap::new(),
            },
        );
        self.data.create_ledger.insert(
            idempotency_key.to_string(),
            CreateLedgerEntry {
                fingerprint: fp,
                conversation: id,
            },
        );
        self.persist();
        Ok(CreateOutcome {
            summary: out_summary,
            replayed: false,
        })
    }

    /// Snapshot of a conversation's summary and last `tail` messages (ascending by `seq`).
    pub fn snapshot(
        &self,
        conv_id: &str,
        tail: u32,
    ) -> Result<(Summary, Vec<Message>), ConversationError> {
        let conv = self
            .data
            .conversations
            .get(conv_id)
            .ok_or(ConversationError::Rejected(Reject::UnknownConversation))?;
        let sum = summary(&conv.head, conv.messages.last());
        let take = tail as usize;
        let start = conv.messages.len().saturating_sub(take);
        let msgs = conv.messages[start..].to_vec();
        Ok((sum, msgs))
    }

    /// Page of messages strictly below `before_seq` (up to `limit`, ascending by `seq`).
    pub fn history(
        &self,
        conv_id: &str,
        before_seq: u64,
        limit: u32,
    ) -> Result<Vec<Message>, ConversationError> {
        let conv = self
            .data
            .conversations
            .get(conv_id)
            .ok_or(ConversationError::Rejected(Reject::UnknownConversation))?;
        let mut eligible: Vec<Message> = conv
            .messages
            .iter()
            .filter(|m| m.seq < before_seq)
            .cloned()
            .collect();
        let take = limit as usize;
        if eligible.len() > take {
            eligible.drain(0..(eligible.len() - take));
        }
        Ok(eligible)
    }

    /// Commit one `conversation-op` through `cmux_conversation::apply` with `op_ledger_v2`.
    pub fn apply_op(
        &mut self,
        conv_id: &str,
        idempotency_key: &str,
        actor: &str,
        op: &Op,
    ) -> Result<OpOutcome, ConversationError> {
        if !valid_token(idempotency_key) {
            return Err(ConversationError::BadRequest(
                "bad request: idempotency_key".into(),
            ));
        }
        if let Op::ParticipantsAdd { participant } = op
            && is_device_id(&participant.id)
        {
            return Err(ConversationError::Rejected(Reject::InvalidParticipant));
        }
        let fp = sha256_json(&json!({ "actor": actor, "op": op }));
        let ledger_key = format!("{actor}\0{idempotency_key}");

        let conv = self
            .data
            .conversations
            .get_mut(conv_id)
            .ok_or(ConversationError::Rejected(Reject::UnknownConversation))?;

        if let Some(entry) = conv.op_ledger.get(&ledger_key) {
            if entry.fingerprint == fp {
                return Ok(OpOutcome {
                    result: entry.result.clone(),
                    replayed: true,
                    author_posted_message: false,
                });
            }
            return Err(ConversationError::IdempotencyConflict { conversation: None });
        }

        let target = op
            .target_message_id()
            .and_then(|mid| conv.messages.iter().find(|m| m.id == mid))
            .cloned();
        let reply_target = op
            .reply_to()
            .and_then(|r| conv.messages.iter().find(|m| m.id == r.message_id))
            .cloned();
        let thread_target = op
            .thread_root()
            .and_then(|rid| conv.messages.iter().find(|m| m.id == rid))
            .cloned();
        let last_message = conv.messages.last().cloned();

        let now_ms = now_unix_ms();
        let now = cmux_conversation::format_rfc3339_millis(now_ms);
        let new_msg_id = encode_id("msg_", now_ms, random_bytes::<10>());

        let req = OpRequest {
            actor,
            idempotency_key,
            op,
            now: &now,
            new_message_id: &new_msg_id,
            target: target.as_ref(),
            reply_target: reply_target.as_ref(),
            thread_target: thread_target.as_ref(),
            last_message: last_message.as_ref(),
        };

        let commit =
            cmux_conversation::apply(&conv.head, &req).map_err(ConversationError::Rejected)?;
        conv.head = commit.head;

        let mut seq = None;
        if let Some(msg) = commit.message {
            seq = Some(msg.seq);
            if let Some(existing) = conv.messages.iter_mut().find(|m| m.seq == msg.seq) {
                *existing = msg;
            } else {
                conv.messages.push(msg);
                conv.messages.sort_by_key(|m| m.seq);
            }
        }

        let author_posted_message = matches!(commit.change, Change::Message { .. });
        let change_val = serde_json::to_value(&commit.change)
            .map_err(|e| ConversationError::Internal(e.to_string()))?;

        let result = OpResult {
            rev: conv.head.rev,
            seq,
            change: change_val,
            origin: None,
        };
        conv.op_ledger.insert(
            ledger_key,
            LedgerEntry {
                fingerprint: fp,
                result: result.clone(),
            },
        );
        self.persist();
        Ok(OpOutcome {
            result,
            replayed: false,
            author_posted_message,
        })
    }

    /// Idempotent history import (`conversation-import`) deduplicated by `client_msg_id`.
    pub fn import(
        &mut self,
        conv_id: &str,
        messages: &[ImportedMessage],
    ) -> Result<ImportOutcome, ConversationError> {
        let conv = self
            .data
            .conversations
            .get_mut(conv_id)
            .ok_or(ConversationError::Rejected(Reject::UnknownConversation))?;
        let existing_keys: HashSet<String> = conv
            .messages
            .iter()
            .map(|m| m.client_msg_id.clone())
            .collect();
        let mut seen = existing_keys;
        let mut imported = Vec::new();
        let mut skipped = 0usize;

        for item in messages {
            if !valid_token(&item.client_msg_id) {
                return Err(ConversationError::Rejected(Reject::InvalidClientMsgId));
            }
            if conv.head.participant(&item.author).is_none() {
                return Err(ConversationError::Rejected(Reject::NotParticipant));
            }
            validate_parts(&item.parts).map_err(ConversationError::Rejected)?;
            if !seen.insert(item.client_msg_id.clone()) {
                skipped += 1;
                continue;
            }
            conv.head.last_seq += 1;
            let seq = conv.head.last_seq;
            let id = item
                .id
                .clone()
                .filter(|s| valid_token(s))
                .unwrap_or_else(|| encode_id("msg_", now_unix_ms(), random_bytes::<10>()));
            let msg = Message {
                id,
                conversation: conv.head.id.clone(),
                seq,
                client_msg_id: item.client_msg_id.clone(),
                author: item.author.clone(),
                parts: item.parts.clone(),
                reply_to: None,
                answers: Vec::new(),
                answers_pending: Vec::new(),
                thread_root: None,
                thread: None,
                created_at: item.created_at.clone(),
                edited_at: None,
                retracted_at: None,
                reactions: Vec::new(),
                origin: None,
            };
            conv.messages.push(msg);
            imported.push(seq);
        }

        if !imported.is_empty() {
            conv.head.rev += 1;
            conv.head.updated_at = now_rfc3339_millis();
        }
        let out_summary = summary(&conv.head, conv.messages.last());
        if !imported.is_empty() {
            self.persist();
        }
        Ok(ImportOutcome {
            summary: out_summary,
            imported,
            skipped,
        })
    }

    /// Validate that `actor` may emit a typing indicator in `conv_id`.
    pub fn check_typing(&self, conv_id: &str, actor: &str) -> Result<(), ConversationError> {
        let conv = self
            .data
            .conversations
            .get(conv_id)
            .ok_or(ConversationError::Rejected(Reject::UnknownConversation))?;
        check_typing(&conv.head, actor).map_err(ConversationError::Rejected)
    }

    /// Validate that `actor` is an agent participant of `conv_id` for `conversation-draft`.
    pub fn check_agent_participant(
        &self,
        conv_id: &str,
        actor: &str,
    ) -> Result<(), ConversationError> {
        let conv = self
            .data
            .conversations
            .get(conv_id)
            .ok_or(ConversationError::Rejected(Reject::UnknownConversation))?;
        let Some(p) = conv.head.participant(actor) else {
            return Err(ConversationError::Rejected(Reject::NotParticipant));
        };
        if p.kind != cmux_conversation::ParticipantKind::Agent {
            return Err(ConversationError::Forbidden(
                "only agent participants may publish drafts".into(),
            ));
        }
        Ok(())
    }

    /// Apply a caller's own inbox mutation (`inbox.pin` / `inbox.mark_unread`).
    pub fn apply_inbox_op(
        &mut self,
        conv_id: &str,
        actor: &str,
        op: &InboxOp,
    ) -> Result<InboxState, ConversationError> {
        let conv = self
            .data
            .conversations
            .get(conv_id)
            .ok_or(ConversationError::Rejected(Reject::UnknownConversation))?;
        if conv.head.participant(actor).is_none() {
            return Err(ConversationError::Rejected(Reject::NotParticipant));
        }
        let entry = self
            .data
            .inbox_states
            .entry(actor.to_string())
            .or_default()
            .entry(conv_id.to_string())
            .or_default();
        match *op {
            InboxOp::Pin { pinned, position } => {
                entry.pinned = pinned;
                entry.pin_position = if pinned { position } else { None };
            }
            InboxOp::MarkUnread { unread } => {
                entry.marked_unread = unread;
            }
        }
        let state = *entry;
        self.persist();
        Ok(state)
    }

    /// Mint a fresh 64-hex credential for `participant`, replacing any prior credential.
    pub fn mint_token(&mut self, participant: &str) -> String {
        let raw = random_bytes::<32>();
        let token = hex_encode(&raw);
        let hash = sha256_hex(token.as_bytes());
        self.data.agent_tokens.insert(participant.to_string(), hash);
        self.persist();
        token
    }

    /// Verify a presented token against the stored SHA-256 digest in constant time.
    pub fn verify_token(&self, participant: &str, token: &str) -> bool {
        let Some(expected) = self.data.agent_tokens.get(participant) else {
            return false;
        };
        let actual = sha256_hex(token.as_bytes());
        ct_eq(expected.as_bytes(), actual.as_bytes())
    }
}

pub(crate) fn sha256_hex(bytes: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(bytes);
    hex_encode(&h.finalize())
}

fn sha256_json(val: &Value) -> String {
    let serialized = serde_json::to_vec(val).unwrap_or_default();
    sha256_hex(&serialized)
}

pub(crate) fn hex_encode(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(DIGITS[usize::from(b >> 4)] as char);
        out.push(DIGITS[usize::from(b & 0x0f)] as char);
    }
    out
}

fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Cryptographically strong random bytes via `/dev/urandom` on Unix, with a SHA-256 counter
/// fallback on platforms where `/dev/urandom` is unavailable.
fn random_bytes<const N: usize>() -> [u8; N] {
    let mut out = [0u8; N];
    #[cfg(unix)]
    {
        use std::io::Read;
        if let Ok(mut f) = fs::File::open("/dev/urandom")
            && f.read_exact(&mut out).is_ok()
        {
            return out;
        }
    }
    let mut offset = 0usize;
    while offset < N {
        let ctr = RANDOM_COUNTER.fetch_add(1, Ordering::Relaxed);
        let mut h = Sha256::new();
        h.update(now_unix_ms().to_le_bytes());
        h.update(std::process::id().to_le_bytes());
        h.update(ctr.to_le_bytes());
        let digest = h.finalize();
        let take = (N - offset).min(digest.len());
        out[offset..offset + take].copy_from_slice(&digest[..take]);
        offset += take;
    }
    out
}
