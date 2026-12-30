//! `HomeDirectory`'s owner calls as one reducer (`compose.directory.step`): which call each of its flows
//! sends next (body, idempotency key, team), what an owner reply or a thrown error does to the Chief list,
//! the `user.ensure` retry, the one revision-conflict retry of a rename or a primary change, and each
//! flow's answer. Swift keeps only the loop that sends the calls and stores the list.

use super::directory::{
    self, Failure, Person, RenameFailure, Reply, archive_outcome, channel_plan, needs_ensure,
    rename_failure, reply_value,
};
use crate::chief_home::records::{self, Record};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// One person of a new channel, with the label its result names (`HomeChannelPerson.label`).
#[derive(Debug, Clone, Deserialize)]
pub struct ChannelPerson {
    pub label: String,
    #[serde(flatten)]
    pub person: Person,
}

/// What `HomeDirectory` asked for.
#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Flow {
    /// `readTeamMembers(team:)`: `team` when the directory can act in it (`teamCall`).
    Members { team: Option<String>, me: Option<String> },
    /// `readChiefs()`.
    ReadChiefs,
    /// `cloudArchive(_:)` at the record's revision.
    Archive { id: String, rev: i64 },
    /// `createChief(named:)`.
    Create { name: String },
    /// `createChannel(title:chiefName:people:)`.
    #[serde(rename_all = "camelCase")]
    Channel {
        title: String,
        chief_name: Option<String>,
        #[serde(default)]
        people: Vec<ChannelPerson>,
    },
    /// `deleteChief(_:)`.
    Delete { id: String },
    /// `renameChief(conversation:to:)`.
    Rename { conversation: String, name: String },
    /// `makePrimaryChief(_:)`.
    Primary { id: String },
}

/// Where a flow is between two calls; Swift hands it back unread.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Phase {
    #[default]
    Start,
    /// `user.teams.list` ran first so a new team's members are there.
    Teams,
    /// `team.members.list`.
    Members,
    /// `chief.list`.
    List,
    /// The flow's own op.
    Send,
    /// `user.ensure`, then the op once more.
    Ensure,
    /// A new channel's invites, one person at a time.
    Invite,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Step {
    pub phase: Phase,
    /// The rename or primary change's try (one revision conflict retries).
    pub attempt: u8,
    /// `user.ensure` already ran.
    pub ensured: bool,
    /// A new channel's idempotency key, the same on its retry.
    pub key: String,
    /// The record the flow is changing, or the new channel's Chief.
    pub record: Option<Record>,
    /// The new channel's results so far.
    pub invited: Vec<Invited>,
}

/// One person's result of a new channel (`HomeChannelCreation.Invited`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Invited {
    pub who: String,
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
}

/// What the last call did: its reply, or what it threw.
#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Event {
    Reply { reply: Value },
    Error { error: Failure },
}

#[derive(Debug, Clone, Deserialize)]
pub struct StepRequest {
    pub flow: Flow,
    #[serde(default)]
    pub chiefs: Vec<Record>,
    #[serde(default)]
    pub step: Option<Step>,
    #[serde(default)]
    pub event: Option<Event>,
    /// A fresh id for this step's idempotency keys.
    pub nonce: String,
}

/// One Worker call: a path (`v1/read`, `v1/ops`), its body and the team it acts in.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Call {
    pub path: &'static str,
    pub body: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub team: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StepAnswer {
    /// Hand back with the next call's event.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub step: Option<Step>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub call: Option<Call>,
    /// The Chief list to store now.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub chiefs: Option<Vec<Record>>,
    /// The archived and deleted cloud Chiefs to store now (all of them).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hidden: Option<Vec<String>>,
    /// Cloud Chiefs to add to the hidden ones.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub hide: Vec<String>,
    /// The flow's answer; the flow is over.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub done: Option<Value>,
}

/// A call's result: its value, or the failure and whether the call threw it (else the owner replied it).
enum Outcome {
    Value(Value),
    Failed(Failure, bool),
}

fn outcome(event: Option<&Event>) -> Outcome {
    match event {
        Some(Event::Reply { reply }) => match reply_value(reply) {
            Reply::Owner { code, message } => {
                Outcome::Failed(Failure::Owner { code, message }, false)
            }
            // `reply["value"]`: a reply without one is a nil value.
            Reply::Value { value } => {
                Outcome::Value(value.get("value").cloned().unwrap_or(Value::Null))
            }
        },
        Some(Event::Error { error }) => Outcome::Failed(error.clone(), true),
        None => Outcome::Failed(Failure::Other, true),
    }
}

fn op(name: &str, key: String, params: Value) -> Value {
    json!({"op": name, "params": params, "idempotency_key": key, "origin": "user"})
}

