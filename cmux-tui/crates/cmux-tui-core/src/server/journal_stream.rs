//! Session journal streams: the journal extension requests (page reads,
//! cursors, remote record redaction), the bounded and live journal stream
//! (prepare, start, run, bounded replay completion). Filters live in
//! `journal_filter`.

use super::LOCAL_JOURNAL_PRINCIPAL;
use super::MessageWriter;
use super::OutboundStream;
use super::ResourceWorkerPermit;
use super::journal_filter::{JournalCompiledRegex, JournalStreamFilter};
use super::message_writer::long_connection::stream_start_error;
use super::register_resource_outbound;
use super::resource_session_id;
use super::resource_stream_end;
use super::resource_stream_id;
use super::send_resource_stream_item;
use super::session_stream;
use crate::JournalSensitivity;
use crate::JournalSubject;
use crate::Mux;
use crate::journal_kernel::JournalDocument;
use crate::journal_kernel::SharedJournalPage;
use crate::journal_kernel::SharedJournalRead;
use crate::panic_free::JsonFields;
use crate::resource::ResourceError;
use crate::resource::ResourceOperation;
use crate::resource::SessionPublicId;
use crate::resource::StreamPublicId;
use crate::resource::WireDecimal;
use crate::stream_interrupt::StreamInterrupt;
use cmux_scope::ThreadBuilderExt as _;
use serde_json::Value;
use serde_json::json;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;

// retry-prompt-ok: a stream `gap` end's hint to the client program, which
// reopens the stream from the cursor by itself; no person reads or acts on it.
const GAP_HINT: &str = "reconnect with the last journal cursor";
// retry-prompt-ok: the same client-program hint for a cursor past retention.
const RETAINED_GAP_HINT: &str = "reconnect from a retained journal cursor";

const JOURNAL_STREAM_PAGE_SIZE: usize = 1024;

pub(super) struct SessionJournalStreamStart {
    pub(super) stream_id: StreamPublicId,
    pub(super) outbound: OutboundStream,
    pub(super) canceled: Arc<AtomicBool>,
    pub(super) _worker_permit: ResourceWorkerPermit,
    pub(super) session_id: SessionPublicId,
    pub(super) next_sequence: u64,
    pub(super) last_sequence: u64,
    pub(super) through_sequence: Option<u64>,
    pub(super) epoch: u64,
    pub(super) filter: JournalStreamFilter,
    pub(super) indexed_subjects: Option<Vec<JournalSubject>>,
    pub(super) reader: Option<crate::workspace_registry::SessionJournalReader>,
    pub(super) shared_fanout: bool,
    pub(super) remote_redacted: bool,
    /// Held for the stream's life when it follows the journal and its kind
    /// filter can match the rows of a terminal's live facts: while it lives
    /// they are rows (`mux/terminal_live.rs`).
    pub(super) _terminal_progress_rows: Option<crate::mux::TerminalProgressFollower>,
    /// Held for the stream's life when it follows the journal: while it
    /// lives, a report that changes no durable state is still appended when
    /// the stream's filter would let its row through
    /// (`mux/agent_hooks_at_rest.rs`).
    pub(super) _follower: Option<crate::mux::JournalRowFollower>,
    /// What a remote device's stream leaves out: a record of an incognito
    /// workspace, judged again at each record (`incognito_remote.rs`).
    pub(super) incognito: super::incognito_remote::StreamFilter,
}

fn journal_cursor(session_id: &SessionPublicId, sequence: u64) -> Value {
    json!({
        "generation":session_id,
        "revision":sequence.to_string(),
    })
}

fn remote_journal_record_value(document: &JournalDocument) -> Value {
    let Value::Object(mut object) = document.wire_value().clone() else {
        return Value::Null;
    };
    object.insert("authority".into(), Value::Null);
    object.insert("causation_id".into(), Value::Null);
    object.insert("correlation_id".into(), Value::Null);
    Value::Object(object)
}

