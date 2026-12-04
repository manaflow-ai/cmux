//! `cloud.snapshot.*` over `cmux.wire/1`: list (one machine or the team),
//! create, restore (a new machine), delete. Fork is gone: a restore makes
//! the new machine.

use super::machine::{deleted, machine_mutation, trimmed};
use crate::api::args;
use crate::api::models::check_revision;
use crate::api::{CloudError, ControlPlane, Ctx, codes, decode_answer};
use cmux_cloud_wire::{CloudSnapshotCreateOp, CloudSnapshotListOp, Op};
use serde_json::{Value, json};

pub(super) fn run<C: ControlPlane>(
    ctx: &mut Ctx<'_, C>,
    name: &str,
    raw: &Value,
) -> Result<Value, CloudError> {
    match name {
        "cloud.snapshot.list" => {
            let map = args::object(raw, &["machine"])?;
            args::opt_id(map, "machine")?;
            let mut list: <CloudSnapshotListOp as Op>::Result =
                decode_answer(name, ctx.wire(name, args::params(map, &["machine"]))?.value)?;
            for snapshot in &mut list.snapshots {
                check_revision(name, &mut snapshot.revision)?;
            }
            Ok(json!({ "snapshots": list.snapshots }))
        }
        "cloud.snapshot.create" => {
            let map = args::object(raw, &["machine", "name"])?;
            args::id(map, "machine")?;
            args::text(map, "name", 80)?;
            let mut answer: <CloudSnapshotCreateOp as Op>::Result = decode_answer(
                name,
                ctx.wire(name, args::params(map, &["machine", "name"]))?.value,
            )?;
            check_revision(name, &mut answer.snapshot.revision)?;
            Ok(json!({ "snapshot": answer.snapshot }))
        }
        "cloud.snapshot.restore" => {
            // `size`: a ladder name the restored machine grows to, never below the snapshot's own (cmux-platform
            // Snapshot.ts `forkSize`); the composer's Cloud options send their picked size with a snapshot.
            let map = args::object(raw, &["snapshot", "name", "size"])?;
            args::id(map, "snapshot")?;
            args::name(map, "name")?;
            ladder_size(map)?;
            machine_mutation(ctx, name, trimmed(map, &["snapshot", "name", "size"]))
        }
        "cloud.snapshot.delete" => {
            let map = args::object(raw, &["snapshot"])?;
            args::id(map, "snapshot")?;
            deleted(&ctx.wire(name, args::params(map, &["snapshot"]))?.value)?;
            Ok(json!({ "deleted": true }))
        }
        _ => Err(CloudError::new(codes::UNKNOWN_OP, format!("{name} has no handler"))),
    }
}

/// The sizes a restore may name (cmux-platform `CHAT_SIZE_NAMES`).
const LADDER: &[&str] = &["sm", "md", "lg", "xl", "2xl"];

/// An optional `size` that is a [`LADDER`] name.
fn ladder_size(map: &serde_json::Map<String, Value>) -> Result<(), CloudError> {
    match map.get("size") {
        None => Ok(()),
        Some(Value::String(size)) if LADDER.contains(&size.as_str()) => Ok(()),
        Some(_) => Err(CloudError::invalid(format!("size must be one of {}", LADDER.join(", ")))),
    }
}
