//! The `chief_home` area's ops: where each Chief's home lives and how it moves, one rule for every build and
//! platform. Moved from CmuxNextHomeEngine (`ChiefHome.swift`, `ChiefHome+NamedChief.swift`,
//! `ChiefHomeDirectory.swift`, `HomeChiefRecord.swift`, `HomeArchivedChiefs.swift`, `ChiefAppAcpmuxMove.swift`,
//! `ChiefAppLinks.swift`, `ChiefAdoption.swift`, `ChiefMigration*.swift`) and CmuxNextHostedChief
//! (`HostedChiefModels.swift`, `HostedChiefLedger.swift`, `HostedChiefMigration.swift`). The files, locks,
//! SQLite reads and network calls stay in Swift; it hands these ops what it read and does what they decide.

pub mod acpmux;
pub mod adoption;
mod build;
pub mod directory;
pub mod home;
pub mod hosted;
pub mod hosted_copy;
pub mod migration;
mod path;
pub mod records;
pub(crate) mod time;

use crate::ops::{OpError, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// This area's op names (without the `chief_home.` prefix).
pub const OPS: &[&str] = &[
    "brain_home",
    "chief_root",
    "component",
    "describe",
    "has_own_home",
    "named_chief",
    "resolve",
    "session_name",
    "tab_host",
    "uses_app_acpmux",
    // HomeChiefRecord.swift, HomeArchivedChiefs.swift
    "record_list",
    "archived_ids",
    "archived_visible",
    "archived_other_chiefs",
    "archived_hidden",
    "archived_openable",
    "archived_hides",
    // HostedChiefModels.swift
    "cloud_parse",
    "cloud_choice",
    "cloud_chiefs",
    // ChiefAppAcpmuxMove.swift, ChiefAppLinks.swift
    "acpmux_plan",
    "acpmux_mark_file",
    "acpmux_read_mark",
    "acpmux_mark_text",
    "acpmux_on_app",
    "acpmux_idle",
    "app_links",
    "app_links_unclaimed",
    "app_temporary_link",
    // ChiefHomeDirectory.swift
    "directory_home_parents",
    "directory_admits",
    "directory_homes",
    "directory_owned",
    // HostedChiefLedger.swift, HostedChiefMigration.swift
    "ledger_keys",
    "ledger_is_refusal",
    "ledger_host",
    "hosted_wiring_copies",
    "hosted_start",
    "hosted_memory_step",
    "hosted_brain",
    "hosted_failure",
    // HostedChiefCopy.swift, HostedChiefCopy+Messages.swift
    "hosted_copy_import_messages",
    "hosted_copy_batches",
    "hosted_copy_sorted",
    "hosted_copy_encoded_size",
    "hosted_copy_memory_batches",
    "hosted_copy_memory_status",
    "hosted_copy_memory_refusal",
    "hosted_copy_history_refusal",
    "hosted_copy_brains",
    // ChiefAdoption.swift
    "adoption_plan",
    "adoption_record",
    "adoption_is_sidecar",
    "adoption_raw_files",
    // ChiefMigration.swift, ChiefMigration+Read.swift, ChiefMigrationPlan.swift
    "migration_session_component",
    "migration_old_chiefs",
    "migration_run_step",
    "migration_plan",
    "migration_memory",
    "migration_has_memory",
    "migration_host_state",
    "migration_record",
    "migration_log_line",
    "migration_local_date",
    "migration_time",
    "migration_message",
    "migration_read_log",
    "migration_cursor",
    "migration_pick_chief",
    "migration_copy_skips",
    // ChiefConversationOwner+Brains.swift
    "owner_brains_value",
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DescribeRequest {
    #[serde(flatten)]
    home: home::Home,
    #[serde(default)]
    own_acpmux: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BundleRequest {
    #[serde(default, rename = "bundleID")]
    bundle_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RootRequest {
    #[serde(default)]
    environment: BTreeMap<String, String>,
    user_home: String,
}

#[derive(Deserialize)]
struct RawRequest {
    raw: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PathRequest {
    path: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BrainHomeRequest {
    mux_home: String,
    #[serde(default)]
    chief: Option<String>,
}

#[derive(Deserialize)]
struct ParticipantsRequest {
    participants: Vec<home::Participant>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AppAcpmuxRequest {
    #[serde(default)]
    isolated: bool,
    #[serde(default, rename = "buildID")]
    build_id: Option<String>,
    #[serde(default)]
    own_acpmux: Option<bool>,
    #[serde(default)]
    environment: BTreeMap<String, String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct OwnHomeReply {
    own_home: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AppAcpmuxReply {
    own_acpmux: bool,
    uses_app_acpmux: bool,
}

#[derive(Serialize)]
struct RootReply {
    root: String,
}

#[derive(Serialize)]
struct ComponentReply {
    component: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct TabHostReply {
    tab_host: String,
}

#[derive(Serialize)]
struct SessionReply {
    session: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct BrainHomeReply {
    brain_home: String,
}

#[derive(Serialize)]
struct NamedChiefReply {
    chief: Option<String>,
}

/// Runs `chief_home.NAME`.
pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        // ChiefHome.swift
        "resolve" => {
            let request: home::ResolveRequest = parse(request)?;
            let resolved = home::resolve(&request);
            reply(&home::describe(&resolved, home::own_acpmux(&request.environment)))
        }
        "describe" => {
            let request: DescribeRequest = parse(request)?;
            reply(&home::describe(&request.home, request.own_acpmux))
        }
        "has_own_home" => {
            let request: BundleRequest = parse(request)?;
            reply(&OwnHomeReply { own_home: home::has_own_home(request.bundle_id.as_deref()) })
        }
        "uses_app_acpmux" => {
            let request: AppAcpmuxRequest = parse(request)?;
            let own = request.own_acpmux.unwrap_or_else(|| home::own_acpmux(&request.environment));
            reply(&AppAcpmuxReply {
                own_acpmux: own,
                uses_app_acpmux: home::uses_app_acpmux(
                    request.isolated,
                    request.build_id.as_deref(),
                    own,
                ),
            })
        }
        "chief_root" => {
            let request: RootRequest = parse(request)?;
            reply(&RootReply { root: home::chief_root(&request.environment, &request.user_home) })
        }
        "component" => {
            let request: RawRequest = parse(request)?;
            reply(&ComponentReply { component: home::component(&request.raw) })
        }
        "tab_host" => {
            let request: PathRequest = parse(request)?;
            reply(&TabHostReply { tab_host: home::tab_host(&request.path) })
        }
        "session_name" => {
            let request: PathRequest = parse(request)?;
            reply(&SessionReply { session: home::session_name(&request.path) })
        }
        // ChiefHome+NamedChief.swift
        "brain_home" => {
            let request: BrainHomeRequest = parse(request)?;
            reply(&BrainHomeReply {
                brain_home: home::brain_home(&request.mux_home, request.chief.as_deref()),
            })
        }
        "named_chief" => {
            let request: ParticipantsRequest = parse(request)?;
            reply(&NamedChiefReply { chief: home::named_chief(&request.participants) })
        }
        _ => calls::call(name, request),
    }
}

mod calls;
