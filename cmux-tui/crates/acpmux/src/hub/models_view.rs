//! Part of `Hub`; see `hub/mod.rs`. The `_acpmux/models` reply: every
//! configured harness with the models a picker offers for it.
//!
//! Per harness, in this order:
//! 1. the models its profile file declares (the user's own list wins);
//! 2. the curated catalog's models (`crate::catalog`), marked `curated`, for a
//!    catalog entry whose `modelSource` is `catalog`. For an ACP harness that
//!    already reported its models, only the curated ones it reported (the
//!    agent decides what it runs; the catalog adds names, order and
//!    metadata), plus the curated releases newer than the newest it reported of
//!    the same family (an older Codex still offers the new Sol), unless the
//!    entry `runsAnyModel` (Gemini CLI: its ACP menu is fixed per release,
//!    `--model` takes any Gemini API id), which gets every curated model, the
//!    ones newer than its whole menu leading `topModels`.
//!    Claude Code reports none, so its list comes from the catalog after the
//!    "default" choice;
//! 3. the models the harness reported that the catalog does not list, marked
//!    `curated: false` (for example an OpenCode user's own providers). A
//!    `probe` entry lists no models: every reported model is shown, with the
//!    catalog's metadata when `models` describes its id.
//!
//! Without a catalog entry the harness keeps today's lists.

use super::*;
use crate::catalog::{
    Catalog, CatalogHarness, CatalogService, HarnessModel, is_specialized_variant, release_line,
};
use crate::config::HarnessKind;
use crate::live_models::LiveModel;
use cmux_json::JsonSet as _;
use std::sync::PoisonError;

/// The curated catalog entry for a profile (by its name, else its family).
pub(super) fn curated_for(
    catalog: &CatalogService,
    name: &str,
    profile: &HarnessProfile,
) -> Option<CatalogHarness> {
    catalog.harness(name, &crate::config::derive_family(name, profile))
}

/// Every curated model id (and alias) of a profile, for model-id lookups.
pub(super) fn curated_ids(
    catalog: &CatalogService,
    name: &str,
    profile: &HarnessProfile,
) -> Vec<String> {
    curated_for(catalog, name, profile)
        .map(|h| {
            h.models
                .into_iter()
                .flat_map(|m| std::iter::once(m.id).chain(m.aliases.unwrap_or_default()))
                .collect()
        })
        .unwrap_or_default()
}

/// A model's catalog metadata (`models[ref]`) under its harness fields, marked `curated`.
fn curated_json(model: &HarnessModel, catalog: &Catalog) -> Value {
    let mut v =
        serde_json::to_value(model).unwrap_or_else(|_| json!({"id": model.id, "name": model.name}));
    let info = model.reference.as_deref().and_then(|r| catalog.models.get(r));
    if let (Some(out), Some(Ok(Value::Object(extra)))) =
        (v.as_object_mut(), info.map(serde_json::to_value))
    {
        for (k, x) in extra {
            if k != "name" && k != "family" {
                out.entry(k).or_insert(x);
            }
        }
    }
    v.set("curated", json!(true));
    v
}

/// A reported model, with the catalog's metadata when `models` describes its id. A name that is
/// only the id's slug reads by the catalog's name for that slug ([`slug_name`]).
fn reported_json((id, name): &(String, String), catalog: &Catalog) -> Value {
    let name = slug_name(id, name, catalog).unwrap_or(name.as_str());
    let mut v = json!({"id": id, "name": name, "curated": false});
    if let (Some(out), Some(Ok(Value::Object(extra)))) =
        (v.as_object_mut(), catalog.models.get(id).map(serde_json::to_value))
    {
        for (k, x) in extra {
            if k != "name" {
                out.entry(k).or_insert(x);
            }
        }
    }
    v
}

/// The catalog's name for a model an agent names by its bare slug: Cursor reports
/// `claude-opus-5-5[context=300k,effort=medium,fast=false]` named "claude-opus-5-5"
/// (cursor-agent 2026.12.10). Only when the name is the id less a `[...]` variant, and some
/// `<provider>/<slug>` in the catalog's models names it; a first-party key (one `/`) wins.
fn slug_name<'a>(id: &str, name: &str, catalog: &'a Catalog) -> Option<&'a str> {
    let slug = id.split_once('[').map_or(id, |(base, _)| base);
    if name != slug || slug.is_empty() || name.contains(char::is_whitespace) {
        return None;
    }
    let mut found = catalog
        .models
        .iter()
        .filter(|(key, _)| key.rsplit_once('/').is_some_and(|(_, last)| last == slug));
    let first = found.clone().find(|(key, _)| key.matches('/').count() == 1);
    first.or_else(|| found.next()).map(|(_, info)| info.name.as_str()).filter(|n| !n.is_empty())
}

