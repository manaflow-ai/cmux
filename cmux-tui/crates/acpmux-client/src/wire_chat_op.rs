//! How a chat's op is read (`wire.rs` has its shape).

use super::{ChatOp, Known, PresencePerson, QueueHead, QueueItem, RawJson};
use serde::{Deserialize, Deserializer, de::Error as _};

// Read from the JSON map directly, as `DeltaOp` is: an internally tagged enum buffers its
// fields, which a `RawJson` cannot come through.
impl<'de> Deserialize<'de> for ChatOp {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        KnownChatOp::deserialize(deserializer)?
            .op
            .into_op::<D::Error>(&["row", "text", "patch", "queue", "presence"])
    }
}

/// One op of a chat's delta as the client reads it: an op it knows, or one of a kind it does not
/// know, with the seq it carries.
pub(crate) enum ReadChatOp {
    Op(ChatOp),
    Unknown { seq: Option<u64> },
}

// One pass over the op's JSON: an unknown kind keeps the seq already read. Through `ChatOp` it
// cost an error's text and a second parse for the seq (`acpmux`'s icount case
// `chat_frame_unknown_op`).
impl<'de> Deserialize<'de> for ReadChatOp {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let KnownChatOp { op: Known(op), seq } = KnownChatOp::deserialize(deserializer)?;
        Ok(op.map_or(Self::Unknown { seq }, Self::Op))
    }
}

/// [`Known`] chat op, with the seq its JSON carries.
struct KnownChatOp {
    op: Known<ChatOp>,
    seq: Option<u64>,
}

impl<'de> Deserialize<'de> for KnownChatOp {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        type Op = ChatOp;
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Fields {
            op: String,
            seq: Option<u64>,
            row: Option<RawJson>,
            body_len: Option<u64>,
            row_id: Option<u64>,
            text: Option<RawJson>,
            entry: Option<QueueItem>,
            removed: Option<String>,
            count: Option<u32>,
            head: Option<QueueHead>,
            participants: Option<Vec<PresencePerson>>,
            trimmed: Option<usize>,
        }
        let fields = Fields::deserialize(deserializer)?;
        let seq = fields.seq;
        let op = Known(match fields.op.as_str() {
            "row" => Ok(Op::Row {
                seq: seq.ok_or_else(|| D::Error::missing_field("seq"))?,
                row: fields.row.ok_or_else(|| D::Error::missing_field("row"))?,
                body_len: fields.body_len,
            }),
            "text" => Ok(Op::Text {
                seq: seq.ok_or_else(|| D::Error::missing_field("seq"))?,
                row_id: fields.row_id.ok_or_else(|| D::Error::missing_field("rowId"))?,
                text: fields.text.ok_or_else(|| D::Error::missing_field("text"))?,
            }),
            "patch" => Ok(Op::Patch {
                seq: seq.ok_or_else(|| D::Error::missing_field("seq"))?,
                row: fields.row.ok_or_else(|| D::Error::missing_field("row"))?,
            }),
            "queue" => Ok(Op::Queue {
                seq: seq.ok_or_else(|| D::Error::missing_field("seq"))?,
                entry: fields.entry,
                removed: fields.removed,
                count: fields.count.ok_or_else(|| D::Error::missing_field("count"))?,
                head: fields.head,
            }),
            "presence" => Ok(Op::Presence {
                participants: fields
                    .participants
                    .ok_or_else(|| D::Error::missing_field("participants"))?,
                trimmed: fields.trimmed.unwrap_or_default(),
            }),
            _ => Err(fields.op),
        });
        Ok(Self { op, seq })
    }
}

impl<'de> Deserialize<'de> for Known<ChatOp> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Ok(KnownChatOp::deserialize(deserializer)?.op)
    }
}
