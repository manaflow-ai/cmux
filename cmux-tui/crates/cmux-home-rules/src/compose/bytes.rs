//! Zero-DOM bytes dispatch for all `compose.*` ops.

use super::*;
use crate::ops::{self, OpError};
use serde::Serialize;

#[derive(Serialize)]
struct SuggestionsOut {
    source: Option<routing::SuggestionSource>,
    choices: Option<Vec<routing::Choice>>,
}

#[derive(Serialize)]
struct ScopeOut {
    scope: Vec<String>,
    changed: bool,
}

#[derive(Serialize)]
struct OutcomeOut {
    outcome: group::Outcome,
    succeeded: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct RemovePersonOut<T> {
    person: T,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct RemoveOutcomeOut {
    outcome: group::Outcome,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SeatImpactOut {
    impact: directory::SeatImpact,
    allows_sending: bool,
}

/// Runs `compose.NAME` directly from request JSON bytes to reply JSON bytes without `Value` trees.
pub fn call_bytes(name: &str, bytes: &[u8]) -> Option<Result<Vec<u8>, OpError>> {
    match name {
        "address.parse" => ops::typed_bytes_ok(bytes, |r: AddressRequest| {
            text::parse_address(&r.text, r.calling_code.as_deref().unwrap_or("1"))
        }),
        "draft.state" => ops::typed_bytes_ok(bytes, |r: draft::DraftRequest| r.draft.state()),
        "draft.add" => ops::typed_bytes_ok(bytes, |r: draft::AddRequest| {
            let mut d = r.draft;
            let before = d.clone();
            d.add(r.recipient);
            let changed = d != before;
            draft::Changed { draft: d, changed }
        }),
        "draft.commit" => ops::typed_bytes_ok(bytes, |r: draft::ContactsRequest| {
            let mut d = r.draft;
            let changed = d.commit(&r.contacts);
            draft::Changed { draft: d, changed }
        }),
        "draft.deleteBackward" => ops::typed_bytes_ok(bytes, |r: draft::DraftRequest| {
            let mut d = r.draft;
            let changed = d.delete_backward();
            draft::Changed { draft: d, changed }
        }),
        "draft.remove" => ops::typed_bytes_ok(bytes, |r: draft::RemoveRequest| {
            let mut d = r.draft;
            let changed = r.index < d.tokens.len();
            d.remove(r.index);
            draft::Changed { draft: d, changed }
        }),
        "draft.resolve" => ops::typed_bytes_ok(bytes, |r: draft::ResolveRequest| {
            draft::resolve(&r.text, &r.contacts)
        }),
        "draft.suggestions" => {
            ops::typed_bytes_ok_sized(bytes, 512, |r: draft::ContactsRequest| {
                r.draft.suggestions(&r.contacts, r.limit.unwrap_or(SUGGESTION_LIMIT))
            })
        }
        "draft.chiefShortcuts" => ops::typed_bytes_ok(bytes, |r: draft::ContactsRequest| {
            r.draft.chief_shortcuts(&r.contacts, r.limit.unwrap_or(CHIEF_LIMIT))
        }),
        "draft.idleSuggestions" => {
            ops::typed_bytes_ok_sized(bytes, 1024, |r: draft::ContactsRequest| {
                r.draft.idle_suggestions(&r.contacts, r.limit.unwrap_or(CHIEF_LIMIT))
            })
        }
        "draft.existingConversation" => {
            if !ops::is_json_object_bytes(bytes) {
                return None;
            }
            let r: draft::ExistingRequest = serde_json::from_slice(bytes).ok()?;
            let out = r.draft.existing_conversation(&r.rows, r.me.as_deref());
            Some(ops::to_json_vec_with_cap(&out, 64))
        }
        "field.idleRows" => ops::typed_bytes_ok_sized(bytes, 1024, |r: field::RowsRequest| {
            let limit = r.chief_limit.unwrap_or(CHIEF_LIMIT);
            field::idle_rows(&r.draft, &r.contacts, r.has_new_chief, r.has_invite, limit)
        }),
        "field.typedRows" => ops::typed_bytes_ok_sized(bytes, 1024, |r: field::RowsRequest| {
            field::typed_rows(&r.draft, &r.contacts, r.invite_team.as_deref())
        }),
        "field.browseRows" => ops::typed_bytes_ok_sized(bytes, 1024, |r: field::RowsRequest| {
            field::browse_rows(&r.draft, &r.contacts)
        }),
        "field.step" => ops::typed_bytes_ok(bytes, |r: field::StepRequest| {
            field::step(r.state, &r.context, r.event)
        }),
        "list.show" => ops::typed_bytes_ok(bytes, |r: field::ShowRequest| {
            field::ListState::show(r.rows, r.empty_text, r.highlight_first)
        }),
        "list.move" => ops::typed_bytes_ok(bytes, |r: field::MoveRequest| {
            let mut list = r.list;
            list.moved(r.offset);
            list
        }),
        "field.arrange" => {
            ops::typed_bytes_ok(bytes, |r: layout::ArrangeRequest| layout::arrange(&r))
        }
        "list.preferredHeight" => {
            ops::typed_bytes_ok(bytes, |r: layout::HeightRequest| layout::preferred_height(&r.list))
        }
        "list.lines" => ops::typed_bytes_ok(bytes, |r: field::LinesRequest| field::lines(&r.rows)),
        "list.detailKind" => {
            ops::typed_bytes_ok(bytes, |r: field::DetailRequest| field::detail_kind(&r.recipient))
        }
        "routing.chiefConversation" => {
            if !ops::is_json_object_bytes(bytes) {
                return None;
            }
            let r: routing::Routing = serde_json::from_slice(bytes).ok()?;
            Some(ops::to_json_vec_with_cap(&r.chief_conversation(), 128))
        }
        "routing.recipients" => ops::typed_bytes_ok(bytes, |r: routing::Routing| r.recipients()),
        "routing.resolve" => {
            if !ops::is_json_object_bytes(bytes) {
                return None;
            }
            let r: routing::ResolveRequest = serde_json::from_slice(bytes).ok()?;
            Some(ops::to_json_vec_with_cap(&r.routing.resolve(&r.text), 128))
        }
        "routing.compose" => ops::typed_bytes_ok(bytes, |r: routing::ComposeRequest| {
            if !r.listed {
                return None;
            }
            Some(routing::compose(&r.text, r.own.as_deref().unwrap_or("")))
        }),
        "routing.quoted" => {
            ops::typed_bytes_ok(bytes, |r: routing::TextRequest| routing::quoted(&r.text))
        }
        "routing.mention" => ops::typed_bytes_ok(bytes, |r: routing::MentionRequest| {
            routing::mention(&r.title, &r.link)
        }),
        "routing.suggestions" => ops::typed_bytes_ok(bytes, |r: routing::SourceRequest| {
            let source = routing::suggestion_source(&r.source);
            let choices = match source {
                Some(routing::SuggestionSource::Recipients) => Some(r.routing.recipients()),
                Some(routing::SuggestionSource::Members) => {
                    Some(routing::member_choices(&r.members))
                }
                _ => None,
            };
            SuggestionsOut { source, choices }
        }),
        "mentions.runs" => ops::typed_bytes_ok(bytes, |r: routing::RunsRequest| {
            routing::mention_runs(&r.text, &r.participants)
        }),
        "composerCheck.problem" => ops::typed_bytes_ok(bytes, |r: routing::ProblemRequest| {
            routing::attachment_problem(&r.input)
        }),
        "composerSource.submit" => ops::typed_bytes_ok(bytes, |r: routing::SubmitRequest| {
            routing::source_submit(&r.op, r.conversation.as_deref())
        }),
        "composerSource.snapshot" => ops::typed_bytes_ok(bytes, |r: routing::SnapshotRequest| {
            routing::source_snapshot(&r.conversation)
        }),
        "clipboard.record" => ops::typed_bytes_ok(bytes, |r| clipboard::record(&r)),
        "clipboard.readsWithoutAsking" => {
            ops::typed_bytes_ok(bytes, clipboard::reads_without_asking)
        }
        "directory.chiefNamed" => {
            if !ops::is_json_object_bytes(bytes) {
                return None;
            }
            let r: directory::ChiefRequest = serde_json::from_slice(bytes).ok()?;
            let out = directory::chief_named(&r.chiefs, &r.text);
            Some(ops::to_json_vec_with_cap(&out, 64))
        }
        "directory.members" => ops::typed_bytes_ok(bytes, |r: directory::MembersRequest| {
            directory::members(&r.value, r.me.as_deref())
        }),
        "directory.replyValue" => ops::typed_bytes_ok(bytes, |r: directory::ValueRequest| {
            directory::reply_value(&r.value)
        }),
        "directory.renameFailure" => ops::typed_bytes_ok(bytes, |r: directory::FailureRequest| {
            directory::rename_failure(&r.error)
        }),
        "directory.archiveOutcome" => ops::typed_bytes_ok(bytes, |r: directory::FailureRequest| {
            directory::archive_outcome(&r.error)
        }),
        "directory.needsEnsure" => ops::typed_bytes_ok(bytes, |r: directory::EnsureRequest| {
            directory::needs_ensure(&r.code, &r.message)
        }),
        "directory.sessionScope" => ops::typed_bytes_ok(bytes, |r: directory::ScopeRequest| {
            let changed =
                r.previous.as_deref().is_some_and(|p| directory::scope_changed(p, &r.key));
            ScopeOut { scope: directory::session_scope(&r.key), changed }
        }),
        "directory.channelPlan" => ops::typed_bytes_ok(bytes, |r: directory::ChannelRequest| {
            directory::channel_plan(
                &r.title,
                r.chief_name.as_deref(),
                &r.people,
                &r.key,
                &r.conversation,
            )
        }),
        "directory.step" => ops::typed_bytes_ok(bytes, directory_flow::step),
        "directory.makePrimary" => ops::typed_bytes_ok(bytes, |r: directory::PrimaryRequest| {
            directory::make_primary_sends(r.is_default)
        }),
        "group.names" => ops::typed_bytes_ok(bytes, |r: group::NamesRequest| group::names(&r.list)),
        "group.member" => {
            if !ops::is_json_object_bytes(bytes) {
                return None;
            }
            let r: group::LookupRequest = serde_json::from_slice(bytes).ok()?;
            Some(ops::to_json_vec_with_cap(
                &r.book.member(&r.text, r.conversation.as_deref().unwrap_or("")),
                128,
            ))
        }
        "group.contact" => {
            if !ops::is_json_object_bytes(bytes) {
                return None;
            }
            let r: group::LookupRequest = serde_json::from_slice(bytes).ok()?;
            Some(ops::to_json_vec_with_cap(&r.book.contact(&r.text), 128))
        }
        "group.info" => ops::typed_bytes_ok(bytes, |r: group::InfoRequest| {
            let row = r.book.rows.iter().find(|row| row.id == r.conversation);
            row.map(|row| group::info(row, r.book.me.as_deref(), r.can_mute, r.muted))
        }),
        "group.addable" => ops::typed_bytes_ok(bytes, |r: group::LookupRequest| {
            r.book.addable(r.conversation.as_deref().unwrap_or(""))
        }),
        "group.namedPeople" => ops::typed_bytes_ok(bytes, |r: group::NamedRequest| {
            group::named_people(&r.book, &r.list, r.conversation.as_deref(), r.purpose, &r.lookups)
        }),
        "group.outcome" => ops::typed_bytes_ok(bytes, |r: group::OutcomeRequest| {
            let outcome = group::outcome(&r.rejection, &r.naming, r.removing);
            let succeeded = outcome.succeeded();
            OutcomeOut { outcome, succeeded }
        }),
        "group.gate" => ops::typed_bytes_ok(bytes, |r: group::GateRequest| {
            let input = group::GateInput {
                text: r.text.as_deref(),
                person: r.person.as_deref(),
                people: r.people.as_deref(),
                waiting: r.waiting,
            };
            group::gate(&r.book, r.change, &r.conversation, input)
        }),
        "group.settle" => ops::typed_bytes_ok(bytes, |r: group::SettleRequest| {
            group::settle(r.change, &r.outcome)
        }),
        "group.removeNamed" => {
            if !ops::is_json_object_bytes(bytes) {
                return None;
            }
            let r: group::LookupRequest = serde_json::from_slice(bytes).ok()?;
            Some(
                match group::remove_named(&r.book, &r.text, r.conversation.as_deref().unwrap_or(""))
                {
                    Ok(person) => ops::to_json_vec_with_cap(&RemovePersonOut { person }, 256),
                    Err(outcome) => ops::to_json_vec_with_cap(&RemoveOutcomeOut { outcome }, 256),
                },
            )
        }
        "group.removalNaming" => ops::typed_bytes_ok(bytes, |r: group::LookupRequest| {
            group::removal_naming(&r.book, &r.text, r.conversation.as_deref().unwrap_or(""))
        }),
        "group.muteGate" => ops::typed_bytes_ok(bytes, |r: group::MuteRequest| {
            group::mute_gate(&r.book, &r.conversation, r.can_mute)
        }),
        "group.createSetsReplies" => ops::typed_bytes_ok(bytes, |r: group::RepliesRequest| {
            group::create_sets_replies(r.replies)
        }),
        "team.seatImpact" => ops::typed_bytes_ok(bytes, |r: directory::SeatRequest| {
            let impact = directory::seat_impact(&r);
            let allows_sending = impact != directory::SeatImpact::NotAllowed;
            SeatImpactOut { impact, allows_sending }
        }),
        "team.inviteEmail" => ops::typed_bytes_ok(bytes, |r: directory::EmailRequest| {
            directory::invite_email(&r.text)
        }),
        "team.inviteOutcome" => ops::typed_bytes_ok(bytes, |r: directory::InviteOutcomeRequest| {
            directory::invite_outcome(&r.result)
        }),
        "team.inviteAnswer" => ops::typed_bytes_ok(bytes, |r: directory::AnswerRequest| {
            directory::invite_answer(r.sent.as_deref(), r.by_person, &r.team)
        }),
        "mcpConnect.step" => ops::typed_bytes_ok(bytes, |r: mcp_connect::StepRequest| {
            mcp_connect::step(r.phase, r.scope, r.auth, r.event)
        }),
        _ => None,
    }
}