pub(super) fn handle_journal_extension_request(
    mux: &Arc<Mux>,
    request: &crate::resource_router::ParsedResourceRequest,
) -> Result<Value, ResourceError> {
    let session_id = resource_session_id(mux, &request.selectors)?;
    let origin = LOCAL_JOURNAL_PRINCIPAL;
    match request.envelope.operation {
        ResourceOperation::SessionJournalProducerList => mux
            .userland_journal_producer_manifests()
            .map(|producers| json!({"producers":producers}))
            .map_err(|error| journal_extension_error("session.journal.producer.list", error)),
        ResourceOperation::SessionJournalProducerPut => {
            let manifest = serde_json::from_value::<crate::JournalProducerManifest>(
                request.fields.get("manifest").cloned().unwrap_or_default(),
            )
            .map_err(|error| {
                eprintln!("cmux-tui: invalid journal producer manifest: {error}");
                ResourceError::validation_invalid(
                    Some("manifest"),
                    "journal producer manifest is invalid",
                )
            })?;
            let idempotency_key = super::wire_values::required_idempotency_key(request)?;
            mux.put_journal_producer(&manifest, origin, idempotency_key)
                .map(|commit| {
                    json!({
                        "value":{
                            "producer_id":manifest.producer_id,
                            "manifest_version":manifest.manifest_version,
                            "namespace":manifest.namespace,
                            "sequence":commit.sequence.to_string(),
                            "event_id":commit.event_id,
                        },
                        "generation":session_id,
                        "revision":commit.sequence.to_string(),
                        "replayed":commit.replayed,
                    })
                })
                .map_err(|error| journal_extension_error("session.journal.producer.put", error))
        }
        ResourceOperation::SessionJournalAppend => {
            let ingress = serde_json::from_value::<crate::JournalIngress>(
                request.fields.get("event").cloned().unwrap_or_default(),
            )
            .map_err(|error| {
                ResourceError::validation_invalid(
                    Some("event"),
                    format!("journal event is invalid: {error}"),
                )
            })?;
            super::command_history::refuse_reserved_producer(&ingress)?;
            // A turn-start hook's prompt rides beside the event, memory only: kept before the
            // commit so the agent change the commit folds already carries it, put back when the
            // append fails or replays, never journaled.
            let noted = request
                .fields
                .get("live_prompt")
                .and_then(Value::as_str)
                .filter(|_| ingress.producer_id == crate::AGENT_HOOK_PRODUCER_ID)
                .and_then(|prompt| {
                    let terminal = ingress
                        .subjects
                        .iter()
                        .find(|subject| subject.kind == "terminal")
                        .and_then(|subject| {
                            crate::resource::TerminalPublicId::parse(subject.id.clone()).ok()
                        })?;
                    let previous = mux.note_agent_prompt(&terminal, prompt)?;
                    Some((terminal, previous))
                });
            // A finished turn's last message rides the same way, for its banner's preview: the
            // commit's notification event takes it, and whatever it did not take goes. It is
            // the terminal's last reply only after a new commit: a failed or replayed append
            // puts the one before it back.
            let reply = request
                .fields
                .get("live_reply")
                .and_then(Value::as_str)
                .filter(|_| ingress.producer_id == crate::AGENT_HOOK_PRODUCER_ID)
                .and_then(|reply| {
                    let terminal = ingress
                        .subjects
                        .iter()
                        .find(|subject| subject.kind == "terminal")
                        .and_then(|subject| {
                            crate::resource::TerminalPublicId::parse(subject.id.clone()).ok()
                        })?;
                    let noted = mux.note_agent_reply(&terminal, reply)?;
                    Some((terminal, noted))
                });
            // A question hook's question rides the same way, for the phone's answer card.
            let question = request
                .fields
                .get("live_question")
                .and_then(Value::as_str)
                .filter(|_| ingress.producer_id == crate::AGENT_HOOK_PRODUCER_ID)
                .and_then(|question| {
                    let terminal = ingress
                        .subjects
                        .iter()
                        .find(|subject| subject.kind == "terminal")
                        .and_then(|subject| {
                            crate::resource::TerminalPublicId::parse(subject.id.clone()).ok()
                        })?;
                    mux.note_agent_question(&terminal, question).then_some(terminal)
                });
            // An approval hook's approval rides the same way, for the phone's Allow / Deny card.
            let approval = request
                .fields
                .get("live_approval")
                .and_then(Value::as_str)
                .filter(|_| ingress.producer_id == crate::AGENT_HOOK_PRODUCER_ID)
                .and_then(|approval| {
                    let terminal = ingress
                        .subjects
                        .iter()
                        .find(|subject| subject.kind == "terminal")
                        .and_then(|subject| {
                            crate::resource::TerminalPublicId::parse(subject.id.clone()).ok()
                        })?;
                    mux.note_agent_approval(&terminal, approval).then_some(terminal)
                });
            let idempotency_key = super::wire_values::required_idempotency_key(request)?;
            let appended = mux.append_journal_ingress(&ingress, origin, idempotency_key);
            if let Some((terminal, previous)) = noted
                && !appended.as_ref().is_ok_and(|commit| !commit.replayed)
            {
                mux.restore_agent_prompt(&terminal, previous);
            }
            if let Some((terminal, noted)) = reply {
                mux.forget_agent_reply(&terminal);
                // A replayed append is a hook's retry of an older turn: its reply is not the
                // terminal's last one.
                if !appended.as_ref().is_ok_and(|commit| !commit.replayed) {
                    mux.restore_agent_reply(&terminal, noted);
                }
            }
            if let Some(terminal) = question {
                mux.forget_noted_agent_question(&terminal);
            }
            if let Some(terminal) = approval {
                mux.forget_noted_agent_approval(&terminal);
            }
            appended
                .map(|commit| {
                    json!({
                        "value":{
                            "producer_id":ingress.producer_id,
                            "sequence":commit.sequence.to_string(),
                            "event_id":commit.event_id,
                        },
                        "generation":session_id,
                        "revision":commit.sequence.to_string(),
                        "replayed":commit.replayed,
                    })
                })
                .map_err(|error| journal_extension_error("session.journal.append", error))
        }
        ResourceOperation::SessionJournalHookList => mux
            .journal_hook_states()
            .map(|hooks| {
                json!({
                    "hooks":hooks.into_iter().map(|hook| json!({
                        "manifest":hook.manifest,
                        "enabled":hook.enabled,
                        "cursor":journal_cursor(&session_id, hook.cursor_sequence),
                    })).collect::<Vec<_>>()
                })
            })
            .map_err(|error| journal_extension_error("session.journal.hook.list", error)),
        ResourceOperation::SessionJournalHookPut => {
            let manifest = serde_json::from_value::<crate::JournalHookManifest>(
                request.fields.get("manifest").cloned().unwrap_or_default(),
            )
            .map_err(|error| {
                eprintln!("cmux-tui: invalid journal hook manifest: {error}");
                ResourceError::validation_invalid(
                    Some("manifest"),
                    "journal hook manifest is invalid",
                )
            })?;
            let idempotency_key = super::wire_values::required_idempotency_key(request)?;
            mux.put_journal_hook(&manifest, origin, idempotency_key)
                .map(|commit| {
                    json!({
                        "value":{
                            "hook_id":manifest.hook_id,
                            "manifest_version":manifest.manifest_version,
                            "sequence":commit.sequence.to_string(),
                            "event_id":commit.event_id,
                        },
                        "generation":session_id,
                        "revision":commit.sequence.to_string(),
                        "replayed":commit.replayed,
                    })
                })
                .map_err(|error| journal_extension_error("session.journal.hook.put", error))
        }
        ResourceOperation::SessionJournalCheckpointCreate => {
            let idempotency_key = super::wire_values::required_idempotency_key(request)?;
            mux.create_journal_checkpoint(origin, idempotency_key)
                .map(|commit| {
                    let checkpoint = commit.checkpoint;
                    json!({
                        "value":{
                            "checkpoint_id":checkpoint.checkpoint_id,
                            "source_sequence":checkpoint.source_sequence.to_string(),
                            "reducer_version":checkpoint.reducer_version,
                            "sha256":checkpoint.sha256,
                            "created_at_ms":checkpoint.created_at_ms.to_string(),
                            "content_refs":checkpoint.content_refs,
                            "sequence":commit.journal.sequence.to_string(),
                            "event_id":commit.journal.event_id,
                        },
                        "generation":session_id,
                        "revision":commit.journal.sequence.to_string(),
                        "replayed":commit.journal.replayed,
                    })
                })
                .map_err(|error| {
                    journal_extension_error("session.journal.checkpoint.create", error)
                })
        }
        ResourceOperation::SessionJournalCheckpointList => mux
            .journal_checkpoints()
            .map(|checkpoints| {
                json!({"checkpoints":checkpoints.into_iter().map(|checkpoint| json!({
                    "checkpoint_id":checkpoint.checkpoint_id,
                    "source_sequence":checkpoint.source_sequence.to_string(),
                    "reducer_version":checkpoint.reducer_version,
                    "sha256":checkpoint.sha256,
                    "created_at_ms":checkpoint.created_at_ms.to_string(),
                    "content_refs":checkpoint.content_refs,
                })).collect::<Vec<_>>()})
            })
            .map_err(|error| journal_extension_error("session.journal.checkpoint.list", error)),
        ResourceOperation::SessionJournalRestorePreview => {
            let selector =
                request.fields.get("checkpoint").and_then(Value::as_str).unwrap_or("latest");
            mux.journal_restore_preview(selector)
                .map_err(|error| journal_extension_error("session.journal.restore.preview", error))
        }
        ResourceOperation::SessionJournalSegmentList => mux
            .journal_segments()
            .map(|segments| json!({"segments":segments}))
            .map_err(|error| journal_extension_error("session.journal.segment.list", error)),
        ResourceOperation::SessionJournalSegmentSeal => {
            let through_sequence = serde_json::from_value::<WireDecimal>(
                request.fields.get("through_sequence").cloned().unwrap_or_default(),
            )
            .map(WireDecimal::get)
            .map_err(|error| {
                ResourceError::validation_invalid(
                    Some("through_sequence"),
                    format!("segment through sequence is invalid: {error}"),
                )
            })?;
            let idempotency_key = super::wire_values::required_idempotency_key(request)?;
            mux.seal_journal_segments(through_sequence, origin, idempotency_key)
                .map(|commit| {
                    json!({
                        "value":{
                            "through_sequence":commit.through_sequence.to_string(),
                            "segments":commit.segments,
                            "sequence":commit.journal.sequence.to_string(),
                            "event_id":commit.journal.event_id,
                        },
                        "generation":session_id,
                        "revision":commit.journal.sequence.to_string(),
                        "replayed":commit.journal.replayed,
                    })
                })
                .map_err(|error| journal_extension_error("session.journal.segment.seal", error))
        }
        operation => Err(super::wire_values::unrouted_operation("journal extension", operation)),
    }
}

