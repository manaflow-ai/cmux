//! `conversation.events`: one conversation's changes in commit order, plus
//! its live typing and draft items. The cursor is {generation: conversation
//! id, revision: conversation rev}; the owner raises rev by exactly one per
//! committed op, so a missed rev is detected and ends the stream with `gap`.

use crate::panic_free::JsonFields;
use std::sync::Arc;
use std::sync::mpsc::RecvTimeoutError;

use serde_json::{Value, json};

use super::{EventsStart, owner_error};
use crate::conversation_store::ConversationEvent;
use crate::resource_router::ParsedResourceRequest;
use crate::server::MuxClientRegistryExt as _;
use crate::server::message_writer::long_connection::stream_start_error;
use crate::server::remote_relay::MuxRemoteRelayExt;
use crate::server::{
    MessageWriter, Mux, MuxEvent, ResourceError, ResourceOperation, register_resource_outbound,
    resource_stream_end, resource_stream_id, send_resource_stream_item,
};
use crate::stream_interrupt::StreamInterrupt;

const OPERATION: ResourceOperation = ResourceOperation::ConversationEvents;
const RECOVERY: &str = "reopen conversation.events with the last cursor";

/// Validates the request, subscribes, reads the snapshot and registers the
/// stream. Subscribing before the read means no commit falls between them:
/// changes at or below the snapshot's rev are dropped by [`step`].
pub(super) fn prepare(
    mux: &Arc<Mux>,
    client: u64,
    writer: &MessageWriter,
    request: &ParsedResourceRequest,
) -> Result<(Value, EventsStart), ResourceError> {
    let principal = mux.conversation_principal(client);
    let fields = &Value::Object(request.fields.clone());
    let conversation = fields["conversation"].as_str().unwrap_or_default().to_owned();
    let tail = fields["tail"].as_u64().and_then(|t| u32::try_from(t).ok()).unwrap_or(50);
    let stream_id = resource_stream_id(request)?;
    // Conversation events only: the stream reads nothing else, and every
    // other daemon event filled its bounded mailbox while its reader was
    // slow, which ended the stream with a gap it did not have.
    let events = mux.subscribe_conversations();
    let (summary, messages) = mux
        .with_conversations(|store| {
            store.check_typing(&conversation, &principal)?;
            store.snapshot(&conversation, tail.max(1))
        })
        .map_err(|error| owner_error(OPERATION, &conversation, "", error))?;
    let rev = summary.rev;
    let current = cursor(&conversation, rev);
    let reset = match fields.get("cursor") {
        None => Some("initial"),
        Some(requested) => {
            let generation = requested.field("generation").as_str().unwrap_or_default();
            let revision = requested.field("revision").as_str().and_then(|r| r.parse::<u64>().ok());
            match revision {
                _ if generation != conversation => {
                    return Err(invalid_cursor(
                        requested,
                        &current,
                        "the cursor names another conversation",
                    ));
                }
                Some(revision) if revision > rev => {
                    return Err(invalid_cursor(
                        requested,
                        &current,
                        "the cursor is ahead of the conversation",
                    ));
                }
                Some(revision) if revision == rev => None,
                Some(_) => Some("cursor_expired"),
                None => {
                    return Err(invalid_cursor(
                        requested,
                        &current,
                        "the cursor revision is not a decimal",
                    ));
                }
            }
        }
    };
    let messages = if tail == 0 { Vec::new() } else { messages };
    let typing = mux.conversation_typing(&conversation);
    let initial = reset.map(|reason| {
        json!({
            "type": "snapshot",
            "reset_reason": reason,
            "conversation": summary,
            "messages": messages,
            "typing": typing,
        })
    });
    let overflow =
        resource_stream_end(&stream_id, "gap", Some(current.clone()), Some(RECOVERY), None);
    let outbound = writer
        .start_stream(&overflow)
        .map_err(|error| stream_start_error(OPERATION.wire_name(), &error))?;
    let (canceled, worker_permit) =
        register_resource_outbound(mux, client, &stream_id, &outbound, OPERATION.wire_name())?;
    Ok((
        json!({"stream_id": stream_id, "cursor": current}),
        EventsStart {
            stream_id,
            outbound,
            canceled,
            _worker_permit: worker_permit,
            conversation,
            principal,
            events,
            initial,
            rev,
        },
    ))
}

fn invalid_cursor(requested: &Value, current: &Value, reason: &str) -> ResourceError {
    let requested = json!({
        "generation": requested.field("generation").as_str().unwrap_or_default(),
        "revision": requested.field("revision").as_str().unwrap_or("0"),
    });
    ResourceError::new(
        "cursor.invalid",
        reason,
        json!({"requested": requested, "current": current, "reason": reason}),
        false,
    )
}

fn cursor(conversation: &str, rev: u64) -> Value {
    json!({"generation": conversation, "revision": rev.to_string()})
}

pub(super) fn start(mux: Arc<Mux>, client: u64, writer: MessageWriter, start: EventsStart) {
    let stream_id = start.stream_id.clone();
    let outbound = start.outbound.clone();
    let (worker_mux, worker_writer) = (mux.clone(), writer.clone());
    let spawned = std::thread::Builder::new()
        .name("mux-resource-conversation-events".into())
        .stack_size(crate::server::RESOURCE_WORKER_STACK_BYTES)
        .spawn(move || run(&worker_mux, client, &worker_writer, start));
    if spawned.is_err() {
        let _ = mux.control_clients().take_resource_stream(client, &stream_id);
        let error = ResourceError::operation_failed(
            OPERATION.wire_name(),
            "could not start the conversation event stream",
            json!({}),
        );
        let end = resource_stream_end(
            &stream_id,
            "error",
            None,
            Some(RECOVERY),
            Some((OPERATION, error)),
        );
        let _ = writer.send_terminal(&end, &outbound);
    }
}

