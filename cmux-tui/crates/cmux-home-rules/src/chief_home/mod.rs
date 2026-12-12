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

use crate::ops::Cost::{Blocking, Constant, Derived};
use crate::ops::{Op, op};
use crate::ops::{OpError, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// This area's op names (without the `chief_home.` prefix).
pub const OPS: &[Op] = &[
    op("brain_home", Constant),
    op("chief_root", Constant),
    op("component", Constant),
    op("describe", Constant),
    op("has_own_home", Constant),
    op("named_chief", Derived),
    op("resolve", Derived),
    op("session_name", Constant),
    op("tab_host", Constant),
    op("uses_app_acpmux", Derived),
    // HomeChiefRecord.swift, HomeArchivedChiefs.swift
    op("record_list", Derived),
    op("archived_ids", Derived),
    op("archived_visible", Derived),
    op("archived_other_chiefs", Derived),
    op("archived_hidden", Derived),
    op("archived_openable", Derived),
    op("archived_hides", Derived),
    // HostedChiefModels.swift
    op("cloud_parse", Derived),
    op("cloud_choice", Constant),
    op("cloud_chiefs", Constant),
    // ChiefAppAcpmuxMove.swift, ChiefAppLinks.swift
    op("acpmux_plan", Derived),
    op("acpmux_mark_file", Constant),
    op("acpmux_read_mark", Constant),
    op("acpmux_mark_text", Constant),
    op("acpmux_on_app", Constant),
    op("acpmux_idle", Constant),
    op("app_links", Constant),
    // Stats both links and connects to the control socket.
    op("app_links_unclaimed", Blocking),
    op("app_temporary_link", Constant),
    // ChiefHomeDirectory.swift
    op("directory_home_parents", Constant),
    op("directory_admits", Constant),
    op("directory_homes", Derived),
    op("directory_owned", Derived),
    // HostedChiefLedger.swift, HostedChiefMigration.swift
    op("ledger_keys", Constant),
    op("ledger_is_refusal", Constant),
    op("ledger_host", Constant),
    op("hosted_wiring_copies", Derived),
    op("hosted_start", Derived),
    op("hosted_memory_step", Constant),
    op("hosted_brain", Derived),
    op("hosted_failure", Derived),
    // HostedChiefCopy.swift, HostedChiefCopy+Messages.swift
    op("hosted_copy_import_messages", Derived),
    op("hosted_copy_batches", Derived),
    op("hosted_copy_sorted", Derived),
    op("hosted_copy_encoded_size", Constant),
    op("hosted_copy_memory_batches", Derived),
    op("hosted_copy_memory_status", Constant),
    op("hosted_copy_memory_refusal", Constant),
    op("hosted_copy_history_refusal", Constant),
    op("hosted_copy_brains", Constant),
    // ChiefAdoption.swift
    op("adoption_plan", Derived),
    op("adoption_record", Derived),
    op("adoption_is_sidecar", Derived),
    op("adoption_raw_files", Derived),
    // ChiefMigration.swift, ChiefMigration+Read.swift, ChiefMigrationPlan.swift
    op("migration_session_component", Constant),
    op("migration_old_chiefs", Derived),
    op("migration_run_step", Derived),
    op("migration_plan", Derived),
    op("migration_memory", Derived),
    op("migration_has_memory", Derived),
    op("migration_host_state", Constant),
    op("migration_record", Derived),
    op("migration_log_line", Constant),
    op("migration_local_date", Constant),
    op("migration_time", Constant),
    op("migration_message", Constant),
    op("migration_read_log", Derived),
    op("migration_cursor", Derived),
    op("migration_pick_chief", Derived),
    op("migration_copy_skips", Constant),
    // ChiefConversationOwner+Brains.swift
    op("owner_brains_value", Constant),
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