pub(super) fn journal_extension_error(operation: &str, error: anyhow::Error) -> ResourceError {
    let message = error.to_string();
    eprintln!("cmux-tui: {operation} failed: {error:#}");
    if error.downcast_ref::<crate::journal_checkpoint::RestorePreviewRefused>().is_some() {
        // The reason says what to do (a newer build's checkpoint, a session past the
        // terminal limit): it is the answer, whatever words it holds.
        return ResourceError::operation_failed(operation, message, json!({}));
    }
    if error.downcast_ref::<crate::journal_ingress::JournalCommitIndeterminate>().is_some() {
        // The helper must retry the same idempotency key until SQLite exposes
        // the authoritative result. A non-retryable operation failure would
        // make a later provider invocation allocate a new key and duplicate a
        // commit that completed after the first receipt window.
        return ResourceError::transport_closed(message);
    }
    if message.contains("idempotency key was retried with a different payload") {
        return ResourceError::idempotency_conflict("<redacted>", operation);
    }
    if message.contains("schema")
        || message.contains("manifest")
        || message.contains("namespace")
        || message.contains("producer")
        || message.contains("sensitivity")
        || message.contains("causation")
        || message.contains("payload")
    {
        return ResourceError::validation_invalid(None, "journal request is invalid");
    }
    ResourceError::operation_failed(operation, "journal operation failed", json!({}))
}