fn list_call() -> Call {
    Call {
        path: "v1/read",
        body: json!({"op": "chief.list", "params": {"include_archived": true}}),
        team: None,
    }
}

fn ops_call(body: Value) -> Call {
    Call { path: "v1/ops", body, team: None }
}

fn ensure_call(nonce: &str) -> Call {
    ops_call(op("user.ensure", format!("home-user-ensure-{nonce}"), json!({})))
}

/// A thrown failure as the flow's answer: the owner's reply as `{throw}`, a call's own error rethrown.
fn thrown(failure: &Failure, by_call: bool) -> Value {
    match failure {
        _ if by_call => json!({"rethrow": true}),
        Failure::Owner { code, message } => json!({"throw": {"code": code, "message": message}}),
        _ => json!({"rethrow": true}),
    }
}

fn throw_owner(code: &str, message: &str) -> Value {
    json!({"throw": {"code": code, "message": message}})
}

fn parse_one(value: &Value) -> Option<Record> {
    value.as_object().and_then(records::parse_record)
}

impl StepAnswer {
    fn call(step: Step, call: Call) -> Self {
        Self { step: Some(step), call: Some(call), ..Self::default() }
    }

    fn done(done: Value) -> Self {
        Self { done: Some(done), ..Self::default() }
    }

    fn with_done(mut self, done: Value) -> Self {
        self.done = Some(done);
        self
    }
}

fn renamed(failure: Option<RenameFailure>) -> Value {
    json!({"failure": failure})
}

/// `compose.directory.step`.
pub fn step(request: StepRequest) -> StepAnswer {
    let StepRequest { flow, chiefs, step, event, nonce } = request;
    let step = step.unwrap_or_default();
    let first = step.phase == Phase::Start;
    let event = event.as_ref();
    match flow {
        Flow::Members { team, me } => members(step, team, me.as_deref(), event),
        Flow::ReadChiefs => {
            if first {
                return StepAnswer::call(Step { phase: Phase::List, ..step }, list_call());
            }
            match outcome(event) {
                Outcome::Value(value) => StepAnswer {
                    chiefs: Some(records::list(&value)),
                    hidden: Some(records::archived_ids(&value)),
                    ..StepAnswer::done(json!({"read": true}))
                },
                Outcome::Failed(..) => StepAnswer::done(json!({"read": false})),
            }
        }
        Flow::Archive { id, rev } => {
            if first {
                let body = op(
                    "chief.archive",
                    format!("chief-archive-{id}-{rev}"),
                    json!({"chief": id, "expected_rev": rev}),
                );
                return StepAnswer::call(Step { phase: Phase::Send, ..step }, ops_call(body));
            }
            let answer = match outcome(event) {
                Outcome::Value(_) => json!({"kind": "archived"}),
                Outcome::Failed(failure, _) => json!(archive_outcome(&failure)),
            };
            StepAnswer::done(answer)
        }
        Flow::Create { name } => {
            let send = |nonce: &str| {
                ops_call(op(
                    "chief.create",
                    format!("chief-create-{nonce}"),
                    json!({"display_name": name}),
                ))
            };
            if first {
                return StepAnswer::call(Step { phase: Phase::Send, ..step }, send(&nonce));
            }
            match ensuring(step, event, &nonce, send) {
                Ensured::Next(answer) => *answer,
                Ensured::Value(value) => match parse_one(&value) {
                    Some(record) => StepAnswer {
                        chiefs: Some(placing(chiefs, record.clone())),
                        ..StepAnswer::done(json!({"record": record}))
                    },
                    None => StepAnswer::done(json!({"badReply": true})),
                },
            }
        }
        Flow::Channel { title, chief_name, people } => {
            channel(step, chiefs, event, &nonce, &title, chief_name.as_deref(), &people)
        }
        Flow::Delete { id } => {
            if first {
                let Some(record) = chiefs.iter().find(|c| c.id == id) else {
                    return StepAnswer::done(throw_owner("selector.not_found", &id));
                };
                let body = op(
                    "chief.delete",
                    format!("chief-delete-{id}-{}", record.rev),
                    json!({"chief": id, "expected_rev": record.rev}),
                );
                return StepAnswer::call(Step { phase: Phase::Send, ..step }, ops_call(body));
            }
            match outcome(event) {
                Outcome::Value(_) => StepAnswer {
                    chiefs: Some(chiefs.into_iter().filter(|c| c.id != id).collect()),
                    hide: vec![id],
                    ..StepAnswer::done(json!({}))
                },
                Outcome::Failed(failure, by_call) => StepAnswer::done(thrown(&failure, by_call)),
            }
        }
        Flow::Rename { conversation, name } => {
            change(step, chiefs, event, &nonce, Change::Rename { conversation, name })
        }
        Flow::Primary { id } => change(step, chiefs, event, &nonce, Change::Primary { id }),
    }
}

