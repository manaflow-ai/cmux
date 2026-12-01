//! `cloud.machine.*` over `cmux.wire/1` (contract 1.3): list (paged),
//! watch, get, create, rename, start, pause, resize, delete,
//! idle_policy.set, keep, archive_delete, connect_info, board. Each op sends the checked params to
//! the backend op of the same name. The list's last page adds the latest surge ([`super::surge`]).

use crate::api::args;
use crate::api::models::{Machine, Revision, decode_connect_info};
use crate::api::{CloudError, ControlPlane, Ctx, codes, decode_answer};
use cmux_cloud_wire::{CloudMachineBoardOp, Op};
use serde::Deserialize;
use serde_json::{Map, Value, json};

/// A mutation answer `{machine}`; a create at the plan's cap may also name
/// the person's idle machine the backend paused to make room (`made_room`).
#[derive(Deserialize)]
struct MachineAnswer {
    machine: Machine,
    #[serde(default)]
    made_room: Option<MadeRoom>,
}

/// `made_room`: the machine paused so the create fits the cap.
#[derive(Deserialize)]
struct MadeRoom {
    machine: Machine,
}

/// `cloud.machine.list`: one page (`CloudMachineListResult`, with each
/// record's extra fields kept).
#[derive(Deserialize)]
struct MachinePage {
    machines: Vec<Machine>,
    next_cursor: Option<String>,
    /// The team's registry revision when the page was read.
    revision: Revision,
}

pub(super) fn run<C: ControlPlane>(
    ctx: &mut Ctx<'_, C>,
    lifecycle: &mut super::machine_lifecycle::Ledger,
    name: &str,
    raw: &Value,
) -> Result<Value, CloudError> {
    match name {
        "cloud.machine.list" => list(ctx, raw),
        "cloud.machine.pause_all" => {
            args::object(raw, &[])?;
            super::pause_all::run(ctx)
        }
        "cloud.machine.watch" => {
            // The events are the stream (`cloud.machine.watch` lines after
            // each op result); this read only names where it stands.
            args::object(raw, &[])?;
            Ok(json!({ "revision": ctx.projection.revision() }))
        }
        "cloud.machine.get" => {
            let map = args::object(raw, &["machine"])?;
            let id = args::id(map, "machine")?;
            let answer = ctx.wire(name, args::params(map, &["machine"]));
            let value = gone_if_not_found(ctx, id, answer)?.value;
            let machine: Machine = decode_answer(name, value)?;
            ctx.projection.upsert(machine.clone());
            Ok(json!(machine))
        }
        "cloud.machine.create" | "cloud.machine.place" => {
            // Optional create features are validated by the selected backend's
            // capabilities. Preserve them across this relay, including on a
            // backend that will return an explicit unsupported-option error.
            // Place takes create's params plus why and the folder; the server
            // decides the machine (cmux-platform ChatPlacement.ts).
            const CREATE: &[&str] = &[
                "name",
                "size",
                "image",
                "from_snapshot",
                // Who started it and how long it may live: the platform checks
                // and records both (origin, expires_at on the machine).
                "origin",
                "ttl_seconds",
                "size_name",
                "idle_seconds",
                "bootstrap",
                "machine_config_base64",
            ];
            const PLACE: &[&str] = &[
                "name",
                "size",
                "image",
                "from_snapshot",
                "origin",
                "ttl_seconds",
                "size_name",
                "idle_seconds",
                "bootstrap",
                "machine_config_base64",
                "provider",
                "purpose",
                "folder",
            ];
            let fields = if name == "cloud.machine.place" { PLACE } else { CREATE };
            let map = args::object(raw, fields)?;
            args::name(map, "name")?;
            args::size(map, "size")?;
            args::opt_id(map, "image")?;
            args::opt_id(map, "from_snapshot")?;
            machine_mutation(ctx, name, trimmed(map, fields))
        }
        "cloud.machine.rename" => {
            let map = args::object(raw, &["machine", "name"])?;
            args::id(map, "machine")?;
            args::name(map, "name")?.ok_or_else(|| CloudError::invalid("name is required"))?;
            machine_mutation(ctx, name, trimmed(map, &["machine", "name"]))
        }
        "cloud.machine.start" | "cloud.machine.pause" | "cloud.machine.delete" => {
            let map = args::object(raw, &["machine"])?;
            let id = args::id(map, "machine")?;
            lifecycle.run(ctx, name, id).map_err(|error| {
                if super::delete_retry::indeterminate(&error) || error.code == codes::BAD_RESPONSE {
                    super::delete_retry::retry_with_same_key(name, error)
                } else {
                    error
                }
            })
        }
        "cloud.machine.resize" => {
            let map = args::object(raw, &["machine", "size"])?;
            args::id(map, "machine")?;
            args::size(map, "size")?;
            machine_mutation(ctx, name, args::params(map, &["machine", "size"]))
        }
        "cloud.machine.idle_policy.set" => {
            let map = args::object(raw, &["machine", "idle_seconds"])?;
            args::id(map, "machine")?;
            args::int(map, "idle_seconds", 0, 604_800, 1)?
                .ok_or_else(|| CloudError::invalid("idle_seconds is required"))?;
            machine_mutation(ctx, name, args::params(map, &["machine", "idle_seconds"]))
        }
        "cloud.machine.keep" => {
            let map = args::object(raw, &["machine", "keep"])?;
            args::id(map, "machine")?;
            if !map.get("keep").is_some_and(Value::is_boolean) {
                return Err(CloudError::invalid("keep is required: true or false"));
            }
            machine_mutation(ctx, name, args::params(map, &["machine", "keep"]))
        }
        "cloud.machine.archive_delete" => {
            // The machine stays (paused, `delete_reason: requested`) until its
            // archive is ready; the platform's `cloud.machine.removed` follows.
            let map = args::object(raw, &["machine"])?;
            args::id(map, "machine")?;
            machine_mutation(ctx, name, args::params(map, &["machine"]))
        }
        "cloud.machine.connect_info" => {
            // Exactly one of `machine` and `host` (contract 1.7).
            let map = args::object(raw, &["machine", "host"])?;
            let machine = args::opt_id(map, "machine")?;
            let host = args::opt_id(map, "host")?;
            if machine.is_some() == host.is_some() {
                return Err(CloudError::invalid("give exactly one of machine and host"));
            }
            let answer = ctx.wire(name, args::params(map, &["machine", "host"]));
            let answer = match machine {
                Some(id) => gone_if_not_found(ctx, id, answer)?,
                None => answer?,
            };
            // A read never carries a credential: an answer with a token is a
            // protocol break, refused without echoing it.
            if answer.value.get("link_token").is_some() {
                return Err(CloudError::new(
                    codes::BAD_RESPONSE,
                    "cloud.machine.connect_info answered a credential; a read never carries one",
                ));
            }
            Ok(json!(decode_connect_info(name, answer.value)?))
        }
        "cloud.machine.board" => {
            // The team board (webviews/src/pages/board): the platform's
            // answer as it came, so the page gets every field of each
            // machine, usage and audit row. It must have the catalog's
            // shape: a broken answer is `bad_response`, never half a board.
            args::object(raw, &[])?;
            let value = ctx.wire(name, json!({}))?.value;
            decode_answer::<<CloudMachineBoardOp as Op>::Result>(name, value.clone())?;
            Ok(value)
        }
        _ => Err(CloudError::new(codes::UNKNOWN_OP, format!("{name} has no handler"))),
    }
}