/// The reasoning levels the agent's model list names on each row that declares
/// none: a profile's or the catalog's own `efforts` win.
fn add_variant_efforts(
    models: &mut [Value],
    levels: &std::collections::HashMap<String, Vec<String>>,
) {
    for model in models {
        let Some(found) = model["id"].as_str().and_then(|id| levels.get(id)) else { continue };
        if model.get("efforts").is_none() {
            model.set("efforts", json!(found));
        }
    }
}

/// Adds `entry` unless its id is listed; a listed declared model gets the curated fields it lacks.
fn push_or_fill(models: &mut Vec<Value>, entry: Value) {
    let Some(existing) = models.iter_mut().find(|m| m["id"] == entry["id"]) else {
        models.push(entry);
        return;
    };
    if let (Some(out), Value::Object(extra)) = (existing.as_object_mut(), entry) {
        for (k, x) in extra {
            out.entry(k).or_insert(x);
        }
    }
}

/// Whether `reported` lists `model`, by its id, one of its aliases, or a row labelled with its id
/// ([`labelled`]).
fn lists(reported: &[(String, String)], model: &HarnessModel) -> bool {
    lists_by_id(reported, model) || labelled(reported, model).is_some()
}

fn lists_by_id(reported: &[(String, String)], model: &HarnessModel) -> bool {
    reported.iter().any(|(id, _)| {
        *id == model.id || model.aliases.as_ref().is_some_and(|aliases| aliases.contains(id))
    })
}

/// The id of the menu row that names `model` by its label alone: a CLI that runs a variant of a
/// catalog model labels the row with that model's id (Gemini CLI 0.72 lists
/// `gemini-3.1-pro-preview-customtools` as "gemini-3.1-pro-preview"). The row is that model,
/// under the CLI's own id; None when the menu lists the model by id or alias (#74405).
fn labelled<'a>(reported: &'a [(String, String)], model: &HarnessModel) -> Option<&'a str> {
    if lists_by_id(reported, model) {
        return None;
    }
    reported
        .iter()
        .find(|(id, name)| *name == model.id && *id != model.id)
        .map(|(id, _)| id.as_str())
}

/// The catalog row of `model` for a harness: under the menu row's id when the menu names it by
/// label ([`labelled`]), so picking it runs what the CLI runs, with the catalog id an alias (a
/// saved `gemini-3.1-pro-preview` still finds the row).
fn curated_row(model: &HarnessModel, catalog: &Catalog, reported: &[(String, String)]) -> Value {
    let mut row = curated_json(model, catalog);
    if let Some(id) = labelled(reported, model) {
        let mut aliases = model.aliases.clone().unwrap_or_default();
        aliases.push(model.id.clone());
        row.set("id", json!(id));
        row.set("aliases", json!(aliases));
    }
    row
}

/// Steps 2 and 3 of the module doc for one harness. `live`: `reported` is the
/// harness CLI's own list (`hub/live_models.rs`), which stands in for Claude
/// Code's static list and, like an ACP harness's report, picks the curated
/// models it names.
fn offered(
    kind: &HarnessKind,
    curated: Option<&CatalogHarness>,
    catalog: &Catalog,
    reported: &[(String, String)],
    live: bool,
) -> Vec<Value> {
    let claude = *kind == HarnessKind::ClaudeStdio;
    let mut out: Vec<Value> = Vec::new();
    // Claude Code's own "default" choice comes first whatever the list.
    if claude && let Some((id, name)) = crate::claude_stdio::models().first() {
        out.push(json!({"id": id, "name": name}));
    }
    let Some(curated) = curated.filter(|c| c.model_source == "catalog" && !c.models.is_empty())
    else {
        if claude && !live {
            return crate::claude_stdio::models()
                .iter()
                .map(|(v, n)| json!({"id": v, "name": n}))
                .collect();
        }
        out.extend(reported.iter().map(|r| reported_json(r, catalog)));
        return out;
    };
    // A harness that runs any model id gets every catalog model, not only the ones it names.
    // Claude Code is one (`--model`, `/model` take any release id): its live list names only the
    // current releases, which lead `topModels`; the older catalog releases follow as legacy (Aziz,
    // 2026-12-19: "is it possible to also show older models", as Claude Code's own picker says).
    let picks = (*kind == HarnessKind::Acp || live)
        && !reported.is_empty()
        && curated.runs_any_model != Some(true)
        && !claude;
    // A newer release of a family it already runs shows even when this CLI predates it.
    let newer = if picks { newer_than_menu(curated, catalog, reported) } else { Vec::new() };
    for model in &curated.models {
        if picks {
            if lists(reported, model) || newer.contains(&model.id) {
                out.push(curated_row(model, catalog, reported));
            }
        } else if !is_specialized_variant(model, curated, catalog) {
            out.push(curated_row(model, catalog, reported));
        }
    }
    // Claude Code's adapter reports its static aliases, which the curated list covers.
    if claude && !live {
        return out;
    }
    for entry in reported {
        if !curated.models.iter().any(|m| lists(std::slice::from_ref(entry), m)) {
            out.push(reported_json(entry, catalog));
        }
    }
    out
}

