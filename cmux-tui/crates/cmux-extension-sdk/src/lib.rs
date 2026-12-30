//! Build cmux extensions from Rust.
//!
//! An extension is a folder with a manifest (`cmux-app.json`) and a script cmux runs in its
//! sandbox (written with the TypeScript package `cmux-extension-sdk`, next to this crate). This
//! crate is the Rust side of the same SDK, built from the same tables the runtime and the
//! TypeScript package read (`build.rs`):
//!
//! - the versions ([`API_VERSION`], [`RUNTIME_VERSION`]), the event streams ([`EVENTS`]) and the
//!   live sources ([`SIGNALS`]) an extension can use, with the scope each needs;
//! - [`Manifest`], a typed builder for `cmux-app.json` that asks for the right scopes when you
//!   say which events you listen to;
//! - [`validate`] and [`check_package`], the validator cmux itself runs before it loads an
//!   extension, so a tool or a test can refuse what cmux would refuse.

/// The table `build.rs` writes from the runtime's sources: nothing generated is committed.
mod api {
    use crate::{Event, Signal};
    include!(concat!(env!("OUT_DIR"), "/api.rs"));
}

mod manifest;

pub use api::{API_VERSION, EVENTS, RUNTIME_VERSION, SIGNALS};
pub use manifest::{Manifest, ReasoningMenu, Region};

/// Everything a person or an agent can customize, as Rust tables written at build time from
/// the one source `cmux customize schema` prints (`cmux_customize::schema`): every setting
/// ([`customize::SETTINGS`], one constant per key in [`customize::keys`], so a key that does
/// not exist does not compile), what a theme file holds and the theme tokens, the view slots
/// and the extension points. [`customize::TYPESCRIPT`] is the TypeScript package's
/// `cmux-extension-sdk/customize`, written from the same schema.
pub mod customize {
    include!(concat!(env!("OUT_DIR"), "/customize.rs"));

    /// The TypeScript types of the same schema (`typescript/src/generated/customize.ts`).
    pub const TYPESCRIPT: &str = include_str!(concat!(env!("OUT_DIR"), "/customize.ts"));
}

pub use cmux_app_manifest::{Issue, PackageReport, Severity, is_valid};

/// The scene motion contract (`cmux.motion/1`): the typed `animation`, `loop`, `transition` and
/// `contentTransition` vocabulary, its clamps, and the normalizer the app host runs on every scene
/// batch, so a tool can check a motion value exactly as cmux will.
pub use cmux_app_host::motion;

/// A look's `motion` block (theme file `motion`): named `{duration, bounce}` spring presets and
/// design-token spring and fade overrides, clamped to `cmux.motion/1`.
pub use cmux_app_host::motion_profile;

use serde_json::Value;
use std::path::Path;

/// This crate's version; the TypeScript package carries the same one.
pub const SDK_VERSION: &str = env!("CARGO_PKG_VERSION");

/// An event stream. A `.changed` stream is an invalidation with no payload: the app reads `reads`
/// again when it fires. A stream with a body (`terminal.input`) carries it and names its own `scope`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Event {
    pub name: &'static str,
    pub docs: &'static str,
    /// The read op it invalidates; the daemon sends the event only to an app that may call it.
    pub reads: &'static str,
    /// The scope the manifest must ask for to hear it.
    pub scope: &'static str,
}

/// A live source `cmux.watch(name)` reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Signal {
    pub name: &'static str,
    pub docs: &'static str,
    /// Holding any one of these lets an app read it.
    pub scopes: &'static [&'static str],
    /// The events that push a re-read; empty when the runtime polls behind it.
    pub push: &'static [&'static str],
}

/// The event stream named `name`, if cmux sends it.
#[inline]
pub fn event(name: &str) -> Option<&'static Event> {
    api::find_event(name)
}

/// The live source named `name`, if there is one.
#[inline]
pub fn signal(name: &str) -> Option<&'static Signal> {
    api::find_signal(name)
}

/// What cmux's validator says about a manifest.
pub fn validate(manifest: &Value) -> Vec<Issue> {
    cmux_app_manifest::validate_manifest(manifest)
}

/// Validates an extension folder the way cmux does before it loads it: `cmux-app.json`, and the
/// files and catalog it names.
pub fn check_package(dir: &Path) -> PackageReport {
    cmux_app_manifest::validate_package(dir)
}
