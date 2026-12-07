use super::{
    BodyField, Change, Error, Prompt, State, bounded, input::Output, json_string, prompt_hash, user,
};
use crate::row::RowKind;
use serde_json::value::RawValue;

pub(super) struct QueuedBody<'a> {
    pub text: Option<&'a RawValue>,
    pub images: Option<&'a RawValue>,
    pub said: user::Said<'a>,
}

impl QueuedBody<'_> {
    fn write(&self, id: u64, out: &mut Output<'_>) {
        for (field, raw) in [
            (BodyField::Content, self.text),
            (BodyField::Images, self.images),
            (BodyField::InlineParts, self.said.inline_parts),
            (BodyField::Pasted, self.said.pasted),
        ] {
            if let Some(raw) = raw {
                out.body(id, field, false, raw);
            }
        }
    }
}

impl State {
    pub(super) fn inline_queue_active(&self, key: &str) -> bool {
        self.prompts
            .get(&prompt_hash(key))
            .is_some_and(|prompt| prompt.row.fields.contains_key("inlineQueue"))
    }

    /// A plain queued prompt has a display position but does not open or continue a turn.
    pub(super) fn inline_queue_add(
        &mut self,
        key: &str,
        body: QueuedBody<'_>,
        out: &mut Output<'_>,
    ) -> Result<(), Error> {
        bounded(key)?;
        let hash = prompt_hash(key);
        if key.is_empty() || self.settled_prompts.contains(&hash) {
            return Ok(());
        }
        if self.inline_queue_patch(key, &body, Some("queued"), out) {
            return Ok(());
        }
        if self.prompts.contains_key(&hash) {
            return Ok(());
        }
        // Waiting prompt rows share the existing checkpoint budget.
        let sender = user::sender(&body.said, key);
        let sender_bytes = sender
            .fields
            .iter()
            .map(|(key, value)| key.len().saturating_add(value.len()))
            .fold(0usize, usize::saturating_add);
        if self.prompts.len() >= 32
            || self
                .held_steer_bytes()
                .saturating_add(sender_bytes)
                .saturating_add(json_string(key).len())
                .saturating_add(32)
                > super::MAX_HELD_STEER_BYTES
        {
            return Ok(());
        }
        self.close_text(out);
        let mut row = self.row(RowKind::User, out)?;
        row.turn = None;
        row.field("inlineQueue", "queued");
        row.field("promptId", key);
        for (key, value) in sender.fields {
            row.fields.insert(key.into(), value);
        }
        out.row(&row);
        body.write(row.id, out);
        // Keep the body live until the queue entry settles. Open rows can still be read and
        // edited at this position; closed rows no longer hold their body in the writer.
        self.prompts.insert(hash, Prompt { row, has_body: body.text.is_some(), read: false });
        Ok(())
    }

    pub(super) fn inline_queue_edit(
        &mut self,
        key: &str,
        body: QueuedBody<'_>,
        out: &mut Output<'_>,
    ) {
        self.inline_queue_patch(key, &body, None, out);
    }

    fn inline_queue_patch(
        &mut self,
        key: &str,
        body: &QueuedBody<'_>,
        state: Option<&str>,
        out: &mut Output<'_>,
    ) -> bool {
        let Some(prompt) = self
            .prompts
            .get_mut(&prompt_hash(key))
            .filter(|prompt| prompt.row.fields.contains_key("inlineQueue"))
        else {
            return false;
        };
        if let Some(state) = state {
            prompt.row.field("inlineQueue", state);
        }
        body.write(prompt.row.id, out);
        let mut row = prompt.row.clone();
        if state.is_none() {
            // A queue edit supplies the complete body and omits removed attachments.
            // Row fields merge, so clear them in this update only.
            for (field, raw) in [
                ("images", body.images),
                ("inlineParts", body.said.inline_parts),
                ("pasted", body.said.pasted),
            ] {
                if raw.is_none() {
                    row.fields.insert(field.into(), "[]".into());
                }
            }
        }
        out.emit(Change::Row(row));
        true
    }

    pub(super) fn inline_queue_starting(&mut self, hash: u64, out: &mut Output<'_>) -> bool {
        let Some(prompt) = self
            .prompts
            .get_mut(&hash)
            .filter(|prompt| prompt.row.fields.contains_key("inlineQueue"))
        else {
            return false;
        };
        prompt.row.field("inlineQueue", "starting");
        out.row(&prompt.row);
        true
    }

    pub(super) fn inline_queue_withdraw(&mut self, key: &str, out: &mut Output<'_>) {
        if self.inline_queue_active(key) {
            self.settle_prompt(prompt_hash(key), true, out);
        }
    }

    pub(super) fn inline_queue_finish(&mut self, key: &str, status: &str, out: &mut Output<'_>) {
        if !self.inline_queue_active(key) {
            return;
        }
        let hash = prompt_hash(key);
        if let Some(mut prompt) = self.prompts.remove(&hash) {
            prompt.row.field("inlineQueue", status);
            prompt.row.open = false;
            out.row(&prompt.row);
            self.settled_prompt(hash);
        }
    }
}