fn members(
    step: Step,
    team: Option<String>,
    me: Option<&str>,
    event: Option<&Event>,
) -> StepAnswer {
    let read = json!({"op": "team.members.list", "params": {"limit": 200}});
    match step.phase {
        Phase::Start if team.is_some() => {
            let teams = json!({"op": "user.teams.list", "params": {}});
            StepAnswer::call(
                Step { phase: Phase::Teams, ..step },
                Call { path: "v1/read", body: teams, team: None },
            )
        }
        // `user.teams.list`'s answer does not matter: it only mirrors the team first.
        Phase::Start | Phase::Teams => StepAnswer::call(
            Step { phase: Phase::Members, ..step },
            Call { path: "v1/read", body: read, team },
        ),
        _ => match outcome(event) {
            Outcome::Value(value) => {
                StepAnswer::done(json!({"members": directory::members(&value, me)}))
            }
            Outcome::Failed(..) => StepAnswer::done(json!({"members": null})),
        },
    }
}

/// The list with `record` in it once, last.
fn placing(chiefs: Vec<Record>, record: Record) -> Vec<Record> {
    let mut list: Vec<Record> = chiefs.into_iter().filter(|c| c.id != record.id).collect();
    list.push(record);
    list
}

enum Ensured {
    Next(Box<StepAnswer>),
    Value(Value),
}

