//! The `welcome` area's ops: first run and the Chief's small tools.
//!
//! - [`script`]: the welcome's three messages, their pacing, the import request and the about text with
//!   the person's shortcuts (`ChiefWelcome`, `ChiefWelcome+Shortcuts`, `ChiefWelcomePlayer`'s steps).
//! - [`intro`]: which intro an empty Chief conversation shows and what showing it records
//!   (`ChiefIntroStore`, `ChiefIntroKind`), and whether the Switching card shows (`HomeSwitchKeysSource`).
//! - [`onboarding`]: Meet Chief's once-per-install state, its steps, where a Chief chat shows it and the
//!   look step's text size (`ChiefOnboarding`).
//! - [`pet`]: each Chief's pet character (`ChiefMascotPicks`) and the pet's notice from a daemon
//!   notification (`ChiefPetNotice+Daemon`).
//! - [`views`]: the Chief view gallery's Fleet and Landing reads and its agent rows (`ChiefViewsFeeds`,
//!   `ChiefViewsAgent`).
//! - [`tools`]: the `optchat-chief` usage and memory tools' lookup and arguments (`ChiefUsageTool`,
//!   `ChiefMemoryTool`).
//! - [`memory`]: the Memory Inspector's rules and its answers' decoding (`ChiefMemoryInspectorModel`
//!   and its `ChiefMemory*` values).
//! - [`colors`]: each chat's own bubble colours (`HomeChatColorStore`, `HomeColor(hex:)`).
//! - [`attachments`]: the attachment cache's file names, thumbnail source and eviction
//!   (`HomeAttachmentCache`).
//!
//! I/O (defaults, files, processes, the network, timers) stays in Swift: it reads, asks the op, and does
//! what the reply says.

pub mod attachments;
pub mod colors;
pub mod intro;
pub mod memory;
pub mod onboarding;
pub mod pet;
pub mod script;
pub mod text;
pub mod tools;
pub mod views;

use crate::ops::Cost::{Constant, Derived};
use crate::ops::OpError;
use crate::ops::{Op, op};
use serde_json::Value;

/// This area's op names (without the `welcome.` prefix).
pub const OPS: &[Op] = &[
    // script
    op("beats", Derived),
    op("typingTime", Constant),
    op("readingPause", Constant),
    op("playSteps", Derived),
    op("importRequest", Derived),
    op("shortcut", Derived),
    op("shortcutActions", Derived),
    op("aboutText", Derived),
    // intro
    op("intro", Derived),
    op("markShown", Constant),
    op("switchKeys", Constant),
    // onboarding
    op("onboarding", Derived),
    op("onboardingPlace", Derived),
    op("onboardingLook", Constant),
    // pet
    op("mascotPicksLoad", Derived),
    op("mascot", Derived),
    op("mascotPicked", Derived),
    op("mascotRemember", Derived),
    op("petNotice", Derived),
    // views
    op("fleetDataUrl", Constant),
    op("validFleetUrl", Constant),
    op("fleetReply", Derived),
    op("landingSearchUrls", Derived),
    op("searchDay", Derived),
    op("landingPrs", Derived),
    op("landingReply", Derived),
    op("validPullRequestUrl", Constant),
    op("agentRows", Derived),
    // tools
    op("usageToolCandidates", Derived),
    op("usageToolArgs", Derived),
    op("usageToolFailure", Derived),
    op("memoryToolPath", Derived),
    op("memoryToolArgs", Constant),
    op("memoryToolFailure", Derived),
    // memory
    op("memoryDecode", Derived),
    op("memoryReloadCalls", Derived),
    op("memoryOpen", Derived),
    op("memoryBack", Derived),
    op("memorySearch", Derived),
    op("memoryTextOf", Derived),
    op("memoryChangeCall", Constant),
    op("memoryUndoLast", Derived),
    op("memoryIsStale", Derived),
    op("memoryDescribe", Constant),
    op("memoryTargetQuery", Derived),
    // colors
    op("colorHex", Derived),
    op("chatColorsLoad", Derived),
    op("chatColorsSet", Derived),
    op("chatColorsApply", Derived),
    op("chatColorsFromHexes", Derived),
    op("chatColorsSummary", Derived),
    // attachments
    op("attachmentFileName", Constant),
    op("attachmentThumbnailSource", Derived),
    op("attachmentTrim", Derived),
];

/// Runs `welcome.NAME`.
pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "beats" | "typingTime" | "readingPause" | "playSteps" | "importRequest" | "shortcut"
        | "shortcutActions" | "aboutText" => script::call(name, request),
        "intro" | "markShown" | "switchKeys" => intro::call(name, request),
        "onboarding" | "onboardingPlace" | "onboardingLook" => onboarding::call(name, request),
        "mascotPicksLoad" | "mascot" | "mascotPicked" | "mascotRemember" | "petNotice" => {
            pet::call(name, request)
        }
        "fleetDataUrl"
        | "validFleetUrl"
        | "fleetReply"
        | "landingSearchUrls"
        | "searchDay"
        | "landingPrs"
        | "landingReply"
        | "validPullRequestUrl"
        | "agentRows" => views::call(name, request),
        "usageToolCandidates"
        | "usageToolArgs"
        | "usageToolFailure"
        | "memoryToolPath"
        | "memoryToolArgs"
        | "memoryToolFailure" => tools::call(name, request),
        "memoryDecode" | "memoryReloadCalls" | "memoryOpen" | "memoryBack" | "memorySearch"
        | "memoryTextOf" | "memoryChangeCall" | "memoryUndoLast" | "memoryIsStale"
        | "memoryDescribe" | "memoryTargetQuery" => memory::call(name, request),
        "colorHex"
        | "chatColorsLoad"
        | "chatColorsSet"
        | "chatColorsApply"
        | "chatColorsFromHexes"
        | "chatColorsSummary" => colors::call(name, request),
        "attachmentFileName" | "attachmentThumbnailSource" | "attachmentTrim" => {
            attachments::call(name, request)
        }
        _ => Err(OpError::Unknown),
    }
}