/// Drops the models the catalog disabled from a harness's list: one never shows, even when the
/// harness reports it itself or the user's config names it.
fn drop_disabled(models: &mut Vec<Value>, disabled: &[String]) {
    models.retain(|m| m["id"].as_str().is_none_or(|id| !disabled.iter().any(|d| d == id)));
}

/// The catalog models a harness's menu predates, in catalog order: they lead its picker menu,
/// so a model shows the day the catalog or the feed lists it, without a CLI update (Leo,
/// 2026-11-20: "enable seeing new models even when ppl dont upgradetheir stuff").
///
/// - A harness that runs any model id (`runsAnyModel`: Gemini CLI, whose ACP menu is fixed in
///   each release): every catalog model released after every model its menu names.
/// - Any other harness (Codex, whose `model/list` is what this account runs): a catalog model
///   released after the newest one its menu names of the same family (`models[ref].family`,
///   gpt-sol) and release line ([`release_line`]): an older Codex that lists GPT-6.1 Sol gets
///   GPT-6.2 Sol, and a family the account runs none of (an API-only release) or a later-dated
///   variant of a listed release (GPT-6.1 Sol Healthcare) stays out. Codex takes any id
///   (`session/set_model`).
///
/// Empty when no menu model has a known release date (and family, for the second).
fn newer_than_menu(
    curated: &CatalogHarness,
    catalog: &Catalog,
    reported: &[(String, String)],
) -> Vec<String> {
    let info =
        |model: &HarnessModel| model.reference.as_deref().and_then(|r| catalog.models.get(r));
    let released = |model: &HarnessModel| info(model).and_then(|i| i.release_date.clone());
    let family = |model: &HarnessModel| info(model).and_then(|i| i.family.clone());
    let listed = || curated.models.iter().filter(|m| lists(reported, m));
    // A deprecated model never leads a menu: Gemini 4 Argon led Gemini CLI's ahead of its own
    // choices (#74405). It still shows in the full list, under Legacy.
    let current = |m: &&HarnessModel| m.status.as_deref() != Some("deprecated");
    if curated.runs_any_model == Some(true) {
        let Some(newest) = listed().filter_map(released).max() else { return Vec::new() };
        return curated
            .models
            .iter()
            .filter(current)
            .filter(|m| !lists(reported, m) && released(m).is_some_and(|date| date > newest))
            .map(|m| m.id.clone())
            .collect();
    }
    let mut newest = std::collections::BTreeMap::<(String, String), String>::new();
    for model in listed() {
        if let (Some(family), Some(date)) = (family(model), released(model)) {
            let slot = newest.entry((family, release_line(&model.id))).or_default();
            if date > *slot {
                *slot = date;
            }
        }
    }
    curated
        .models
        .iter()
        .filter(current)
        .filter(|m| !lists(reported, m))
        .filter(|m| {
            let (Some(family), Some(date)) = (family(m), released(m)) else { return false };
            newest.get(&(family, release_line(&m.id))).is_some_and(|newest| date > *newest)
        })
        .map(|m| m.id.clone())
        .collect()
}

