use crate::transport::{FrameTransport, NetError};
use cmuxd_proto::{EventRecord, EventSeq, Request, StreamFrame};
use serde_json::json;

/// Monotonic client-side `EventSeq` cursor ensuring zero dropped and zero duplicated events.
#[derive(Debug, Default, Clone, Copy)]
pub struct ResumeCursor {
    last_seen: EventSeq,
}

impl ResumeCursor {
    pub fn new(last_seen: EventSeq) -> Self {
        Self { last_seen }
    }

    pub fn last_seen(&self) -> EventSeq {
        self.last_seen
    }

    /// Accept an incoming event only if `record.seq > last_seen`, advancing the cursor.
    pub fn accept(&mut self, record: EventRecord) -> Option<EventRecord> {
        if record.seq <= self.last_seen {
            return None;
        }
        self.last_seen = record.seq;
        Some(record)
    }
}

/// Client helper: send a `events.subscribe` resume request starting strictly after `cursor.last_seen()`.
pub async fn send_resume_subscribe<T: FrameTransport>(
    transport: &mut T,
    cursor: &ResumeCursor,
) -> Result<EventSeq, NetError> {
    let req = StreamFrame::Request(Request::new(
        "resume-sub",
        "events.subscribe",
        json!({ "after_seq": cursor.last_seen().as_u64() }),
    ));
    transport.send_frame(&req).await?;
    match transport.recv_frame().await? {
        Some(StreamFrame::SubscribeAck { head_seq, .. }) => Ok(head_seq),
        other => Err(NetError::Codec(format!(
            "expected SubscribeAck on resume, got {other:?}"
        ))),
    }
}

/// Server helper: handle an `events.subscribe` frame, send `SubscribeAck`, and replay all events
/// strictly after `after_seq`.
pub async fn handle_resume_subscribe<T, F>(
    transport: &mut T,
    fetch_after: F,
) -> Result<usize, NetError>
where
    T: FrameTransport,
    F: FnOnce(EventSeq) -> (Vec<EventRecord>, EventSeq),
{
    let Some(StreamFrame::Request(req)) = transport.recv_frame().await? else {
        return Err(NetError::Codec("expected subscribe request frame".into()));
    };
    let after = EventSeq(
        req.params
            .get("after_seq")
            .and_then(|v| v.as_u64())
            .unwrap_or(0),
    );
    let (events, head_seq) = fetch_after(after);
    transport
        .send_frame(&StreamFrame::SubscribeAck {
            from_seq: after,
            head_seq,
        })
        .await?;
    let count = events.len();
    for ev in events {
        transport.send_frame(&StreamFrame::Event(ev)).await?;
    }
    Ok(count)
}
