//! The `inbox` area's ops: the Mac Home's conversation list rules (pins, sections, search, row
//! text, contacts and roster order, the list width, the group sheet and the source router), so
//! every platform's Home orders and names its chats alike. Each op reads a JSON request in the
//! Swift types' own Codable shapes and answers JSON; words stay Swift's (an answer names a kind).

pub mod actions;
mod bytes;
pub use bytes::call_bytes;
pub mod group;
pub mod layout;
pub mod list;
pub mod model;
pub mod people;
pub mod pins;
pub mod router;
pub mod sidebar;
pub mod source;
pub mod text;

use crate::ops::Cost::{Constant, Derived};
use crate::ops::{Op, op};
use crate::ops::{OpError, parse, reply};
use model::{ChiefPlace, Contact, Participant, Row};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::BTreeSet;

/// This area's op names (without the `inbox.` prefix).
pub const OPS: &[Op] = &[
    op("agent_indicator", Constant),
    op("agent_shortlist", Derived),
    op("chief_default", Constant),
    op("chief_place", Constant),
    op("contacts_agents", Derived),
    op("contacts_connections", Derived),
    op("contacts_merged", Derived),
    op("contacts_without_dm", Derived),
    op("group_actions_addable", Derived),
    op("group_actions_contact", Derived),
    op("group_actions_info", Derived),
    op("group_actions_member", Derived),
    op("group_actions_names", Constant),
    op("group_info", Constant),
    op("group_member", Constant),
    op("group_sheet_new", Derived),
    op("group_sheet_step", Derived),
    op("group_sheet_view", Derived),
    op("invite_waiting", Derived),
    op("lines", Derived),
    op("list_time", Constant),
    op("name_key", Constant),
    op("needs_first_workspace", Derived),
    op("participant_names", Derived),
    op("pending_invites", Derived),
    op("pins_arrange", Derived),
    op("pins_is_pinned", Derived),
    op("pins_leading", Derived),
    op("pins_place", Derived),
    op("pins_set_pinned", Derived),
    op("pins_split", Derived),
    op("roster_group_members", Derived),
    op("roster_main_first", Derived),
    op("router_merged_connection", Constant),
    op("router_route", Derived),
    op("router_step", Derived),
    op("router_upload_rejection", Constant),
    op("row_matches", Derived),
    op("row_preview", Derived),
    op("sections", Derived),
    op("sidebar", Derived),
    op("sidebar_neighbor", Derived),
    op("sidebar_number", Derived),
    op("sidebar_unread", Derived),
    op("source_accept", Derived),
    op("source_adopt_positions", Derived),
    op("source_can_mute", Derived),
    op("source_mark_unread", Derived),
    op("source_mute", Derived),
    op("source_pin", Derived),
    op("source_place", Derived),
    op("source_refresh_on", Constant),
    op("width_clamp", Constant),
    op("width_column_minimum", Constant),
    op("width_constants", Derived),
    op("width_drag", Constant),
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SourceRefreshReq {
    #[serde(default)]
    pub(super) is_cloud: bool,
    pub(super) event: source::OwnerEvent,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SourceAcceptReq {
    pub(super) reply: source::InboxReply,
    #[serde(default)]
    pub(super) last: Option<source::InboxReply>,
    #[serde(default)]
    pub(super) pending_writes: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SourcePinReq {
    #[serde(default)]
    pub(super) rows: Option<Vec<source::InboxRow>>,
    pub(super) id: String,
    #[serde(default)]
    pub(super) on: bool,
    #[serde(default)]
    pub(super) now: u64,
}

#[derive(Deserialize)]
pub(super) struct SourcePosition {
    pub(super) id: String,
    pub(super) position: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SourcePlaceReq {
    #[serde(default)]
    pub(super) rows: Option<Vec<source::InboxRow>>,
    #[serde(default)]
    pub(super) positions: Vec<SourcePosition>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SourceAdoptReq {
    #[serde(default)]
    pub(super) ids: Vec<String>,
    #[serde(default)]
    pub(super) base: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SourceFlagReq {
    #[serde(default)]
    pub(super) is_cloud: bool,
    #[serde(default)]
    pub(super) rows: Option<Vec<source::InboxRow>>,
    pub(super) id: String,
    #[serde(default)]
    pub(super) on: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct RowsReq {
    pub(super) rows: Vec<Row>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct PinsRowReq {
    pub(super) pins: pins::Pins,
    pub(super) row: Row,
    #[serde(default)]
    pub(super) on: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct PinsRowsReq {
    pub(super) pins: pins::Pins,
    pub(super) rows: Vec<Row>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct PinsPlaceReq {
    pub(super) pins: pins::Pins,
    pub(super) id: String,
    pub(super) index: i64,
    pub(super) shown: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct PinsArrangeReq {
    pub(super) pins: pins::Pins,
    pub(super) order: Vec<String>,
    #[serde(default)]
    pub(super) positions: Vec<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct PinsLeadingReq {
    pub(super) pins: pins::Pins,
    #[serde(default)]
    pub(super) main: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct RowsMeReq {
    pub(super) rows: Vec<Row>,
    pub(super) me: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct WithoutDmReq {
    pub(super) contacts: Vec<Contact>,
    pub(super) rows: Vec<Row>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct MergedReq {
    #[serde(default)]
    pub(super) team: Vec<Contact>,
    #[serde(default)]
    pub(super) connections: Vec<Contact>,
    #[serde(default)]
    pub(super) agents: Vec<Contact>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct RosterReq {
    pub(super) contacts: Vec<Contact>,
    pub(super) rows: Vec<Row>,
    #[serde(default)]
    pub(super) main: Option<String>,
    #[serde(default)]
    pub(super) me: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ChiefDefaultReq {
    #[serde(default)]
    pub(super) setting: Option<String>,
    #[serde(default)]
    pub(super) local_running: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ChiefPlaceReq {
    /// ChiefList's place: `thisMac`, `cloud` or `server` with a name.
    pub(super) place: ChiefPlace,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ShortlistReq {
    pub(super) statuses: Vec<text::GlanceStatus>,
    #[serde(default = "five")]
    pub(super) limit: usize,
}

fn five() -> usize {
    5
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct IndicatorReq {
    pub(super) status: text::GlanceStatus,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ParticipantsMeReq {
    pub(super) participants: Vec<Participant>,
    #[serde(default)]
    pub(super) me: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct PreviewReq {
    pub(super) preview: String,
    #[serde(default)]
    pub(super) last: Option<text::LastMessage>,
    #[serde(default)]
    pub(super) participants: Vec<Participant>,
    #[serde(default)]
    pub(super) me: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ListTimeReq {
    pub(super) time: f64,
    pub(super) now: f64,
    #[serde(default)]
    pub(super) utc_offset: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct NameReq {
    pub(super) name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct MatchReq {
    pub(super) row: Row,
    pub(super) needle: String,
    #[serde(default)]
    pub(super) me: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct UnreadReq {
    pub(super) pinned: Vec<Row>,
    pub(super) rest: Vec<Row>,
    #[serde(default)]
    pub(super) unread_marks: BTreeSet<String>,
    #[serde(default)]
    pub(super) main_chief: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct NeighborReq {
    pub(super) order: Vec<String>,
    #[serde(default)]
    pub(super) current: Option<String>,
    pub(super) offset: i64,
    #[serde(default)]
    pub(super) wrapping: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct NumberReq {
    pub(super) order: Vec<String>,
    pub(super) number: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ClampReq {
    pub(super) width: f64,
    pub(super) window: f64,
    #[serde(default)]
    pub(super) minimum: Option<f64>,
    #[serde(default)]
    pub(super) full_minimum: Option<f64>,
    #[serde(default)]
    pub(super) transcript_minimum: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DragReq {
    pub(super) proposed: f64,
    pub(super) widest: f64,
    #[serde(default)]
    pub(super) minimum: Option<f64>,
    #[serde(default)]
    pub(super) full_minimum: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ColumnReq {
    #[serde(default)]
    pub(super) list_minimum: Option<f64>,
    #[serde(default)]
    pub(super) divider: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct WorkspaceReq {
    pub(super) workspaces: Vec<layout::Workspace>,
    #[serde(default)]
    pub(super) leftover: Vec<String>,
    #[serde(default)]
    pub(super) home: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct GroupInfoReq {
    pub(super) is_group: bool,
    #[serde(default)]
    pub(super) can_add_people: Option<bool>,
    #[serde(default)]
    pub(super) can_rename: Option<bool>,
    #[serde(default)]
    pub(super) member_count: Option<i64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct GroupMemberReq {
    pub(super) participant: Participant,
    #[serde(default)]
    pub(super) me: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SheetNewReq {
    pub(super) title: String,
    #[serde(default)]
    pub(super) chief_replies: Option<String>,
    #[serde(default)]
    pub(super) addable: Vec<Contact>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SheetStepReq {
    pub(super) sheet: group::Sheet,
    pub(super) event: group::Event,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SheetViewReq {
    pub(super) sheet: group::Sheet,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct RouterStepReq {
    #[serde(default)]
    pub(super) state: router::State,
    pub(super) event: router::Event,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct RouterRouteReq {
    #[serde(default)]
    pub(super) state: router::State,
    pub(super) intent: router::Intent,
    #[serde(default)]
    pub(super) chief: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ConnectionReq {
    pub(super) local: String,
    #[serde(default)]
    pub(super) cloud: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct UploadReq {
    pub(super) owner: router::Owner,
    pub(super) reason: String,
}

fn ids(rows: &[&Row]) -> Vec<String> {
    rows.iter().map(|row| row.id.clone()).collect()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ActionsAddableReq {
    pub(super) contacts: Vec<Contact>,
    #[serde(default)]
    pub(super) present: Vec<String>,
    #[serde(default)]
    pub(super) people_only: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ActionsNamedReq {
    pub(super) text: String,
    #[serde(default)]
    pub(super) contacts: Vec<Contact>,
    #[serde(default)]
    pub(super) participants: Vec<Participant>,
    #[serde(default)]
    pub(super) me: Option<String>,
}

#[derive(Deserialize)]
pub(super) struct ActionsNamesReq {
    pub(super) list: String,
}

/// Runs `inbox.NAME`.
pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "pins_is_pinned" => {
            let r: PinsRowReq = parse(request)?;
            reply(&r.pins.is_pinned(&r.row))
        }
        "pins_split" => {
            let r: PinsRowsReq = parse(request)?;
            let (pinned, rest) = r.pins.split(&r.rows);
            Ok(json!({ "pinned": ids(&pinned), "rest": ids(&rest) }))
        }
        "pins_set_pinned" => {
            let mut r: PinsRowReq = parse(request)?;
            r.pins.set_pinned(r.on, &r.row);
            reply(&r.pins)
        }
        "pins_place" => {
            let mut r: PinsPlaceReq = parse(request)?;
            r.pins.place(&r.id, r.index, &r.shown);
            reply(&r.pins)
        }
        "pins_arrange" => {
            let mut r: PinsArrangeReq = parse(request)?;
            r.pins.arrange(&r.order, &r.positions);
            reply(&r.pins)
        }
        "pins_leading" => {
            let r: PinsLeadingReq = parse(request)?;
            reply(&r.pins.leading(r.main.as_deref()))
        }
        "sections" => reply(&list::sections(&parse::<RowsReq>(request)?.rows)),
        "lines" => reply(&list::lines(&parse::<RowsReq>(request)?.rows)),
        "pending_invites" => reply(&list::pending_invites(&parse::<RowsReq>(request)?.rows)),
        "contacts_connections" => {
            let r: RowsMeReq = parse(request)?;
            reply(&people::connections(&r.rows, &r.me))
        }
        "contacts_agents" => {
            let r: RowsMeReq = parse(request)?;
            reply(&people::agents(&r.rows, &r.me))
        }
        "contacts_without_dm" => {
            let r: WithoutDmReq = parse(request)?;
            reply(&people::without_dm(&r.contacts, &r.rows))
        }
        "contacts_merged" => {
            let r: MergedReq = parse(request)?;
            reply(&people::merged(&r.team, &r.connections, &r.agents))
        }
        "roster_main_first" => {
            let r: RosterReq = parse(request)?;
            reply(&people::main_first(&r.contacts, &r.rows, r.main.as_deref()))
        }
        "roster_group_members" => {
            let r: RosterReq = parse(request)?;
            reply(&people::group_members(&r.contacts, &r.rows, r.main.as_deref(), r.me.as_deref()))
        }
        "chief_default" => {
            let r: ChiefDefaultReq = parse(request)?;
            let default = people::ChiefDefault::from_setting(r.setting.as_deref());
            Ok(
                json!({ "default": default, "prefersLocal": default.prefers_local(r.local_running) }),
            )
        }
        "chief_place" => {
            // `HomeChiefPlace(_:unnamedServer:)`: an unnamed server keeps Swift's word for it.
            let r: ChiefPlaceReq = parse(request)?;
            match r.place {
                ChiefPlace::Server { name } if name.is_empty() => {
                    Ok(json!({ "kind": "unnamedServer" }))
                }
                place => reply(&place),
            }
        }
        "agent_shortlist" => {
            let r: ShortlistReq = parse(request)?;
            reply(&text::shortlist(&r.statuses, r.limit))
        }
        "agent_indicator" => reply(&text::indicator(parse::<IndicatorReq>(request)?.status)),
        "invite_waiting" => {
            let r: ParticipantsMeReq = parse(request)?;
            reply(&text::invite_waiting(&r.participants, r.me.as_deref()))
        }
        "participant_names" => {
            // `visibleName`, `initials` and `isChief` of each participant, for the views that draw one.
            let r: ParticipantsMeReq = parse(request)?;
            let names: Vec<Value> = r
                .participants
                .iter()
                .map(|p| {
                    json!({
                        "id": p.id,
                        "visibleName": p.visible_name(),
                        "initials": p.initials(),
                        "isChief": p.is_chief(),
                    })
                })
                .collect();
            Ok(Value::Array(names))
        }
        "row_preview" => {
            let r: PreviewReq = parse(request)?;
            reply(&text::preview(&r.preview, r.last.as_ref(), &r.participants, r.me.as_deref()))
        }
        "list_time" => {
            let r: ListTimeReq = parse(request)?;
            reply(&text::list_time(r.time, r.now, r.utc_offset))
        }
        "name_key" => reply(&sidebar::name_key(&parse::<NameReq>(request)?.name)),
        "row_matches" => {
            let r: MatchReq = parse(request)?;
            reply(&r.row.matches(&r.needle, r.me.as_deref()))
        }
        "sidebar" => reply(&sidebar::model(&parse::<sidebar::Request>(request)?)),
        "sidebar_unread" => {
            let r: UnreadReq = parse(request)?;
            reply(&sidebar::unread_conversations(
                &r.pinned,
                &r.rest,
                &r.unread_marks,
                r.main_chief.as_deref(),
            ))
        }
        "sidebar_neighbor" => {
            let r: NeighborReq = parse(request)?;
            reply(&sidebar::neighbor(&r.order, r.current.as_deref(), r.offset, r.wrapping))
        }
        "sidebar_number" => {
            let r: NumberReq = parse(request)?;
            reply(&sidebar::conversation_number(&r.order, r.number))
        }
        "width_constants" => Ok(json!({
            "minimum": layout::MINIMUM,
            "standard": layout::STANDARD,
            "fullMinimum": layout::FULL_MINIMUM,
            "transcriptMinimum": layout::TRANSCRIPT_MINIMUM,
        })),
        "width_clamp" => {
            let r: ClampReq = parse(request)?;
            reply(&layout::clamp(
                r.width,
                r.window,
                r.minimum.unwrap_or(layout::MINIMUM),
                r.full_minimum.unwrap_or(layout::FULL_MINIMUM),
                r.transcript_minimum.unwrap_or(layout::TRANSCRIPT_MINIMUM),
            ))
        }
        "width_drag" => {
            let r: DragReq = parse(request)?;
            reply(&layout::drag(
                r.proposed,
                r.minimum.unwrap_or(layout::MINIMUM),
                r.full_minimum.unwrap_or(layout::FULL_MINIMUM),
                r.widest,
            ))
        }
        "width_column_minimum" => {
            let r: ColumnReq = parse(request)?;
            reply(&layout::column_minimum(
                r.list_minimum.unwrap_or(layout::MINIMUM),
                r.divider.unwrap_or(1.0),
            ))
        }
        "needs_first_workspace" => {
            let r: WorkspaceReq = parse(request)?;
            reply(&layout::needs_first_workspace(&r.workspaces, &r.leftover, r.home.as_deref()))
        }
        "group_actions_info" => {
            let r: actions::InfoFacts = parse(request)?;
            reply(&actions::info(&r))
        }
        "group_actions_addable" => {
            let r: ActionsAddableReq = parse(request)?;
            reply(&actions::addable(&r.contacts, &r.present, r.people_only))
        }
        "group_actions_names" => {
            let r: ActionsNamesReq = parse(request)?;
            reply(&actions::names(&r.list))
        }
        "group_actions_member" => {
            let r: ActionsNamedReq = parse(request)?;
            reply(&actions::member(&r.text, &r.participants))
        }
        "group_actions_contact" => {
            let r: ActionsNamedReq = parse(request)?;
            reply(&actions::contact(&r.text, &r.contacts, &r.participants, r.me.as_deref()))
        }
        "group_info" => {
            let r: GroupInfoReq = parse(request)?;
            reply(&group::info_flags(r.is_group, r.can_add_people, r.can_rename, r.member_count))
        }
        "group_member" => {
            let r: GroupMemberReq = parse(request)?;
            reply(&people::group_member(&r.participant, r.me.as_deref()))
        }
        "group_sheet_new" => {
            let r: SheetNewReq = parse(request)?;
            reply(&group::Sheet::new(&r.title, r.chief_replies, r.addable))
        }
        "group_sheet_step" => {
            let mut r: SheetStepReq = parse(request)?;
            let effects = group::step(&mut r.sheet, &r.event);
            Ok(json!({ "sheet": reply(&r.sheet)?, "effects": reply(&effects)? }))
        }
        "group_sheet_view" => {
            let r: SheetViewReq = parse(request)?;
            Ok(json!({
                "shownAddable": reply(&r.sheet.shown_addable())?,
                "canRename": r.sheet.can_rename(),
                "isRunning": r.sheet.is_running(),
            }))
        }
        "router_step" => {
            let mut r: RouterStepReq = parse(request)?;
            let effects = router::step(&mut r.state, &r.event);
            Ok(json!({ "state": reply(&r.state)?, "effects": reply(&effects)? }))
        }
        "source_refresh_on" => {
            let r: SourceRefreshReq = parse(request)?;
            Ok(json!(source::refresh_on(r.is_cloud, &r.event)))
        }
        "source_accept" => {
            let r: SourceAcceptReq = parse(request)?;
            Ok(
                json!({ "reply": reply(&source::accept(&r.reply, r.last.as_ref(), r.pending_writes))? }),
            )
        }
        "source_pin" => {
            let r: SourcePinReq = parse(request)?;
            reply(&source::set_pinned(r.rows.as_deref(), &r.id, r.on, r.now))
        }
        "source_place" => {
            let r: SourcePlaceReq = parse(request)?;
            let positions: Vec<(String, u64)> =
                r.positions.into_iter().map(|p| (p.id, p.position)).collect();
            reply(&source::place(r.rows.as_deref(), &positions))
        }
        "source_adopt_positions" => {
            let r: SourceAdoptReq = parse(request)?;
            let positions = source::adopt_positions(&r.ids, r.base);
            Ok(Value::Array(
                positions
                    .into_iter()
                    .map(|(id, position)| json!({ "id": id, "position": position }))
                    .collect(),
            ))
        }
        "source_mark_unread" => {
            let r: SourceFlagReq = parse(request)?;
            reply(&source::set_marked_unread(r.rows.as_deref(), &r.id, r.on))
        }
        "source_mute" => {
            let r: SourceFlagReq = parse(request)?;
            reply(&source::set_muted(r.is_cloud, r.rows.as_deref(), &r.id, r.on))
        }
        "source_can_mute" => {
            let r: SourceFlagReq = parse(request)?;
            Ok(json!(source::can_mute(r.is_cloud, r.rows.as_deref(), &r.id)))
        }
        "router_route" => {
            let r: RouterRouteReq = parse(request)?;
            reply(&router::route(&r.state, &r.intent, &r.chief))
        }
        "router_merged_connection" => {
            let r: ConnectionReq = parse(request)?;
            reply(&router::merged_connection(&r.local, r.cloud.as_deref()))
        }
        "router_upload_rejection" => {
            let r: UploadReq = parse(request)?;
            reply(&router::upload_rejection(r.owner, &r.reason))
        }
        _ => Err(OpError::Unknown),
    }
}