fn session_journal_page(
    mux: &Mux,
    reader: Option<&crate::workspace_registry::SessionJournalReader>,
    indexed_subjects: Option<&[JournalSubject]>,
    shared_fanout: bool,
    sequence: u64,
    limit: usize,
) -> anyhow::Result<SharedJournalRead> {
    if let Some(reader) = reader {
        if let Some(subjects) = indexed_subjects {
            let page = reader.after_subjects(sequence, limit, subjects)?;
            return Ok(SharedJournalRead::Page(SharedJournalPage {
                head_sequence: page.head_sequence,
                scanned_through: page.scanned_through,
                records: page.records.into_iter().map(JournalDocument::new).map(Arc::new).collect(),
            }));
        }
        let page = reader.after(sequence, limit)?;
        let scanned_through =
            page.records.last().map_or(page.head_sequence, |record| record.sequence);
        return Ok(SharedJournalRead::Page(SharedJournalPage {
            head_sequence: page.head_sequence,
            scanned_through,
            records: page.records.into_iter().map(JournalDocument::new).map(Arc::new).collect(),
        }));
    }
    if shared_fanout {
        return Ok(mux.shared_journal_after(sequence, limit));
    }
    let page = mux.session_journal_after(sequence, limit)?;
    let scanned_through = page.records.last().map_or(page.head_sequence, |record| record.sequence);
    Ok(SharedJournalRead::Page(SharedJournalPage {
        head_sequence: page.head_sequence,
        scanned_through,
        records: page.records.into_iter().map(JournalDocument::new).map(Arc::new).collect(),
    }))
}

