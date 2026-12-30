//! Rules the schema cannot express.

use crate::capabilities::scope_info;
use crate::interfaces::{KNOWN_HOST_CAPABILITIES, KNOWN_INTERFACES, option_errors};
use crate::issue::{Issue, escape};
use crate::scopes::ScopeClass;
use serde_json::Value;

/// Publishers reserved for first-party apps.
const FIRST_PARTY: &[&str] = &["cmux", "manaflow-ai"];

/// Whether `publisher` is reserved for first-party apps.
pub(crate) fn is_first_party(publisher: &str) -> bool {
    FIRST_PARTY.contains(&publisher)
}

pub(crate) fn check(m: &Value) -> Vec<Issue> {
    let mut out = crate::cli::check_manifest(m);
    let id = m["id"].as_str().unwrap_or_default();
    let publisher = id.split('/').next().unwrap_or_default();
    let first_party = is_first_party(publisher);
    let repository = m["repository"].as_str();

    match (publisher, repository) {
        ("local", _) => {}
        (_, None) => out.push(Issue::error(
            "/repository",
            "repository.required",
            "store apps need a GitHub repository",
        )),
        (_, Some(repo)) if first_party => {
            if !repo.starts_with("https://github.com/manaflow-ai/") {
                out.push(Issue::error(
                    "/id",
                    "publisher.reserved",
                    format!("publisher {publisher} is reserved for first-party apps"),
                ));
            }
        }
        (_, Some(repo)) => {
            let owner = repo.split('/').nth(3).unwrap_or_default();
            if !owner.eq_ignore_ascii_case(publisher) {
                out.push(Issue::error(
                    "/id",
                    "publisher.mismatch",
                    format!(
                        "publisher {publisher} must equal the repository owner {}",
                        owner.to_ascii_lowercase()
                    ),
                ));
            }
        }
    }

    // A setting-backed entry's switch writes the person's cmux settings: only an app that ships
    // with cmux may name one.
    if m.get("setting").is_some() && !first_party {
        out.push(Issue::error(
            "/setting",
            "setting.firstPartyOnly",
            "only first-party apps may drive a cmux setting",
        ));
    }

    if let Some(implements) = m["implements"].as_object() {
        for (name, imp) in implements {
            let at = || format!("/implements/{}", escape(name));
            if !KNOWN_INTERFACES.contains(&name.as_str()) {
                out.push(Issue::error(
                    at(),
                    "interface.unknown",
                    format!("{name} is not an interface of this cmux version"),
                ));
            }
            if imp.get("native").is_some() && !first_party {
                out.push(Issue::error(
                    format!("{}/native", at()),
                    "tier.native",
                    "native renderers are allowed only for first-party apps",
                ));
            }
            if imp.get("export").is_some() && m.pointer("/runtime/main").is_none() {
                out.push(Issue::error(
                    format!("{}/export", at()),
                    "runtime.main.required",
                    "an export implementation needs runtime.main",
                ));
            }
            if let Some(options) = imp.get("options") {
                let errors = option_errors(name, options);
                if !errors.is_empty() {
                    let base = at();
                    for (path, message) in errors {
                        out.push(Issue::error(
                            format!("{base}/options{path}"),
                            "interface.options",
                            message,
                        ));
                    }
                }
            }
            if name == "cmux.widget/1" {
                widget_rules(&at(), imp, &mut out);
            }
            if let Some(options) = imp.get("options").and_then(Value::as_object) {
                for (list, key) in [
                    ("commands", "name"),
                    ("items", "id"),
                    ("buttons", "action"),
                    ("actions", "id"),
                    ("chips", "id"),
                ] {
                    let Some(entries) = options.get(list).and_then(Value::as_array) else {
                        continue;
                    };
                    let mut seen = std::collections::HashSet::with_capacity(entries.len());
                    for (i, entry) in entries.iter().enumerate() {
                        let Some(entry_name) = entry.get(key).and_then(Value::as_str) else {
                            continue;
                        };
                        if !seen.insert(entry_name) {
                            out.push(Issue::error(
                                format!("{}/options/{list}/{i}/{key}", at()),
                                "interface.options.duplicate",
                                format!("{entry_name} is listed twice"),
                            ));
                        }
                    }
                }
            }
            if imp.get("server").is_some() && m.get("server").is_none() {
                out.push(Issue::error(
                    format!("{}/server", at()),
                    "implements.serverMissing",
                    "a server implementation needs the top-level server block",
                ));
            }
            if imp.get("web").is_some() && m.pointer("/runtime/web").is_none() {
                out.push(Issue::error(
                    format!("{}/web", at()),
                    "runtime.web.required",
                    "a web implementation needs runtime.web",
                ));
            }
        }
    }
    for (i, name) in m
        .pointer("/consumes/interfaces")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .enumerate()
    {
        let name = name.as_str().unwrap_or_default();
        if !KNOWN_INTERFACES.contains(&name) {
            out.push(Issue::error(
                format!("/consumes/interfaces/{i}"),
                "interface.unknown",
                format!("{name} is not an interface of this cmux version"),
            ));
        }
    }
    for (i, name) in m
        .pointer("/requires/hostCapabilities")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .enumerate()
    {
        let name = name.as_str().unwrap_or_default();
        if !KNOWN_HOST_CAPABILITIES.contains(&name) {
            out.push(Issue::error(
                format!("/requires/hostCapabilities/{i}"),
                "hostCapability.unknown",
                format!("{name} is not a host capability of this cmux version"),
            ));
        }
    }
    let implements_obj = m["implements"].as_object();
    for (i, entry) in m["openWith"].as_array().into_iter().flatten().enumerate() {
        let interface = entry["interface"].as_str().unwrap_or_default();
        if !implements_obj.is_some_and(|o| o.contains_key(interface)) {
            out.push(Issue::error(
                format!("/openWith/{i}/interface"),
                "openWith.notImplemented",
                format!("the app does not implement {interface}"),
            ));
        }
    }
    check_scopes(m, first_party, &mut out);
    crate::presentation::check(m, first_party, &mut out);
    crate::deploy::check(m, first_party, &mut out);
    crate::toolbar::check(m, &mut out);
    crate::menus::check(m, &mut out);
    crate::keybindings::check(m, &mut out);
    crate::web_pane::check(m, &mut out);
    if !m["icon"].is_string() {
        out.push(Issue::warning(
            "/icon",
            "icon.noImage",
            "give the app an image icon: symbol icons render only on Mac hosts; other clients show a generic glyph",
        ));
    }
    if m.pointer("/server/kind").and_then(Value::as_str) == Some("native") {
        // First-party servers ship inside cmux (binaries); every other native
        // server is a signed download (artifacts) that needs a Verified review.
        if first_party && m.pointer("/server/artifacts").is_some() {
            out.push(Issue::error(
                "/server/artifacts",
                "tier.native",
                "first-party native servers ship with cmux: use binaries",
            ));
        }
        if !first_party && m.pointer("/server/binaries").is_some() {
            out.push(Issue::error(
                "/server/binaries",
                "tier.native",
                "only first-party servers ship with cmux: give signed artifacts",
            ));
        }
        if !first_party {
            out.push(Issue::warning(
                "/server/kind",
                "tier.nativeReview",
                "a native server runs only for Verified apps; unverified apps use kind js or external",
            ));
        }
    }
    if let Some(variants) = m["variants"].as_array() {
        for (i, v) in variants.iter().enumerate() {
            let default = v["default"].as_str().unwrap_or_default();
            let has_default = v["values"]
                .as_array()
                .is_some_and(|vals| vals.iter().filter_map(Value::as_str).any(|s| s == default));
            if !has_default {
                out.push(Issue::error(
                    format!("/variants/{i}/default"),
                    "variant.default",
                    "default must be one of values",
                ));
            }
        }
    }
    out
}