/// Preserve the harness's own picker order independently of the catalog's metadata order.
/// An alias maps to the release row in `models`; repeated ids never add a second menu row.
fn picker_models(reported: &[(String, String)], models: &[Value]) -> Vec<String> {
    let mut top = Vec::new();
    for (id, _) in reported {
        if id == "default" {
            continue;
        }
        let model = models.iter().find(|model| {
            model["id"] == id.as_str()
                || model["aliases"]
                    .as_array()
                    .is_some_and(|aliases| aliases.iter().any(|alias| alias == id.as_str()))
        });
        if let Some(id) = model.and_then(|model| model["id"].as_str())
            && !top.iter().any(|known| known == id)
        {
            top.push(id.to_owned());
        }
    }
    top
}

/// The harness's current models: its report without the ones its live catalog moves to
/// another model (Codex's `upgrade`: gpt-5.6-terra and gpt-5.5 name gpt-6-sol). Pickers list
/// those under Legacy (`topModels` leaves them out), so current and legacy follow the CLI's
/// own catalog rather than its order (#38044).
fn current(reported: &[(String, String)], live: Option<&[LiveModel]>) -> Vec<(String, String)> {
    let upgraded =
        |id: &str| live.is_some_and(|live| live.iter().any(|m| m.id == id && m.upgrade.is_some()));
    reported.iter().filter(|(id, _)| !upgraded(id)).cloned().collect()
}

// A client reading local provider settings cannot distinguish a missing
// model from one deliberately hidden by this daemon. Never publish the
// disabled IDs or backend errors. When any exclusions apply, only the
// daemon's own list is authoritative.
fn allows_profile_models(
    name: &str,
    disabled: &[String],
    refused: &std::collections::HashMap<(String, String), String>,
) -> bool {
    name == "opencode" && disabled.is_empty() && !refused.keys().any(|(harness, _)| harness == name)
}

/// The harness-level catalog fields a picker shows.
fn harness_catalog_json(curated: &CatalogHarness) -> Value {
    let mut v = json!({"id": curated.id, "name": curated.name, "brand": curated.brand, "families": curated.families, "modelSource": curated.model_source});
    for (key, value) in [("docsUrl", &curated.docs_url), ("defaultModel", &curated.default_model)] {
        if let Some(value) = value {
            v[key] = json!(value);
        }
    }
    v
}

