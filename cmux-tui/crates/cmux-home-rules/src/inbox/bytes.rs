//! Zero-DOM bytes dispatch for all `inbox.*` ops, avoiding intermediate `serde_json::Value` trees.

use super::*;
use crate::ops::{self, OpError};
use serde::Serialize;

#[derive(Serialize)]
struct PinsSplitOut<'a> {
    pinned: Vec<&'a str>,
    rest: Vec<&'a str>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ChiefDefaultOut {
    default: people::ChiefDefault,
    prefers_local: bool,
}

#[derive(Serialize)]
struct UnnamedServerOut {
    kind: &'static str,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ParticipantNameOut<'a> {
    id: &'a str,
    visible_name: String,
    initials: String,
    is_chief: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct WidthConstantsOut {
    minimum: f64,
    standard: f64,
    full_minimum: f64,
    transcript_minimum: f64,
}

#[derive(Serialize)]
struct SheetStepOut {
    sheet: group::Sheet,
    effects: Vec<group::Effect>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SheetViewOut {
    shown_addable: Vec<Contact>,
    can_rename: bool,
    is_running: bool,
}

#[derive(Serialize)]
struct RouterStepOut {
    state: router::State,
    effects: Vec<router::Effect>,
}

#[derive(Serialize)]
struct SourceAcceptOut {
    reply: Option<source::InboxReply>,
}

#[derive(Serialize)]
struct AdoptedPositionOut {
    id: String,
    position: u64,
}

/// Runs `inbox.NAME` directly from request JSON bytes to reply JSON bytes without `Value` trees.
pub fn call_bytes(name: &str, bytes: &[u8]) -> Option<Result<Vec<u8>, OpError>> {
    match name {
        "pins_is_pinned" => ops::typed_bytes_ok(bytes, |r: PinsRowReq| r.pins.is_pinned(&r.row)),
        "pins_split" => {
            if !ops::is_json_object_bytes(bytes) {
                return None;
            }
            let r: PinsRowsReq = serde_json::from_slice(bytes).ok()?;
            let (pinned, rest) = r.pins.split(&r.rows);
            let out = PinsSplitOut {
                pinned: pinned.iter().map(|row| row.id.as_str()).collect(),
                rest: rest.iter().map(|row| row.id.as_str()).collect(),
            };
            Some(ops::to_json_vec_with_cap(
                &out,
                r.rows.len().saturating_mul(24).clamp(256, 1 << 20),
            ))
        }
        "pins_set_pinned" => ops::typed_bytes_ok(bytes, |mut r: PinsRowReq| {
            r.pins.set_pinned(r.on, &r.row);
            r.pins
        }),
        "pins_place" => ops::typed_bytes_ok(bytes, |mut r: PinsPlaceReq| {
            r.pins.place(&r.id, r.index, &r.shown);
            r.pins
        }),
        "pins_arrange" => ops::typed_bytes_ok(bytes, |mut r: PinsArrangeReq| {
            r.pins.arrange(&r.order, &r.positions);
            r.pins
        }),
        "pins_leading" => {
            if !ops::is_json_object_bytes(bytes) {
                return None;
            }
            let r: PinsLeadingReq = serde_json::from_slice(bytes).ok()?;
            let out = r.pins.leading(r.main.as_deref());
            Some(ops::to_json_vec_with_cap(&out, 64))
        }
        "sections" => {
            ops::typed_bytes_ok_sized(bytes, bytes.len().clamp(256, 1 << 20) / 4, |r: RowsReq| {
                list::sections_owned(r.rows)
            })
        }
        "lines" => {
            ops::typed_bytes_ok_sized(bytes, bytes.len().clamp(256, 1 << 20) / 4, |r: RowsReq| {
                list::lines_owned(r.rows)
            })
        }
        "pending_invites" => {
            ops::typed_bytes_ok(bytes, |r: RowsReq| list::pending_invites(&r.rows))
        }
        "contacts_connections" => {
            ops::typed_bytes_ok_sized(bytes, bytes.len().clamp(256, 1 << 20) / 4, |r: RowsMeReq| {
                people::connections(&r.rows, &r.me)
            })
        }
        "contacts_agents" => {
            ops::typed_bytes_ok(bytes, |r: RowsMeReq| people::agents(&r.rows, &r.me))
        }
        "contacts_without_dm" => {
            ops::typed_bytes_ok(bytes, |r: WithoutDmReq| people::without_dm(&r.contacts, &r.rows))
        }
        "contacts_merged" => {
            ops::typed_bytes_ok_sized(bytes, bytes.len().clamp(256, 1 << 20), |r: MergedReq| {
                people::merged(&r.team, &r.connections, &r.agents)
            })
        }
        "roster_main_first" => ops::typed_bytes_ok(bytes, |r: RosterReq| {
            people::main_first(&r.contacts, &r.rows, r.main.as_deref())
        }),
        "roster_group_members" => ops::typed_bytes_ok(bytes, |r: RosterReq| {
            people::group_members(&r.contacts, &r.rows, r.main.as_deref(), r.me.as_deref())
        }),
        "chief_default" => ops::typed_bytes_ok(bytes, |r: ChiefDefaultReq| {
            let default = people::ChiefDefault::from_setting(r.setting.as_deref());
            ChiefDefaultOut { prefers_local: default.prefers_local(r.local_running), default }
        }),
        "chief_place" => {
            if !ops::is_json_object_bytes(bytes) {
                return None;
            }
            let r: ChiefPlaceReq = serde_json::from_slice(bytes).ok()?;
            Some(match r.place {
                ChiefPlace::Server { name } if name.is_empty() => {
                    ops::to_json_vec_with_cap(&UnnamedServerOut { kind: "unnamedServer" }, 64)
                }
                place => ops::to_json_vec_with_cap(&place, 64),
            })
        }
        "agent_shortlist" => {
            ops::typed_bytes_ok(bytes, |r: ShortlistReq| text::shortlist(&r.statuses, r.limit))
        }
        "agent_indicator" => {
            ops::typed_bytes_ok(bytes, |r: IndicatorReq| text::indicator(r.status))
        }
        "invite_waiting" => ops::typed_bytes_ok(bytes, |r: ParticipantsMeReq| {
            text::invite_waiting(&r.participants, r.me.as_deref())
        }),
        "participant_names" => {
            if !ops::is_json_object_bytes(bytes) {
                return None;
            }
            let r: ParticipantsMeReq = serde_json::from_slice(bytes).ok()?;
            let names: Vec<ParticipantNameOut<'_>> = r
                .participants
                .iter()
                .map(|p| ParticipantNameOut {
                    id: p.id.as_str(),
                    visible_name: p.visible_name(),
                    initials: p.initials(),
                    is_chief: p.is_chief(),
                })
                .collect();
            Some(ops::to_json_vec_with_cap(
                &names,
                r.participants.len().saturating_mul(64).clamp(128, 1 << 20),
            ))
        }
        "row_preview" => ops::typed_bytes_ok(bytes, |r: PreviewReq| {
            text::preview(&r.preview, r.last.as_ref(), &r.participants, r.me.as_deref())
        }),
        "list_time" => ops::typed_bytes_ok(bytes, |r: ListTimeReq| {
            text::list_time(r.time, r.now, r.utc_offset)
        }),
        "name_key" => ops::typed_bytes_ok(bytes, |r: NameReq| sidebar::name_key(&r.name)),
        "row_matches" => {
            ops::typed_bytes_ok(bytes, |r: MatchReq| r.row.matches(&r.needle, r.me.as_deref()))
        }
        "sidebar" => ops::typed_bytes_ok_sized(
            bytes,
            bytes.len().clamp(256, 1 << 20),
            |r: sidebar::Request| sidebar::model(&r),
        ),
        "sidebar_unread" => ops::typed_bytes_ok(bytes, |r: UnreadReq| {
            sidebar::unread_conversations(
                &r.pinned,
                &r.rest,
                &r.unread_marks,
                r.main_chief.as_deref(),
            )
        }),
        "sidebar_neighbor" => ops::typed_bytes_ok(bytes, |r: NeighborReq| {
            sidebar::neighbor(&r.order, r.current.as_deref(), r.offset, r.wrapping)
        }),
        "sidebar_number" => ops::typed_bytes_ok(bytes, |r: NumberReq| {
            sidebar::conversation_number(&r.order, r.number)
        }),
        "width_constants" => {
            if !ops::is_json_object_bytes(bytes)
                || serde_json::from_slice::<serde::de::IgnoredAny>(bytes).is_err()
            {
                return None;
            }
            Some(ops::to_json_vec_with_cap(
                &WidthConstantsOut {
                    minimum: layout::MINIMUM,
                    standard: layout::STANDARD,
                    full_minimum: layout::FULL_MINIMUM,
                    transcript_minimum: layout::TRANSCRIPT_MINIMUM,
                },
                128,
            ))
        }
        "width_clamp" => ops::typed_bytes_ok(bytes, |r: ClampReq| {
            layout::clamp(
                r.width,
                r.window,
                r.minimum.unwrap_or(layout::MINIMUM),
                r.full_minimum.unwrap_or(layout::FULL_MINIMUM),
                r.transcript_minimum.unwrap_or(layout::TRANSCRIPT_MINIMUM),
            )
        }),
        "width_drag" => ops::typed_bytes_ok(bytes, |r: DragReq| {
            layout::drag(
                r.proposed,
                r.minimum.unwrap_or(layout::MINIMUM),
                r.full_minimum.unwrap_or(layout::FULL_MINIMUM),
                r.widest,
            )
        }),
        "width_column_minimum" => ops::typed_bytes_ok(bytes, |r: ColumnReq| {
            layout::column_minimum(
                r.list_minimum.unwrap_or(layout::MINIMUM),
                r.divider.unwrap_or(1.0),
            )
        }),
        "needs_first_workspace" => ops::typed_bytes_ok(bytes, |r: WorkspaceReq| {
            layout::needs_first_workspace(&r.workspaces, &r.leftover, r.home.as_deref())
        }),
        "group_actions_info" => {
            ops::typed_bytes_ok(bytes, |r: actions::InfoFacts| actions::info(&r))
        }
        "group_actions_addable" => ops::typed_bytes_ok(bytes, |r: ActionsAddableReq| {
            actions::addable(&r.contacts, &r.present, r.people_only)
        }),
        "group_actions_names" => {
            ops::typed_bytes_ok(bytes, |r: ActionsNamesReq| actions::names(&r.list))
        }
        "group_actions_member" => ops::typed_bytes_ok(bytes, |r: ActionsNamedReq| {
            actions::member(&r.text, &r.participants)
        }),
        "group_actions_contact" => ops::typed_bytes_ok(bytes, |r: ActionsNamedReq| {
            actions::contact(&r.text, &r.contacts, &r.participants, r.me.as_deref())
        }),
        "group_info" => ops::typed_bytes_ok(bytes, |r: GroupInfoReq| {
            group::info_flags(r.is_group, r.can_add_people, r.can_rename, r.member_count)
        }),
        "group_member" => ops::typed_bytes_ok(bytes, |r: GroupMemberReq| {
            people::group_member(&r.participant, r.me.as_deref())
        }),
        "group_sheet_new" => ops::typed_bytes_ok(bytes, |r: SheetNewReq| {
            group::Sheet::new(&r.title, r.chief_replies, r.addable)
        }),
        "group_sheet_step" => ops::typed_bytes_ok(bytes, |mut r: SheetStepReq| {
            let effects = group::step(&mut r.sheet, &r.event);
            SheetStepOut { sheet: r.sheet, effects }
        }),
        "group_sheet_view" => ops::typed_bytes_ok(bytes, |r: SheetViewReq| SheetViewOut {
            shown_addable: r.sheet.shown_addable(),
            can_rename: r.sheet.can_rename(),
            is_running: r.sheet.is_running(),
        }),
        "router_step" => ops::typed_bytes_ok(bytes, |mut r: RouterStepReq| {
            let effects = router::step(&mut r.state, &r.event);
            RouterStepOut { state: r.state, effects }
        }),
        "source_refresh_on" => ops::typed_bytes_ok(bytes, |r: SourceRefreshReq| {
            source::refresh_on(r.is_cloud, &r.event)
        }),
        "source_accept" => ops::typed_bytes_ok_sized(
            bytes,
            bytes.len().clamp(256, 1 << 20),
            |r: SourceAcceptReq| SourceAcceptOut {
                reply: source::accept(&r.reply, r.last.as_ref(), r.pending_writes),
            },
        ),
        "source_pin" => {
            ops::typed_bytes_ok_sized(bytes, bytes.len().clamp(256, 1 << 20), |r: SourcePinReq| {
                source::set_pinned(r.rows.as_deref(), &r.id, r.on, r.now)
            })
        }
        "source_place" => ops::typed_bytes_ok_sized(
            bytes,
            bytes.len().clamp(256, 1 << 20),
            |r: SourcePlaceReq| {
                let positions: Vec<(String, u64)> =
                    r.positions.into_iter().map(|p| (p.id, p.position)).collect();
                source::place(r.rows.as_deref(), &positions)
            },
        ),
        "source_adopt_positions" => ops::typed_bytes_ok(bytes, |r: SourceAdoptReq| {
            source::adopt_positions(&r.ids, r.base)
                .into_iter()
                .map(|(id, position)| AdoptedPositionOut { id, position })
                .collect::<Vec<_>>()
        }),
        "source_mark_unread" => {
            ops::typed_bytes_ok_sized(bytes, bytes.len().clamp(256, 1 << 20), |r: SourceFlagReq| {
                source::set_marked_unread(r.rows.as_deref(), &r.id, r.on)
            })
        }
        "source_mute" => {
            ops::typed_bytes_ok_sized(bytes, bytes.len().clamp(256, 1 << 20), |r: SourceFlagReq| {
                source::set_muted(r.is_cloud, r.rows.as_deref(), &r.id, r.on)
            })
        }
        "source_can_mute" => ops::typed_bytes_ok(bytes, |r: SourceFlagReq| {
            source::can_mute(r.is_cloud, r.rows.as_deref(), &r.id)
        }),
        "router_route" => ops::typed_bytes_ok(bytes, |r: RouterRouteReq| {
            router::route(&r.state, &r.intent, &r.chief)
        }),
        "router_merged_connection" => ops::typed_bytes_ok(bytes, |r: ConnectionReq| {
            router::merged_connection(&r.local, r.cloud.as_deref())
        }),
        "router_upload_rejection" => {
            ops::typed_bytes_ok(bytes, |r: UploadReq| router::upload_rejection(r.owner, &r.reason))
        }
        _ => None,
    }
}