pub(super) fn prepare_session_journal_stream(
    mux: &Arc<Mux>,
    client: u64,
    writer: &MessageWriter,
    request: &crate::resource_router::ParsedResourceRequest,
) -> Result<(Value, SessionJournalStreamStart), ResourceError> {
    let session_id = resource_session_id(mux, &request.selectors)?;
    let stream_id = resource_stream_id(request)?;
    let shared_fanout = mux.shared_journal_enabled();
    let epoch = if shared_fanout { mux.shared_journal_epoch() } else { mux.journal_event_epoch() };
    let head_sequence = mux.session_journal_head().map_err(|error| {
        eprintln!("cmux-tui: read session journal head: {error:#}");
        ResourceError::operation_failed(
            "session.journal.subscribe",
            "could not read the session journal",
            json!({}),
        )
    })?;
    let current_cursor = journal_cursor(&session_id, head_sequence);
    let requested_cursor = request
        .fields
        .get("cursor")
        .map(|cursor| {
            let generation = cursor.field("generation").as_str().ok_or_else(|| {
                ResourceError::validation_invalid(
                    Some("cursor.generation"),
                    "journal cursor generation is invalid",
                )
            })?;
            let sequence = serde_json::from_value::<WireDecimal>(cursor.field("revision").clone())
                .map(WireDecimal::get)
                .map_err(|_| {
                    ResourceError::validation_invalid(
                        Some("cursor.revision"),
                        "journal cursor revision is invalid",
                    )
                })?;
            Ok((generation, sequence))
        })
        .transpose()?;
    let last_sequence = if let Some((generation, sequence)) = requested_cursor {
        if generation != session_id.as_str() || sequence > head_sequence {
            return Err(ResourceError::new(
                "cursor.invalid",
                "journal cursor does not belong to this session position",
                json!({
                    "requested":{
                        "generation":generation,
                        "revision":sequence.to_string(),
                    },
                    "current":current_cursor,
                    "reason":if generation != session_id.as_str() {
                        "cursor belongs to a different session"
                    } else {
                        "cursor sequence is ahead of the journal"
                    },
                }),
                false,
            ));
        }
        sequence
    } else if request.fields.get("start").and_then(Value::as_str) == Some("beginning") {
        0
    } else {
        head_sequence
    };
    let through_sequence = request
        .fields
        .get("follow")
        .and_then(Value::as_bool)
        .is_some_and(|follow| !follow)
        .then_some(head_sequence);
    let reader = if shared_fanout && last_sequence < head_sequence {
        mux.session_journal_reader().map_err(|error| {
            eprintln!("cmux-tui: open session journal catch-up reader: {error:#}");
            ResourceError::operation_failed(
                "session.journal.subscribe",
                "could not open the session journal catch-up reader",
                json!({}),
            )
        })?
    } else {
        None
    };
    let remote_redacted = !mux.control_clients().is_unix(client);
    let mut filter = JournalStreamFilter::parse(request.fields.get("filter"))?;
    if remote_redacted {
        let requested_sensitivity = request
            .fields
            .get("filter")
            .and_then(Value::as_object)
            .and_then(|filter| filter.get("max_sensitivity"));
        if requested_sensitivity.and_then(Value::as_str) == Some("sensitive") {
            return Err(ResourceError::operation_failed(
                "session.journal.subscribe",
                "remote journal subscriptions are limited to metadata sensitivity",
                json!({"maximum_sensitivity":"metadata"}),
            ));
        }
        if filter.regex.as_ref().is_some_and(JournalCompiledRegex::exposes_payload_or_record) {
            return Err(ResourceError::operation_failed(
                "session.journal.subscribe",
                "remote journal regex can match only kind or subjects",
                json!({"allowed_regex_fields":["kind","subjects"]}),
            ));
        }
        filter.max_sensitivity = Some(JournalSensitivity::Metadata);
    }
    let indexed_subjects = filter.indexed_subjects();
    let opened_cursor = journal_cursor(&session_id, last_sequence);
    let overflow =
        resource_stream_end(&stream_id, "gap", Some(opened_cursor.clone()), Some(GAP_HINT), None);
    let outbound = writer
        .start_stream(&overflow)
        .map_err(|error| stream_start_error("session.journal.subscribe", &error))?;
    let (canceled, worker_permit) = register_resource_outbound(
        mux,
        client,
        &stream_id,
        &outbound,
        "session.journal.subscribe",
    )?;
    // A stream that follows gets a row for each live fact of a terminal from
    // here on. A bounded read ends at the head it found and follows nothing.
    // Taken last, so a refused request leaves nothing behind.
    let terminal_progress_rows = match through_sequence {
        None => mux.follow_terminal_progress_rows(|kind| filter.may_match_kind(kind)),
        Some(_) => None,
    };
    // A stream that follows is sent every row its filter lets through from
    // here on: while it lives, a report that changes no durable state is
    // still appended when the stream would be sent its row (its kind, at its
    // sensitivity). A bounded read ends at the head it found and follows
    // nothing. Taken last, so a refused request leaves nothing behind.
    let follower = through_sequence.is_none().then(|| {
        let gate = filter.row_gate();
        mux.follow_journal(
            crate::mux::JournalFollowerFilter {
                client,
                stream_id: stream_id.as_str().to_string(),
                remote: remote_redacted,
                kinds: gate.kinds(),
                max_sensitivity: gate.max_sensitivity(),
            },
            move |kind, sensitivity| gate.may_send(kind, sensitivity),
        )
    });
    Ok((
        json!({"stream_id":stream_id,"cursor":opened_cursor}),
        SessionJournalStreamStart {
            stream_id,
            outbound,
            canceled,
            _worker_permit: worker_permit,
            session_id,
            next_sequence: 0,
            last_sequence,
            through_sequence,
            epoch,
            filter,
            indexed_subjects,
            reader,
            shared_fanout,
            remote_redacted,
            _terminal_progress_rows: terminal_progress_rows,
            _follower: follower,
            incognito: super::incognito_remote::StreamFilter::start(mux, client),
        },
    ))
}