/// `cmux.widget/1`'s rules across its options: `defaultSize` is one of `sizes`, and a widget
/// offered in the sidebar (which takes small and medium at its width) draws one of those.
fn widget_rules(at: &str, imp: &Value, out: &mut Vec<Issue>) {
    let sizes: Vec<&str> = imp
        .pointer("/options/sizes")
        .and_then(Value::as_array)
        .map(|list| list.iter().filter_map(Value::as_str).collect())
        .unwrap_or_else(|| vec!["small"]);
    if let Some(default) = imp.pointer("/options/defaultSize").and_then(Value::as_str)
        && !sizes.contains(&default)
    {
        out.push(Issue::error(
            format!("{at}/options/defaultSize"),
            "interface.options",
            format!("defaultSize {default} is not one of sizes {sizes:?}"),
        ));
    }
    // Places left out mean both: a large-only widget then shows on New Tab only (`widgets.rs`).
    let sidebar_named = imp
        .pointer("/options/places")
        .and_then(Value::as_array)
        .is_some_and(|places| places.iter().any(|p| p == "sidebar"));
    if sidebar_named && !sizes.iter().any(|s| *s == "small" || *s == "medium") {
        out.push(Issue::error(
            format!("{at}/options/places"),
            "interface.options",
            "the sidebar takes small and medium widgets: add one of them to sizes, or leave the sidebar out of places",
        ));
    }
}

/// Scope classes: server-only scopes belong in `server.scopes`; restricted
/// scopes need first party or a Verified review; `process:spawn` needs a
/// native (first-party) server.
fn check_scopes(m: &Value, first_party: bool, out: &mut Vec<Issue>) {
    let native_server = m.pointer("/server/kind").and_then(Value::as_str) == Some("native");
    for (field, server) in
        [("/scopes", false), ("/optionalScopes", false), ("/server/scopes", true)]
    {
        for scope in m.pointer(field).and_then(Value::as_object).into_iter().flat_map(|o| o.keys())
        {
            let at = || format!("{field}/{}", escape(scope));
            let Some(info) = scope_info(scope) else {
                out.push(Issue::error(
                    at(),
                    "scope.unclassified",
                    format!("{scope} has no risk class"),
                ));
                continue;
            };
            if info.server_only && !server {
                out.push(Issue::error(
                    at(),
                    "scope.serverOnly",
                    format!("{scope} is a server scope; declare it in server.scopes"),
                ));
            }
            if scope.starts_with("process:spawn:") && !native_server {
                out.push(Issue::error(
                    at(),
                    "scope.processSpawn",
                    "process:spawn needs a native server that ships with cmux",
                ));
            }
            if info.class == ScopeClass::Elevated && field == "/scopes" {
                out.push(Issue::error(
                    at(),
                    "scope.elevatedOptional",
                    format!("{scope} is never granted at install: declare it in optionalScopes"),
                ));
            }
            if info.class == ScopeClass::Restricted && !first_party {
                out.push(Issue::warning(
                    at(),
                    "scope.restricted",
                    format!("{scope} is restricted: only first-party apps and Verified apps reviewed for it hold it"),
                ));
            }
        }
    }
}
