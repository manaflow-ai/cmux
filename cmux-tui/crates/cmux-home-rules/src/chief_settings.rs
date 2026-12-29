//! The `chief_settings` area: the Chief's settings snapshot the Mac card, and any other platform's,
//! renders. Each op is a stateless rule the Swift app used to hold:
//!
//! - [`names`]: the names a person reads for harness and model ids (`ChiefNames.swift`) and the official
//!   engines (`ChiefBackend.swift`, `HomeChiefSettingsView.harnessItems`).
//! - [`model_menu`]: the Model popup (`HomeChiefModelMenu.swift`).
//! - [`engine`]: the pickers' Default titles (`HomeChiefEngineTitles.swift`), the engine errors
//!   (`HomeChiefEngineError.swift`), the hosted brain's route (`HomeChiefHostedEngine.swift`), each Chief's
//!   harness (`HomeChiefHarnesses.swift`), recent picks (`HomeChiefModelRecents.swift`) and the snapshot's
//!   files (`HomeChiefFiles.swift`: engine.json, the offered report, the CodeRouter route).
//! - [`files`]: what the Chief's files' texts say in one read (`HomeChiefFiles.swift`).
//! - [`chief_names`]: renames being saved (`HomeChiefNames.swift`), rename failures
//!   (`HomeChiefRenameFailure.swift`) and the chief conversation's name (`HomeChiefName.swift`).
//! - [`connections`]: the Connections section's rows and visibility (`HomeChiefConnectionsSection.swift`).
//! - [`picture`]: the picture crop (`HomeChiefPictureCrop.swift`), the registry's media types
//!   (`HomeChiefAvatars.swift`, `ChiefAvatarPicture.swift`) and the picture file rules (`HomeChiefFiles.swift`).
//! - [`avatar_uploads`]: the person's own avatar uploads' keys, limits, newest file and race order
//!   (`ChiefAvatarUploads.swift`).
//! - [`computer`]: the computer section's and control bar's decisions (`HomeChiefComputerSection.swift`,
//!   `HomeChiefComputerControlBar.swift`).
//!
//! Every text a person reads comes from the request's optional `strings` ([`Strings`]): the app passes
//! its localized words, and a request without them reads in English.

pub mod avatar_uploads;
pub mod card;
pub mod chief_names;
pub mod computer;
pub mod computer_lease;
pub mod connections;
pub mod engine;
pub mod files;
pub mod model_menu;
pub mod names;
pub mod picture;

use crate::ops::Cost::{Constant, Derived};
use crate::ops::OpError;
use crate::ops::{Op, op};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// This area's op names (without the `chief_settings.` prefix).
pub const OPS: &[Op] = &[
    // names
    op("harnessName", Derived),
    op("modelName", Derived),
    op("backends", Derived),
    op("backendTitle", Derived),
    op("backendBadge", Constant),
    op("harnessItems", Derived),
    // model menu
    op("modelMenu", Derived),
    op("modelRelease", Derived),
    op("modelDisplayName", Derived),
    // engine
    op("engineTitles", Derived),
    op("defaultTitled", Constant),
    op("engineError", Constant),
    op("hostedOffer", Constant),
    op("hostedPatch", Derived),
    op("hostedConfig", Derived),
    op("hostedSnapshot", Derived),
    op("harnesses", Derived),
    op("recentsRemember", Derived),
    op("engineChoice", Derived),
    op("snapshotOffering", Derived),
    op("routeConfigured", Derived),
    // files
    op("filesRead", Derived),
    // chief names
    op("namesStep", Derived),
    op("namesOf", Derived),
    op("namesAll", Derived),
    op("localRecords", Derived),
    op("localRename", Constant),
    op("renameFailure", Derived),
    op("conversationRenameFailure", Derived),
    op("nextName", Derived),
    op("titleMigration", Derived),
    op("selectChief", Derived),
    // picture
    op("cropStep", Derived),
    op("cropRender", Constant),
    op("registryMediaType", Derived),
    op("pictureExtension", Constant),
    op("pictureFileName", Constant),
    op("namesPicture", Constant),
    op("avatarShown", Derived),
    op("pathKey", Constant),
    op("squareCrop", Constant),
    op("squaredCacheName", Constant),
    // avatar uploads
    op("uploadKey", Derived),
    op("uploadIsKey", Derived),
    op("uploadLimits", Derived),
    op("uploadNewest", Derived),
    op("uploadStamp", Derived),
    op("uploadPublish", Derived),
    // computer
    op("controlLine", Constant),
    op("computerSection", Derived),
    op("computerNote", Derived),
    op("computerPoll", Constant),
    // computer lease
    op("computerLeaseCurrent", Derived),
    op("computerLeasePerform", Derived),
    op("computerLeaseRun", Constant),
    op("computerLeaseNotHeld", Derived),
    op("computerLeaseInUse", Constant),
    op("computerLeaseInput", Derived),
    op("computerLeaseApply", Derived),
    op("computerMachineKey", Constant),
    op("computerTrimmedReason", Constant),
    op("computerMachineName", Derived),
    op("computerMachineGone", Derived),
    op("computerAttached", Derived),
    op("computerMachineStatus", Constant),
    op("computerAgentActs", Constant),
    // connections
    op("connectionsView", Derived),
    // card and profile
    op("keepsHarness", Derived),
    op("harnessPick", Derived),
    op("modelPick", Derived),
    op("popupItems", Derived),
    op("modelMenuSelected", Derived),
    op("computerItems", Derived),
    op("nameCommit", Constant),
    op("primaryRow", Constant),
    op("profileGate", Constant),
    op("gateNote", Derived),
    op("profileControl", Derived),
];