pub(super) fn start_session_journal_stream(
    mux: Arc<Mux>,
    client: u64,
    writer: MessageWriter,
    start: SessionJournalStreamStart,
) {
    let stream_id = start.stream_id.clone();
    let outbound = start.outbound.clone();
    let worker_mux = mux.clone();
    let worker_writer = writer.clone();
    let spawn = std::thread::Builder::new()
        .name("mux-resource-session-journal".into())
        .stack_size(super::RESOURCE_WORKER_STACK_BYTES)
        .spawn_erased(move || {
            run_session_journal_stream(&worker_mux, client, &worker_writer, start);
        });
    if spawn.is_err() {
        let _ = mux.control_clients().take_resource_stream(client, &stream_id);
        let end = resource_stream_end(
            &stream_id,
            "error",
            None,
            Some("open a new session journal stream"),
            Some((
                ResourceOperation::SessionJournalSubscribe,
                ResourceError::operation_failed(
                    "session.journal.subscribe",
                    "could not start the session journal stream",
                    json!({}),
                ),
            )),
        );
        let _ = writer.send_terminal(&end, &outbound);
    }
}

pub(super) fn run_session_journal_stream(
    mux: &Arc<Mux>,
    client: u64,
    writer: &MessageWriter,
    mut stream: SessionJournalStreamStart,
) {
    let interrupt = StreamInterrupt::new();
    writer.register_interrupt(&interrupt);
    stream.outbound.register_interrupt(&interrupt);
    mux.wake_journal_waiters_on(&interrupt);
    'stream: loop {
        if session_stream::stopped(&stream.canceled, writer, &stream.outbound) {
            break;
        }
        if complete_bounded_journal_replay(writer, &stream) {
            break;
        }
        loop {
            let page = match session_journal_page(
                mux,
                stream.reader.as_ref(),
                stream.indexed_subjects.as_deref(),
                stream.shared_fanout,
                stream.last_sequence,
                JOURNAL_STREAM_PAGE_SIZE,
            ) {
                Ok(SharedJournalRead::Page(page)) => page,
                Ok(SharedJournalRead::Gap { .. } | SharedJournalRead::Unavailable)
                    if stream.shared_fanout && stream.reader.is_none() =>
                {
                    match mux.session_journal_reader() {
                        Ok(Some(reader)) => {
                            stream.reader = Some(reader);
                            continue;
                        }
                        Ok(None) | Err(_) => {
                            let end = resource_stream_end(
                                &stream.stream_id,
                                "gap",
                                Some(journal_cursor(&stream.session_id, stream.last_sequence)),
                                Some(GAP_HINT),
                                None,
                            );
                            let _ = writer.send_terminal(&end, &stream.outbound);
                            break 'stream;
                        }
                    }
                }
                Ok(SharedJournalRead::Gap { .. } | SharedJournalRead::Unavailable) => {
                    let end = resource_stream_end(
                        &stream.stream_id,
                        "gap",
                        Some(journal_cursor(&stream.session_id, stream.last_sequence)),
                        Some(GAP_HINT),
                        None,
                    );
                    let _ = writer.send_terminal(&end, &stream.outbound);
                    break 'stream;
                }
                Err(_) => {
                    let end = resource_stream_end(
                        &stream.stream_id,
                        "gap",
                        Some(journal_cursor(&stream.session_id, stream.last_sequence)),
                        Some(GAP_HINT),
                        None,
                    );
                    let _ = writer.send_terminal(&end, &stream.outbound);
                    break 'stream;
                }
            };
            let head_sequence = page.head_sequence;
            let scanned_through = page.scanned_through;
            if page.records.is_empty() {
                stream.last_sequence = stream.last_sequence.max(
                    stream
                        .through_sequence
                        .map_or(scanned_through, |through| scanned_through.min(through)),
                );
                if complete_bounded_journal_replay(writer, &stream) {
                    break 'stream;
                }
                if stream.last_sequence < head_sequence {
                    let end = resource_stream_end(
                        &stream.stream_id,
                        "gap",
                        Some(journal_cursor(&stream.session_id, stream.last_sequence)),
                        Some(RETAINED_GAP_HINT),
                        None,
                    );
                    let _ = writer.send_terminal(&end, &stream.outbound);
                    break 'stream;
                }
                if stream.shared_fanout && stream.reader.is_some() {
                    switch_to_shared_journal(mux, &mut stream);
                    continue;
                }
                break;
            }
            for document in page.records {
                let record_sequence = document.record.sequence;
                if stream
                    .through_sequence
                    .is_some_and(|through_sequence| record_sequence > through_sequence)
                {
                    stream.last_sequence = stream.through_sequence.unwrap_or(record_sequence);
                    if complete_bounded_journal_replay(writer, &stream) {
                        break 'stream;
                    }
                }
                let mut record = (stream.filter.matches(&document)).then(|| {
                    if stream.remote_redacted {
                        remote_journal_record_value(&document)
                    } else {
                        document.wire_value().clone()
                    }
                });
                // A record of an incognito workspace is skipped for a remote device, as one the
                // filter does not match is; the rest leave out its rows.
                if let Some(value) = &mut record {
                    if stream.incognito.hides(mux, value) {
                        record = None;
                    } else {
                        stream.incognito.prune(mux, value);
                    }
                }
                if let Some(record) = record {
                    let cursor = journal_cursor(&stream.session_id, record_sequence);
                    if stream.canceled.load(Ordering::Acquire)
                        || !send_resource_stream_item(
                            writer,
                            &stream.outbound,
                            &stream.stream_id,
                            stream.next_sequence,
                            &cursor,
                            record,
                        )
                    {
                        mux.control_clients().finish_resource_stream(
                            client,
                            &stream.stream_id,
                            stream.outbound.id,
                        );
                        return;
                    }
                    stream.next_sequence = stream.next_sequence.saturating_add(1);
                }
                stream.last_sequence = record_sequence;
                let end = resource_stream_end(
                    &stream.stream_id,
                    "gap",
                    Some(journal_cursor(&stream.session_id, stream.last_sequence)),
                    Some(GAP_HINT),
                    None,
                );
                let _ = writer.update_stream_overflow(&stream.outbound, &end);
                if complete_bounded_journal_replay(writer, &stream) {
                    break 'stream;
                }
            }
            if scanned_through > stream.last_sequence {
                stream.last_sequence = stream
                    .through_sequence
                    .map_or(scanned_through, |through| scanned_through.min(through));
                let end = resource_stream_end(
                    &stream.stream_id,
                    "gap",
                    Some(journal_cursor(&stream.session_id, stream.last_sequence)),
                    Some(GAP_HINT),
                    None,
                );
                let _ = writer.update_stream_overflow(&stream.outbound, &end);
                if complete_bounded_journal_replay(writer, &stream) {
                    break 'stream;
                }
            }
            if stream.last_sequence >= head_sequence {
                if stream.shared_fanout && stream.reader.is_some() {
                    switch_to_shared_journal(mux, &mut stream);
                    continue;
                }
                break;
            }
        }
        loop {
            if session_stream::stopped(&stream.canceled, writer, &stream.outbound) {
                break 'stream;
            }
            let epoch = if stream.shared_fanout && stream.reader.is_none() {
                mux.wait_for_shared_journal_until_interrupted(stream.epoch, &interrupt)
            } else {
                mux.wait_for_journal_event_until_interrupted(stream.epoch, &interrupt)
            };
            if epoch != stream.epoch {
                stream.epoch = epoch;
                break;
            }
        }
    }
    mux.control_clients().finish_resource_stream(client, &stream.stream_id, stream.outbound.id);
}

/// A stream that caught up on its database reader reads the shared ring
/// from here on. It takes the ring's epoch first and the caller reads the
/// ring once more before it waits: a record the ring published after the
/// last database page is then either in that read or past the epoch, so the
/// stream never waits for a later commit to deliver it.
fn switch_to_shared_journal(mux: &Mux, stream: &mut SessionJournalStreamStart) {
    #[cfg(test)]
    if let Some(hook) = mux
        .journal_stream_before_ring_switch
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone()
    {
        hook();
    }
    stream.reader = None;
    stream.epoch = mux.shared_journal_epoch();
}

fn complete_bounded_journal_replay(
    writer: &MessageWriter,
    stream: &SessionJournalStreamStart,
) -> bool {
    let Some(through_sequence) = stream.through_sequence else {
        return false;
    };
    if stream.last_sequence < through_sequence {
        return false;
    }
    let end = resource_stream_end(
        &stream.stream_id,
        "completed",
        Some(journal_cursor(&stream.session_id, through_sequence)),
        None,
        None,
    );
    let _ = writer.send_ordered_terminal(&end, &stream.outbound);
    true
}