impl Hub {
    /// Every configured harness with the models known for it, and the catalog in use.
    pub async fn models_catalog(&self) -> Value {
        #[cfg(unix)]
        self.retry_chief_model().await;
        // Someone reads the lists: kept lists' deferred probes may start (`wait_kept_list_probe`).
        self.open_kept_list_probes();
        let cfg = self.config.read().await;
        let refused = self.refused_models.lock().unwrap_or_else(PoisonError::into_inner).clone();
        // The base's store: a failed probe bars update-only Codex models whether or not it is
        // being retried (only the picker's status reads the retry overlay).
        let probe_errors = self.probe_failures_raw();
        let catalog = self.catalog.current();
        let health = self.health.rows();
        let mut out = Vec::new();
        for (name, profile) in &cfg.harnesses {
            // A terminal harness has no models and no ACP session.
            if profile.kind == HarnessKind::Terminal {
                continue;
            }
            let mut models: Vec<Value> = profile
                .models
                .iter()
                .map(|m| declared_model_json(m, cfg.profile_meta.get(name)))
                .collect();
            let curated = curated_for(&self.catalog, name, profile);
            let live = self.live_models_for(name).filter(|l| !l.is_empty());
            let acp = self.model_lists.acp_list(name);
            let live_reported;
            let reported = match &live {
                Some(live) => {
                    live_reported =
                        live.iter().map(|m| (m.id.clone(), m.name.clone())).collect::<Vec<_>>();
                    live_reported.as_slice()
                }
                None => acp.as_ref().map(|list| list.models.as_slice()).unwrap_or_default(),
            };
            for entry in
                offered(&profile.kind, curated.as_ref(), &catalog, reported, live.is_some())
            {
                push_or_fill(&mut models, entry);
            }
            if let Some(live) = &live {
                crate::live_models::overlay(&mut models, live);
            }
            // A live model (including an explicit profile declaration) always wins over
            // a release note. A newer bundle alone cannot prove account access.
            let mut added = Vec::new();
            if let Some(live) = &live
                && !probe_errors.contains_key(name)
                && profile.models.is_empty()
                && crate::codex_app_server::is_profile_launch(&profile.argv)
                && let Some(row) = health.iter().find(|r| r.id == *name && r.outdated)
                && let (Some(new), Some(version)) = (&row.new_codex_models, &row.latest)
            {
                let reason = format!(
                    "Included in Codex {version}. Update Codex to check availability for this account."
                );
                for (id, display) in new {
                    let existing = models.iter_mut().find(|m| {
                        m["id"].as_str() == Some(id)
                            || m["aliases"]
                                .as_array()
                                .is_some_and(|a| a.iter().any(|v| v.as_str() == Some(id)))
                    });
                    let live_has = live.iter().any(|m| {
                        m.id == *id
                            || existing.as_deref().is_some_and(|e| {
                                e["id"].as_str() == Some(m.id.as_str())
                                    || e["aliases"].as_array().is_some_and(|a| {
                                        a.iter().any(|v| v.as_str() == Some(m.id.as_str()))
                                    })
                            })
                    });
                    if live_has {
                        continue;
                    }
                    if let Some(existing) = existing {
                        existing.set("codexUpdateVersion", json!(version));
                        existing.set("unavailable", json!(reason));
                    } else {
                        models.push(json!({
                            "id": id,
                            "name": display,
                            "curated": false,
                            "codexUpdateVersion": version,
                            "unavailable": reason,
                        }));
                        added.push(id.clone());
                    }
                }
            }
            if let Some(acp) = &acp {
                add_variant_efforts(&mut models, &acp.efforts);
                super::meta_fast::add_fast(&mut models, &acp.fast);
            }
            if super::muse_effort::native(&profile.argv) {
                super::muse_effort::catalog(&mut models);
            }
            let disabled: &[String] = curated.as_ref().map_or(&[], |c| &c.disabled);
            drop_disabled(&mut models, disabled);
            if models.is_empty() {
                models.push(json!({"id": "default", "name": "default (agent's choice)"}));
            }
            super::model_availability::mark_unavailable(&mut models, name, &refused);
            let top =
                if live.is_some() || (profile.kind == HarnessKind::Acp && !reported.is_empty()) {
                    let menu = picker_models(&current(reported, live.as_deref()), &models);
                    let mut top: Vec<String> = curated
                        .as_ref()
                        .map(|c| newer_than_menu(c, &catalog, reported))
                        .unwrap_or_default();
                    top.retain(|id| !menu.contains(id));
                    top.extend(added);
                    top.extend(menu);
                    top.retain(|id| !disabled.contains(id));
                    Some(top)
                } else {
                    None
                };
            let mut entry = json!({"harness": name, "kind": profile.kind, "isDefault": cfg.default_harness.as_deref() == Some(name), "models": models});
            if let Some(top) = top {
                if !top.is_empty() && allows_profile_models(name, disabled, &refused) {
                    entry.set("allowProfileModels", json!(true));
                }
                entry.set("topModels", json!(top));
            }
            let (probe_error, confirmed, checking) = self.probe_view(name);
            if let Some(reason) = probe_error {
                // A sign-in the agent's login clears: the picker offers that login.
                if crate::recovery::probe_wants_sign_in(&reason) {
                    entry.set("probeSignIn", json!(true));
                }
                entry.set("probeError", json!(reason));
                if confirmed {
                    // A chat start was refused (sign-in): it stands until an answer, never checking.
                    entry.set("probeErrorConfirmed", json!(true));
                }
            } else if checking {
                // A failed probe is being retried (`probe_retry.rs`): unknown, not unavailable.
                entry.set("probeChecking", json!(true));
            }
            if let Some(curated) = &curated {
                entry.set("catalog", harness_catalog_json(curated));
            }
            out.push(entry);
        }
        json!({"harnesses": out, "catalog": self.catalog.summary()})
    }

    /// The catalog's harness list for `_acpmux/harnesses`, each marked with the configured profiles that use it.
    pub(super) fn catalog_harnesses(&self, cfg: &crate::config::Config) -> Value {
        let catalog = self.catalog.current();
        let list: Vec<Value> = catalog
            .harnesses
            .iter()
            .map(|h| {
                let profiles: Vec<&String> = cfg
                    .harnesses
                    .iter()
                    .filter(|(name, p)| {
                        curated_for(&self.catalog, name, p).is_some_and(|c| c.id == h.id)
                    })
                    .map(|(name, _)| name)
                    .collect();
                let mut v = harness_catalog_json(h);
                v.set("profiles", json!(profiles));
                v
            })
            .collect();
        let mut summary = self.catalog.summary();
        summary.set("harnesses", json!(list));
        summary
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "models_view_picker_models_tests.rs"]
mod picker_models_tests;