/// Runs `chief_settings.NAME`.
pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "harnessName" | "modelName" | "backends" | "backendTitle" | "backendBadge"
        | "harnessItems" => names::call(name, request),
        "modelMenu" | "modelRelease" | "modelDisplayName" => model_menu::call(name, request),
        "engineTitles" | "defaultTitled" | "engineError" | "hostedOffer" | "hostedPatch"
        | "hostedConfig" | "hostedSnapshot" | "harnesses" | "recentsRemember" | "engineChoice"
        | "snapshotOffering" | "routeConfigured" => engine::call(name, request),
        "filesRead" => files::call(name, request),
        "namesStep"
        | "namesOf"
        | "namesAll"
        | "localRecords"
        | "localRename"
        | "renameFailure"
        | "conversationRenameFailure"
        | "nextName"
        | "titleMigration"
        | "selectChief" => chief_names::call(name, request),
        "cropStep" | "cropRender" | "registryMediaType" | "pictureExtension"
        | "pictureFileName" | "namesPicture" | "avatarShown" | "pathKey" | "squareCrop"
        | "squaredCacheName" => picture::call(name, request),
        "uploadKey" | "uploadIsKey" | "uploadLimits" | "uploadNewest" | "uploadStamp"
        | "uploadPublish" => avatar_uploads::call(name, request),
        "controlLine" | "computerSection" | "computerNote" | "computerPoll" => {
            computer::call(name, request)
        }
        "connectionsView" => connections::call(name, request),
        name if crate::ops::has(computer_lease::OPS, name) => computer_lease::call(name, request),
        "keepsHarness" | "harnessPick" | "modelPick" | "popupItems" | "modelMenuSelected"
        | "computerItems" | "nameCommit" | "primaryRow" | "profileGate" | "gateNote"
        | "profileControl" => card::call(name, request),
        _ => Err(OpError::Unknown),
    }
}

/// The words the rules put in titles, as the app localizes them (`HomeEngineStrings`, `HomeStrings`,
/// `ChiefBackend.title`). Every field defaults to the English the Swift strings default to.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Strings {
    /// `home.engine.models.recent`.
    pub recent_section: String,
    /// `home.engine.models.planAndExecute`.
    pub plan_and_execute_section: String,
    /// `home.engine.models.other`.
    pub other_models_section: String,
    /// `home.engine.models.older`.
    pub older_models_section: String,
    /// `home.engine.models.opusPlan`.
    pub opus_plan_title: String,
    /// `home.engine.models.contextVariant` (`%1$@ · %2$@ context`: the model, the window).
    pub context_variant_format: String,
    /// `home.engine.default`.
    pub default_value: String,
    /// `home.engine.defaultNamed` (`Default (%@)`).
    pub default_named_format: String,
    /// Effort titles by effort id (`home.engine.effort.*`), over the English ones.
    pub efforts: BTreeMap<String, String>,
    /// Official engine titles by harness id (`home.chief.backend.*`), over the English ones.
    pub backends: BTreeMap<String, String>,
    /// Official engine hints by harness id (`home.chief.backend.*Hint`), over the English ones.
    pub hints: BTreeMap<String, String>,
    /// `HomeStrings.chiefName` (the chief conversation's name, N1).
    pub chief_name: String,
    /// `HomeStrings.title` (Home's localized title, an old default chief title).
    pub home_title: String,
    /// Engine error texts by error kind (`home.engine.error.*`; `refused` is the `%@` format,
    /// `agentsDisabled` is `HomeStrings.chiefAgentsDisabled`), over the English ones.
    pub errors: BTreeMap<String, String>,
}