/// `ensuringUser`: the op's reply; a refusal that wants `user.ensure` runs it, then the op once more.
fn ensuring(
    step: Step,
    event: Option<&Event>,
    nonce: &str,
    send: impl Fn(&str) -> Call,
) -> Ensured {
    let result = outcome(event);
    if step.phase == Phase::Ensure {
        return match result {
            Outcome::Value(_) => Ensured::Next(Box::new(StepAnswer::call(
                Step { phase: Phase::Send, ..step },
                send(nonce),
            ))),
            Outcome::Failed(failure, by_call) => {
                Ensured::Next(Box::new(StepAnswer::done(thrown(&failure, by_call))))
            }
        };
    }
    match result {
        Outcome::Value(value) => Ensured::Value(value),
        Outcome::Failed(Failure::Owner { code, message }, _)
            if !step.ensured && needs_ensure(&code, &message) =>
        {
            Ensured::Next(Box::new(StepAnswer::call(
                Step { phase: Phase::Ensure, ensured: true, ..step },
                ensure_call(nonce),
            )))
        }
        Outcome::Failed(failure, by_call) => {
            Ensured::Next(Box::new(StepAnswer::done(thrown(&failure, by_call))))
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn channel(
    step: Step,
    chiefs: Vec<Record>,
    event: Option<&Event>,
    nonce: &str,
    title: &str,
    chief_name: Option<&str>,
    people: &[ChannelPerson],
) -> StepAnswer {
    let entries: Vec<Person> = people.iter().map(|p| p.person.clone()).collect();
    let plan = |key: &str, conversation: &str| {
        channel_plan(title, chief_name, &entries, key, conversation)
    };
    let send = |key: &str| {
        let params = plan(key, "").get("params").cloned().unwrap_or(Value::Null);
        ops_call(op("channel.create", key.to_owned(), params))
    };
    let invite = |step: Step, conversation: &str| -> StepAnswer {
        let ops = plan(&step.key, conversation);
        match ops.get("ops").and_then(|o| o.get(step.invited.len())).cloned() {
            Some(body) => StepAnswer::call(Step { phase: Phase::Invite, ..step }, ops_call(body)),
            None => {
                let record = step.record.clone();
                StepAnswer::done(
                    json!({"record": record, "conversation": conversation, "invited": step.invited}),
                )
            }
        }
    };
    match step.phase {
        Phase::Start => {
            let key = format!("channel-create-{nonce}");
            if plan(&key, "").get("params").is_none() {
                return StepAnswer::done(throw_owner("validation.invalid", "title"));
            }
            let call = send(&key);
            StepAnswer::call(Step { phase: Phase::Send, key, ..step }, call)
        }
        Phase::Invite => {
            let Some(conversation) = step.record.as_ref().and_then(|r| r.main_conversation.clone())
            else {
                return StepAnswer::done(json!({"badReply": true}));
            };
            let mut step = step;
            let who = people.get(step.invited.len()).map(|p| p.label.clone()).unwrap_or_default();
            step.invited.push(match outcome(event) {
                Outcome::Value(_) => Invited { who, ok: true, code: None },
                Outcome::Failed(Failure::Owner { code, .. }, _) => {
                    Invited { who, ok: false, code: Some(code) }
                }
                Outcome::Failed(..) => {
                    Invited { who, ok: false, code: Some("unreachable".to_owned()) }
                }
            });
            invite(step, &conversation)
        }
        _ => {
            let key = step.key.clone();
            match ensuring(step.clone(), event, nonce, |_| send(&key)) {
                Ensured::Next(answer) => *answer,
                Ensured::Value(value) => {
                    let Some(record) = parse_one(&value) else {
                        return StepAnswer::done(json!({"badReply": true}));
                    };
                    let Some(conversation) = record.main_conversation.clone() else {
                        return StepAnswer::done(json!({"badReply": true}));
                    };
                    let list = placing(chiefs, record.clone());
                    let answer = invite(Step { record: Some(record), ..step }, &conversation);
                    StepAnswer { chiefs: Some(list), ..answer }
                }
            }
        }
    }
}

enum Change {
    Rename { conversation: String, name: String },
    Primary { id: String },
}

impl Change {
    fn target<'a>(&self, chiefs: &'a [Record]) -> Option<&'a Record> {
        match self {
            Change::Rename { conversation, .. } => chiefs
                .iter()
                .find(|c| c.main_conversation.as_deref() == Some(conversation.as_str())),
            Change::Primary { id } => chiefs.iter().find(|c| &c.id == id),
        }
    }
}

/// `renameChief` and `makePrimaryChief`: read the list when the Chief is not in it (or after a conflict),
/// `chief.update` at its revision, and one retry on a revision conflict.
fn change(
    step: Step,
    chiefs: Vec<Record>,
    event: Option<&Event>,
    nonce: &str,
    change: Change,
) -> StepAnswer {
    let send = |step: Step, chiefs: &[Record], answer: StepAnswer| -> StepAnswer {
        let Some(record) = change.target(chiefs) else {
            return answer.with_done(renamed(Some(RenameFailure::NotFound)));
        };
        let (key, params) = match &change {
            Change::Rename { name, .. } => (
                format!("chief-rename-{}-{}-{nonce}", record.id, record.rev),
                json!({"chief": record.id, "expected_rev": record.rev, "display_name": name}),
            ),
            Change::Primary { .. } if !directory::make_primary_sends(record.is_default) => {
                return answer.with_done(renamed(None));
            }
            Change::Primary { .. } => (
                format!("chief-primary-{}-{}-{nonce}", record.id, record.rev),
                json!({"chief": record.id, "expected_rev": record.rev, "is_default": true}),
            ),
        };
        let next = Step { phase: Phase::Send, record: Some(record.clone()), ..step };
        StepAnswer {
            step: Some(next),
            call: Some(ops_call(op("chief.update", key, params))),
            ..answer
        }
    };
    match step.phase {
        Phase::Start if change.target(&chiefs).is_none() => {
            StepAnswer::call(Step { phase: Phase::List, ..step }, list_call())
        }
        Phase::Start => send(step, &chiefs, StepAnswer::default()),
        Phase::List => match outcome(event) {
            Outcome::Value(value) => {
                let list = records::list(&value);
                let answer = StepAnswer {
                    hidden: Some(records::archived_ids(&value)),
                    chiefs: Some(list.clone()),
                    ..StepAnswer::default()
                };
                send(step, &list, answer)
            }
            Outcome::Failed(failure, _) => {
                StepAnswer::done(renamed(Some(rename_failure(&failure))))
            }
        },
        _ => match outcome(event) {
            Outcome::Value(value) => {
                let Some(record) = step.record else {
                    return StepAnswer::done(renamed(Some(RenameFailure::NotFound)));
                };
                let parsed = parse_one(&value);
                let changed = match &change {
                    Change::Rename { name, .. } => parsed.unwrap_or(Record {
                        name: name.clone(),
                        rev: record.rev.saturating_add(1),
                        ..record
                    }),
                    Change::Primary { .. } => Record {
                        is_default: true,
                        ..parsed.unwrap_or(Record { rev: record.rev.saturating_add(1), ..record })
                    },
                };
                let primary = matches!(change, Change::Primary { .. });
                let list = chiefs
                    .into_iter()
                    .map(|c| match c {
                        c if c.id == changed.id => changed.clone(),
                        c if primary => Record { is_default: false, ..c },
                        c => c,
                    })
                    .collect();
                StepAnswer { chiefs: Some(list), ..StepAnswer::done(renamed(None)) }
            }
            Outcome::Failed(Failure::Owner { code, .. }, _)
                if code == "revision.conflict" && step.attempt == 0 =>
            {
                StepAnswer::call(Step { phase: Phase::List, attempt: 1, ..step }, list_call())
            }
            Outcome::Failed(failure, _) => {
                StepAnswer::done(renamed(Some(rename_failure(&failure))))
            }
        },
    }
}
