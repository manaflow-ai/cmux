//! Placement, bridging, and landed-toast ops split out of `cloud_move` to keep both modules concise.

use cmux_cloud_start_core::moves::{bridge, landed, place, priority};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::ERR_INVALID;
use crate::json_out::{OutputSlice, write_json, write_obj};

fn read<'a, T: Deserialize<'a>>(request: &'a [u8]) -> Result<T, i32> {
    serde_json::from_slice(request).map_err(|_| ERR_INVALID)
}

fn to_value<T: Serialize>(value: T) -> Result<Value, i32> {
    serde_json::to_value(value).map_err(|_| ERR_INVALID)
}

pub(super) fn respond_into(
    operation: &[u8],
    request: &[u8],
    out: &mut OutputSlice<'_>,
) -> Result<(), i32> {
    match operation {
        // Where a chat runs and moving it (`moves/place.rs`): the move's state machine and its
        // view, the Auto rule, Evacuate's plan and the own-VM pick.
        b"cloud_move_place_reduce" => {
            #[derive(Deserialize)]
            struct Request {
                flow: Option<place::Flow>,
                event: place::Event,
            }
            let request: Request = read(request)?;
            let (flow, next) = place::reduce(request.flow, request.event);
            write_obj!(out, { "flow" => flow, "next" => next })
        }
        b"cloud_move_place_view" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                flow: place::Flow,
                now_ms: u64,
            }
            let request: Request = read(request)?;
            write_json(out, &place::view(&request.flow, request.now_ms))
        }
        // The Auto rule on the daemon's host budget verdict (memory, battery, over budget) and
        // the app's own sleep, disk and idle readings; `shadowLine`, when the verdict alone would
        // move the chat, is the line the app appends to `auto-shadow.jsonl`.
        b"cloud_move_place_auto" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                mode: place::Mode,
                chat: place::ChatState,
                #[serde(default)]
                session: String,
                #[serde(default)]
                now_ms: u64,
                own: place::verdict::Own,
                #[serde(default)]
                verdict: Option<place::verdict::Verdict>,
            }
            let request: Request = read(request)?;
            let judgment = place::verdict::judge(
                request.mode,
                &request.chat,
                &request.own,
                &request.session,
                request.verdict.as_ref(),
            );
            let line = place::verdict::shadow_line(request.now_ms, &request.session, &judgment);
            let mut answer = to_value(judgment)?;
            if let (Some(line), Some(obj)) = (line, answer.as_object_mut()) {
                obj.insert("shadowLine".into(), Value::String(line));
            }
            write_json(out, &answer)
        }
        b"cloud_move_place_evacuate" => {
            #[derive(Deserialize)]
            struct Request {
                chats: Vec<place::EvacuateChat>,
                #[serde(default)]
                selected: Option<Vec<String>>,
                /// `toCloud` (Evacuate, the default) or `toLocal` (Bring Back All).
                #[serde(default)]
                direction: Option<place::Direction>,
            }
            let request: Request = read(request)?;
            write_json(
                out,
                &place::evacuate_toward(
                    &request.chats,
                    request.selected.as_deref(),
                    request.direction.unwrap_or(place::Direction::ToCloud),
                ),
            )
        }
        // One chat's cloud control: blocked (signed out, no plan) or every slot held
        // (`moves/priority.rs` `control`, from `Admit`). The app sends facts; the state is Rust's.
        b"cloud_move_place_control" => {
            let facts: priority::ControlFacts = read(request)?;
            write_json(out, &priority::control(&facts))
        }
        b"cloud_move_place_vm_failure" => {
            let error: place::VmError = read(request)?;
            write_obj!(out, { "cause" => place::vm_failure_cause(&error) })
        }
        b"cloud_move_place_own_machine" => {
            #[derive(Deserialize)]
            struct Request {
                session: String,
                #[serde(default)]
                before: Option<String>,
                #[serde(default)]
                machines: Vec<place::Machine>,
            }
            let request: Request = read(request)?;
            write_json(
                out,
                &place::own_machine(&request.session, request.before.as_deref(), &request.machines),
            )
        }
        // Move to Cloud's done toast, with how the folder landed (hq RFD 0066 piece 1, look C).
        b"cloud_move_landed_toast" => {
            #[derive(Deserialize)]
            struct Request {
                moved: String,
                landed: Option<landed::Landed>,
            }
            let request: Request = read(request)?;
            write_obj!(out, {
                "toast" => landed::toast(&request.moved, request.landed.as_ref()),
            })
        }
        // The bridging steps behind a moved chat (`moves/bridge.rs`): `line` is the last line of
        // `cmux link project sync-status --follow` (none before its first).
        b"cloud_move_bridge" => {
            #[derive(Deserialize)]
            struct Request {
                #[serde(default)]
                line: Option<String>,
                #[serde(default)]
                names: bridge::Names,
            }
            let request: Request = read(request)?;
            let line = request.line.as_deref().and_then(bridge::read);
            write_json(out, &bridge::view(line.as_ref(), &request.names))
        }
        b"cloud_move_place_steps" => {
            #[derive(Serialize)]
            #[serde(rename_all = "camelCase")]
            struct StepInfo {
                step: &'static str,
                cancellable: bool,
                landed: bool,
                agent_move_phases: &'static [&'static str],
            }
            let steps: Vec<StepInfo> = place::Step::ALL
                .iter()
                .map(|step| StepInfo {
                    step: step.name(),
                    cancellable: step.cancellable(),
                    landed: step.landed(),
                    agent_move_phases: step.agent_move_phases(),
                })
                .collect();
            write_obj!(out, { "budgetMs" => place::BUDGET_MS, "steps" => steps })
        }
        _ => Err(ERR_INVALID),
    }
}