impl Default for Strings {
    fn default() -> Self {
        Strings {
            recent_section: "Recent".into(),
            plan_and_execute_section: "Plan and Execute".into(),
            other_models_section: "Other Models".into(),
            older_models_section: "Older Models".into(),
            opus_plan_title: "Opus Plans, Sonnet Executes".into(),
            context_variant_format: "%1$@ · %2$@ context".into(),
            default_value: "Default".into(),
            default_named_format: "Default (%@)".into(),
            efforts: BTreeMap::new(),
            backends: BTreeMap::new(),
            hints: BTreeMap::new(),
            chief_name: "Chief".into(),
            home_title: "Home".into(),
            errors: BTreeMap::new(),
        }
    }
}

impl Strings {
    /// An effort level's name; one the app does not know shows as the brain names it.
    pub fn effort_title(&self, id: &str) -> String {
        if let Some(title) = self.efforts.get(id) {
            return title.clone();
        }
        match id {
            "off" => "Off",
            "minimal" => "Minimal",
            "low" => "Low",
            "medium" => "Medium",
            "high" => "High",
            "xhigh" => "Extra High",
            "max" => "Max",
            other => other,
        }
        .to_owned()
    }
}

/// The request's `strings` (English when absent or not an object of strings).
pub(crate) fn strings(request: &Value) -> Strings {
    request.get("strings").and_then(|value| Strings::deserialize(value).ok()).unwrap_or_default()
}

/// Foundation's `String(format:)` for `%@` arguments: `%@` takes the next argument, `%N$@` the Nth,
/// `%%` is a percent sign.
pub fn format(template: &str, args: &[&str]) -> String {
    let bytes = template.as_bytes();
    let extra: usize = args.iter().map(|a| a.len()).sum();
    let mut out = String::with_capacity(template.len().saturating_add(extra));
    let mut next = 0usize;
    let mut chunk_start = 0usize;
    let mut i = 0usize;
    while let Some(&b) = bytes.get(i) {
        if b != b'%' {
            i = i.saturating_add(1);
            continue;
        }
        if let Some(chunk) = template.get(chunk_start..i) {
            out.push_str(chunk);
        }
        let next_i = i.saturating_add(1);
        if bytes.get(next_i) == Some(&b'%') {
            out.push('%');
            i = i.saturating_add(2);
            chunk_start = i;
            continue;
        }
        if bytes.get(next_i) == Some(&b'@') {
            out.push_str(args.get(next).copied().unwrap_or(""));
            next = next.saturating_add(1);
            i = i.saturating_add(2);
            chunk_start = i;
            continue;
        }
        // %N$@
        let mut j = next_i;
        while bytes.get(j).is_some_and(u8::is_ascii_digit) {
            j = j.saturating_add(1);
        }
        if j > next_i
            && bytes.get(j) == Some(&b'$')
            && bytes.get(j.saturating_add(1)) == Some(&b'@')
        {
            let index = template.get(next_i..j).and_then(|d| d.parse::<usize>().ok()).unwrap_or(0);
            out.push_str(index.checked_sub(1).and_then(|n| args.get(n)).copied().unwrap_or(""));
            i = j.saturating_add(2);
            chunk_start = i;
            continue;
        }
        out.push('%');
        i = next_i;
        chunk_start = i;
    }
    if let Some(tail) = template.get(chunk_start..) {
        out.push_str(tail);
    }
    out
}

/// Swift's `trimmingCharacters(in: .whitespacesAndNewlines)`.
pub(crate) fn trim(text: &str) -> &str {
    text.trim()
}

#[cfg(test)]
#[path = "chief_settings_tests.rs"]
mod tests;