pub(super) fn run(mux: &Arc<Mux>, client: u64, writer: &MessageWriter, mut stream: EventsStart) {
    let mut sequence = 1_u64;
    // A remote device's items leave out the rows that name an incognito workspace's objects,
    // judged again at each item (`incognito_remote.rs`).
    let mut incognito = crate::server::incognito_remote::StreamFilter::start(mux, client);
    if let Some(mut item) = stream.initial.take() {
        incognito.prune(mux, &mut item);
        let at = cursor(&stream.conversation, stream.rev);
        if stream.cancelled()
            || !send_resource_stream_item(
                writer,
                &stream.outbound,
                &stream.stream_id,
                sequence,
                &at,
                item,
            )
        {
            mux.control_clients().finish_resource_stream(
                client,
                &stream.stream_id,
                stream.outbound.id,
            );
            return;
        }
        sequence += 1;
    }
    let interrupt = StreamInterrupt::new();
    writer.register_interrupt(&interrupt);
    stream.outbound.register_interrupt(&interrupt);
    stream.events.wake_on(&interrupt);
    loop {
        if stream.stopped(writer) {
            break;
        }
        let event = match stream.events.recv_until_interrupted(&interrupt) {
            Ok(MuxEvent::Conversation(event)) => event,
            Ok(_) | Err(RecvTimeoutError::Timeout) => continue,
            Err(RecvTimeoutError::Disconnected) => {
                // The mailbox closes only when it overflowed (or the mux is
                // gone): the stream missed changes.
                end_with_gap(writer, &stream);
                break;
            }
        };
        if !still_member(mux, client, &stream, &event) {
            let end = resource_stream_end(
                &stream.stream_id,
                "closed",
                Some(cursor(&stream.conversation, stream.rev)),
                Some("the connection no longer takes part in the conversation"),
                None,
            );
            let _ = writer.send_terminal(&end, &stream.outbound);
            break;
        }
        match step(&stream.conversation, &mut stream.rev, &event) {
            Step::Skip => {}
            Step::Gap => {
                end_with_gap(writer, &stream);
                break;
            }
            Step::Item(mut item) => {
                incognito.prune(mux, &mut item);
                let at = cursor(&stream.conversation, stream.rev);
                if !send_resource_stream_item(
                    writer,
                    &stream.outbound,
                    &stream.stream_id,
                    sequence,
                    &at,
                    item,
                ) {
                    break;
                }
                sequence += 1;
            }
        }
    }
    mux.control_clients().finish_resource_stream(client, &stream.stream_id, stream.outbound.id);
}

/// Whether the stream's principal still reads the conversation: the
/// connection keeps its principal (a replaced agent token ends a binding),
/// and a summary change still lists it.
fn still_member(mux: &Mux, client: u64, stream: &EventsStart, event: &ConversationEvent) -> bool {
    if mux.conversation_principal(client) != stream.principal {
        return false;
    }
    let ConversationEvent::Changed { conversation, change, .. } = event else { return true };
    if *conversation != stream.conversation
        || change.get("kind").and_then(Value::as_str) != Some("conversation")
    {
        return true;
    }
    change.pointer("/conversation/participants").and_then(Value::as_array).is_none_or(|all| {
        all.iter().any(|p| p.get("id").and_then(Value::as_str) == Some(stream.principal.as_str()))
    })
}

fn end_with_gap(writer: &MessageWriter, stream: &EventsStart) {
    let at = cursor(&stream.conversation, stream.rev);
    let end = resource_stream_end(&stream.stream_id, "gap", Some(at), Some(RECOVERY), None);
    let _ = writer.send_terminal(&end, &stream.outbound);
}

#[derive(Debug, PartialEq)]
pub(super) enum Step {
    Skip,
    Item(Value),
    Gap,
}

/// The stream item of `event` for `conversation` whose last delivered rev is
/// `rev`. A committed change at or below `rev` was in the snapshot; one
/// above `rev + 1` means a commit was missed.
pub(super) fn step(conversation: &str, rev: &mut u64, event: &ConversationEvent) -> Step {
    match event {
        ConversationEvent::Changed { conversation: of, rev: at, change, .. }
            if of == conversation =>
        {
            if *at <= *rev {
                return Step::Skip;
            }
            if *at != *rev + 1 {
                return Step::Gap;
            }
            *rev = *at;
            let base = |kind: &str| json!({"type": kind, "conversation": conversation, "rev": at});
            match change.get("kind").and_then(Value::as_str) {
                Some(kind @ ("message" | "message-updated")) => {
                    let mut item =
                        base(if kind == "message" { "message" } else { "message_updated" });
                    item.insert("message", change.field("message").clone());
                    Step::Item(item)
                }
                Some("read-cursor") => {
                    let mut item = base("read_cursor");
                    item.insert("participant", change.field("participant").clone());
                    item.insert("seq", change.field("seq").clone());
                    Step::Item(item)
                }
                Some("conversation") => {
                    let mut item = base("conversation");
                    item.insert("summary", change.field("conversation").clone());
                    Step::Item(item)
                }
                _ => Step::Skip,
            }
        }
        ConversationEvent::Typing { conversation: of, participant, on } if of == conversation => {
            Step::Item(
                json!({"type": "typing", "conversation": of, "participant": participant, "on": on}),
            )
        }
        ConversationEvent::Draft { conversation: of, item, .. } if of == conversation => {
            Step::Item(item.clone())
        }
        _ => Step::Skip,
    }
}
