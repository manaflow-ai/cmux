//! The drag ops: `window_sidebar_doc_drag_*`, `window_sidebar_group_drag_*`, `window_sidebar_list_drag_*`,
//! `window_tab_drag_session_*` and `window_tab_strip_drag_*` (split out of `window_rules_misc.rs` so it stays
//! under the file-size budget).

use super::*;

/// The prefixes of the drag ops this file answers.
pub(super) const DOMAINS: &[&[u8]] = &[
    b"window_sidebar_doc_drag_",
    b"window_sidebar_group_drag_",
    b"window_sidebar_list_drag_",
    b"window_tab_drag_session_",
    b"window_tab_strip_drag_",
];

pub(super) fn respond(operation: &[u8], request: &[u8]) -> Result<Value, i32> {
    let answer = match operation {
        // The sidebar document drag's drop rules (the app's `SidebarDragGeometry`): the slot under a point.
        b"window_sidebar_doc_drag_hit" => {
            let facts: DocDragFacts = read(request)?;
            let geometry = sidebar_doc_drag::Geometry::new(&facts.slots, facts.acceptance);
            json!({ "hit": geometry.hit(facts.x.unwrap_or_default(), facts.y.unwrap_or_default()) })
        }
        // A drop right before or after one named slot, if accepted there.
        b"window_sidebar_doc_drag_beside" => {
            let facts: DocDragFacts = read(request)?;
            let geometry = sidebar_doc_drag::Geometry::new(&facts.slots, facts.acceptance);
            json!({ "hit": geometry.beside(facts.key.as_deref().unwrap_or_default(), facts.after.unwrap_or(false)) })
        }
        // The base y a dragged card is hit-tested at (null: the drop stays as it was).
        b"window_sidebar_doc_drag_edge_y" => {
            let facts: DocDragFacts = read(request)?;
            let geometry = sidebar_doc_drag::Geometry::new(&facts.slots, facts.acceptance);
            json!({ "y": geometry.edge_y(
                facts.top.unwrap_or_default(),
                facts.bottom.unwrap_or_default(),
                facts.x.unwrap_or_default(),
                facts.moving_up.unwrap_or(false),
                facts.gap_y,
                facts.gap_height.unwrap_or_default(),
                facts.current.as_ref(),
                facts.reversing.unwrap_or(false),
            ) })
        }
        // A dragged sidebar group's drop rules (the app's `SidebarGroupDragPlan`): the list's top-level blocks.
        b"window_sidebar_group_drag_blocks" => {
            #[derive(Deserialize)]
            struct Facts {
                rows: Vec<sidebar_group_drag::Row>,
            }
            let facts: Facts = read(request)?;
            json!({ "blocks": sidebar_group_drag::blocks_of(&facts.rows) })
        }
        // Where a whole group entering the list from another window lands (null for an empty list).
        b"window_sidebar_group_drag_external_drop" => {
            #[derive(Deserialize)]
            struct Facts {
                blocks: Vec<sidebar_group_drag::Block>,
                y: f64,
            }
            let facts: Facts = read(request)?;
            json!({ "drop": sidebar_group_drag::external_drop(facts.y, &facts.blocks) })
        }
        // The lifted card's height: the group cut to its header and `maxRows` rows (default 3).
        b"window_sidebar_group_drag_card_height" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                rows: Vec<sidebar_group_drag::Range>,
                top: f64,
                full: f64,
                max_rows: Option<usize>,
            }
            let facts: Facts = read(request)?;
            let max_rows = facts.max_rows.unwrap_or(sidebar_group_drag::MAX_CARD_ROWS);
            json!({ "height": sidebar_group_drag::card_height(&facts.rows, facts.top, facts.full, max_rows) })
        }
        // A drag's plan: the origin slot, the accepted slots, the gap, every slot's landing top, and the slot a card centre takes.
        b"window_sidebar_group_drag_plan" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                blocks: Vec<sidebar_group_drag::Block>,
                group_top: f64,
                card: f64,
                lead: f64,
                trail: f64,
                allowed: Option<Vec<bool>>,
                card_centre: Option<f64>,
            }
            let facts: Facts = read(request)?;
            let plan = sidebar_group_drag::Plan::new(
                facts.blocks,
                facts.group_top,
                facts.card,
                facts.lead,
                facts.trail,
                facts.allowed,
            );
            json!({
                "origin": plan.origin,
                "allowed": plan.allowed,
                "gap": plan.gap(),
                "tops": (0..=plan.blocks.len()).map(|slot| plan.top_of(slot)).collect::<Vec<_>>(),
                "slot": facts.card_centre.map(|centre| plan.slot(centre)),
            })
        }
        // The tab drag session's decisions (the app's `TabDragSession`, `TabDragSession+Commit`): pointer velocity, commit path, gap slot, refusal and reveal rules.
        b"window_tab_drag_session_sample_velocity" => {
            #[derive(Deserialize)]
            struct Facts {
                previous: tab_drag_session::Velocity,
                last: Option<tab_drag_session::Sample>,
                now: tab_drag_session::Sample,
            }
            let facts: Facts = read(request)?;
            json!({ "velocity": tab_drag_session::sample_velocity(facts.previous, facts.last, facts.now) })
        }
        b"window_tab_drag_session_release_velocity" => {
            #[derive(Deserialize)]
            struct Facts {
                velocity: tab_drag_session::Velocity,
                last: Option<tab_drag_session::Sample>,
                time: f64,
            }
            let facts: Facts = read(request)?;
            json!({ "velocity": tab_drag_session::release_velocity(facts.velocity, facts.last, facts.time) })
        }
        b"window_tab_drag_session_commit_path" => {
            #[derive(Deserialize)]
            struct Facts {
                item: tab_drag_session::Item,
                outcome: tab_drag_session::Outcome,
            }
            let facts: Facts = read(request)?;
            json!({ "commit": tab_drag_session::commit_path(facts.item, facts.outcome) })
        }
        b"window_tab_drag_session_gap_slot" => {
            #[derive(Deserialize)]
            struct Facts {
                #[serde(default)]
                last: Option<tab_drag_session::LastDrop>,
            }
            let facts: Facts = read(request)?;
            json!({ "slot": tab_drag_session::gap_slot(facts.last) })
        }
        b"window_tab_drag_session_refuses_generic" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                ok: bool,
                outcome: tab_drag_session::Outcome,
                shown_before: u64,
                shown_now: u64,
            }
            let facts: Facts = read(request)?;
            json!({ "refuses": tab_drag_session::refuses_generic(facts.ok, facts.outcome, facts.shown_before, facts.shown_now) })
        }
        b"window_tab_drag_session_restores_early_reveal" => {
            let facts: tab_drag_session::EarlyReveal = read(request)?;
            json!({ "restores": tab_drag_session::restores_early_reveal(facts) })
        }
        b"window_tab_drag_session_reveals_landed" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                landed_on_other_machine: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "reveals": tab_drag_session::reveals_landed(facts.landed_on_other_machine) })
        }
        // The strip's in-strip drag rules (the app's `TabStripView+Drag`): tear-off distance, trailing limit, held reorder, autoscroll, settled order.
        b"window_tab_strip_drag_past_tear_off" => {
            #[derive(Deserialize)]
            struct Facts {
                x: f64,
                y: f64,
                width: f64,
                height: f64,
                distance: f64,
            }
            let facts: Facts = read(request)?;
            json!({ "past": tab_strip_drag::past_tear_off(facts.x, facts.y, facts.width, facts.height, facts.distance) })
        }
        b"window_tab_strip_drag_trailing_limit" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                is_pinned: bool,
                region_end: f64,
                viewport_end: f64,
            }
            let facts: Facts = read(request)?;
            json!({ "limit": tab_strip_drag::trailing_limit(facts.is_pinned, facts.region_end, facts.viewport_end) })
        }
        b"window_tab_strip_drag_held_index" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                index: usize,
                current_index: usize,
                group_changed: bool,
                other_widths: Vec<f64>,
                dragged_width: f64,
                content_x: f64,
                last_move_x: f64,
                /// The density's reorder threshold at its max tab width, and that max (0 = no threshold).
                reorder_threshold: f64,
                max_width: f64,
            }
            let facts: Facts = read(request)?;
            let threshold = |width: f64| {
                if facts.max_width > 0.0 {
                    facts.reorder_threshold * width / facts.max_width
                } else {
                    0.0
                }
            };
            json!({ "index": tab_strip_drag::held_index(
                facts.index,
                facts.current_index,
                facts.group_changed,
                &facts.other_widths,
                facts.dragged_width,
                facts.content_x,
                facts.last_move_x,
                threshold,
            ) })
        }
        b"window_tab_strip_drag_autoscroll_speed" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                local: f64,
                band: f64,
                edge: f64,
                viewport_width: f64,
                gain: f64,
            }
            let facts: Facts = read(request)?;
            json!({ "speed": tab_strip_drag::autoscroll_speed(facts.local, facts.band, facts.edge, facts.viewport_width, facts.gain) })
        }
        b"window_tab_strip_drag_reordered_ids" => {
            #[derive(Deserialize)]
            struct Facts {
                ids: Vec<String>,
                id: String,
                index: i64,
            }
            let facts: Facts = read(request)?;
            json!({ "ids": tab_strip_drag::reordered_ids(&facts.ids, &facts.id, facts.index) })
        }
        // The workspace list drag's rules (the app's `SidebarListDrag`, `SidebarListView+Drag`): the card's drop probe.
        b"window_sidebar_list_drag_probe" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                card: sidebar_list_drag::Rect,
                head_height: Option<f64>,
                y: f64,
                last_y: f64,
                moving_up: bool,
            }
            let facts: Facts = read(request)?;
            let card = sidebar_list_drag::probe_card(facts.card, facts.head_height);
            let up = sidebar_list_drag::moving_up(facts.y, facts.last_y, facts.moving_up);
            let (leading, centre) = sidebar_list_drag::probe_points(card, up);
            json!({ "card": card, "movingUp": up, "leading": leading, "centre": centre })
        }
        // The probe's record: the card point that decided, and where in its row the base y falls.
        b"window_sidebar_list_drag_probe_edge" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                used_centre: bool,
                moving_up: bool,
                centre: f64,
                leading: f64,
                base_y: Option<f64>,
                row_y: Option<f64>,
                row_height: Option<f64>,
            }
            let facts: Facts = read(request)?;
            let (edge, display_y) = sidebar_list_drag::probe_edge(
                facts.used_centre,
                facts.moving_up,
                facts.centre,
                facts.leading,
            );
            let fraction = match (facts.base_y, facts.row_y, facts.row_height) {
                (Some(y), Some(row_y), Some(height)) => {
                    Some(sidebar_list_drag::row_fraction(y, row_y, height))
                }
                _ => None,
            };
            json!({ "edge": edge, "displayY": display_y, "fraction": fraction })
        }
        // A document drag's hit y, whether its card is back over its home slot, and whether a refused hit keeps the gap.
        b"window_sidebar_list_drag_doc_point" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                rest_centred: bool,
                pointer_y: f64,
                grab_offset_y: f64,
                rest: sidebar_list_drag::Rect,
                lift_height: f64,
                probe_mid_y: f64,
            }
            let facts: Facts = read(request)?;
            let y = sidebar_list_drag::doc_card_y(
                facts.rest_centred,
                facts.pointer_y,
                facts.grab_offset_y,
                facts.rest.height,
                facts.lift_height,
                facts.probe_mid_y,
            );
            json!({ "y": y })
        }
        b"window_sidebar_list_drag_over_home" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                display_y: f64,
                rest: sidebar_list_drag::Rect,
            }
            let facts: Facts = read(request)?;
            json!({ "home": sidebar_list_drag::over_home(facts.display_y, facts.rest) })
        }
        b"window_sidebar_list_drag_keeps_gap" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                hit_accepted: bool,
                had_doc_target: bool,
                shows_gap: bool,
            }
            let facts: Facts = read(request)?;
            json!({ "keeps": sidebar_list_drag::keeps_last_gap(facts.hit_accepted, facts.had_doc_target, facts.shows_gap) })
        }
        // The lifted card at the lift: its rest shape, whether it morphs, its count badge.
        b"window_sidebar_list_drag_lift" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                row: sidebar_list_drag::Rect,
                inset: f64,
                lifted_rows: usize,
                stacked: bool,
                shown: usize,
                dragged: usize,
            }
            let facts: Facts = read(request)?;
            json!({
                "rest": sidebar_list_drag::rest_frame(facts.row, facts.inset),
                "morphs": sidebar_list_drag::morphs(facts.lifted_rows, facts.stacked),
                "count": sidebar_list_drag::lift_count(facts.stacked, facts.shown, facts.dragged),
            })
        }
        // One morph of the card toward the drop's shape (null: it has that shape).
        b"window_sidebar_list_drag_morph" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                old: sidebar_list_drag::Rect,
                shape: sidebar_list_drag::Rect,
                rest: bool,
                group_step_in: Option<f64>,
                inset: f64,
                pointer_x: f64,
                pointer_y: f64,
                grab_offset_x: f64,
                grab_offset_y: f64,
            }
            let facts: Facts = read(request)?;
            json!({ "morph": sidebar_list_drag::morph_step(
                facts.old,
                facts.shape,
                facts.rest,
                facts.group_step_in,
                facts.inset,
                facts.pointer_x,
                facts.pointer_y,
                facts.grab_offset_x,
                facts.grab_offset_y,
            ) })
        }
        // The landing's row picks: a row under a card, the rows a drag look moves, a landing needing no retarget.
        b"window_sidebar_list_drag_under_card" => {
            #[derive(Deserialize)]
            struct Facts {
                frame: sidebar_list_drag::Rect,
                cards: Vec<sidebar_list_drag::Rect>,
            }
            let facts: Facts = read(request)?;
            json!({ "under": sidebar_list_drag::is_under_card(facts.frame, &facts.cards) })
        }
        b"window_sidebar_list_drag_look_rows" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Facts {
                with_views: Vec<usize>,
                row_tops: Vec<f64>,
                realize_top: Option<f64>,
                realize_bottom: Option<f64>,
            }
            let facts: Facts = read(request)?;
            let realize = facts.realize_top.zip(facts.realize_bottom);
            json!({ "rows": sidebar_list_drag::look_rows(&facts.with_views, &facts.row_tops, realize) })
        }
        b"window_sidebar_list_drag_same_frame" => {
            #[derive(Deserialize)]
            struct Facts {
                frame: sidebar_list_drag::Rect,
                other: sidebar_list_drag::Rect,
            }
            let facts: Facts = read(request)?;
            json!({ "same": sidebar_list_drag::is_same_frame(facts.frame, facts.other) })
        }
        _ => return Err(ERR_INVALID),
    };
    Ok(answer)
}