/// `{deleted: true}`, or a bad answer.
pub(super) fn deleted(value: &Value) -> Result<(), CloudError> {
    if value.get("deleted") == Some(&Value::Bool(true)) {
        Ok(())
    } else {
        Err(CloudError::new(codes::BAD_RESPONSE, "a delete answered without deleted: true"))
    }
}

/// `cloud.machine.not_found` says the machine is gone: it leaves the
/// projection too. The error stays the answer.
fn gone_if_not_found<C: ControlPlane, T>(
    ctx: &mut Ctx<'_, C>,
    id: &str,
    answer: Result<T, CloudError>,
) -> Result<T, CloudError> {
    if let Err(error) = &answer
        && error.code == codes::NOT_FOUND
        && error.upstream_code.as_deref() == Some("cloud.machine.not_found")
    {
        ctx.projection.remove(id);
    }
    answer
}

/// The checked fields, with `name` trimmed as the check read it.
pub(super) fn trimmed(map: &Map<String, Value>, fields: &[&str]) -> Value {
    let mut params = args::params(map, fields);
    if let Some(Value::String(name)) = params.get_mut("name") {
        *name = name.trim().to_owned();
    }
    params
}

/// A mutation that answers `{machine}`: the record goes into the
/// projection (unless the projection already holds a newer one) and the
/// op answers `{machine}`, plus `made_room` when the backend paused one
/// of the person's idle machines to make room for a create.
pub(super) fn machine_mutation<C: ControlPlane>(
    ctx: &mut Ctx<'_, C>,
    op: &str,
    params: Value,
) -> Result<Value, CloudError> {
    let answer: MachineAnswer = decode_answer(op, ctx.wire(op, params)?.value)?;
    ctx.projection.upsert(answer.machine.clone());
    let Some(room) = answer.made_room else { return Ok(json!({ "machine": answer.machine })) };
    ctx.projection.upsert(room.machine.clone());
    Ok(json!({ "machine": answer.machine, "made_room": { "machine": room.machine } }))
}

/// One `cloud.machine.list` page.
fn list<C: ControlPlane>(ctx: &mut Ctx<'_, C>, raw: &Value) -> Result<Value, CloudError> {
    let map = args::object(raw, &["cursor", "limit"])?;
    let cursor = args::text(map, "cursor", 512)?;
    args::int(map, "limit", 1, 100, 1)?;
    let value = ctx.wire("cloud.machine.list", args::params(map, &["cursor", "limit"]))?.value;
    let page: MachinePage = decode_answer("cloud.machine.list", value)?;
    ctx.projection.apply_page(
        cursor,
        page.machines.clone(),
        page.next_cursor.as_deref(),
        Some(page.revision),
    );
    let mut answer = json!({
        "machines": page.machines,
        "next_cursor": page.next_cursor,
        "revision": ctx.projection.revision(),
    });
    // The last page also carries the latest surge (the Machines page's surge
    // card), from the whole projection; absent when no surge is listed.
    if page.next_cursor.is_none()
        && let Some(surge) = super::surge::latest(ctx.projection.machines())
    {
        answer["surge"] = json!(surge);
    }
    Ok(answer)
}
