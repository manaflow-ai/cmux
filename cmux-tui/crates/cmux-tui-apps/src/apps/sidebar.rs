//! App sections enter the sidebar once; the document owns their order after that.
//! Placement and its durable receipt share the document's SQLite transaction.

use cmux_layout_reducer::sidebar_doc::{Doc, Op, Region, Section, SectionKind, SectionPlace};
use rusqlite::{Connection, OptionalExtension, Transaction};
use serde_json::Value;
use sha2::{Digest, Sha256};

use super::catalog::Package;
use super::mirror::Source;
use super::supervisor::{ApiError, Supervisor};

pub const INITIALIZED: &str = "apps.sidebar.initialized";

impl Supervisor {
    /// Reconcile after startup, install/show and local reload, outside the app lock.
    pub fn reconcile_sidebar(&self) {
        let sections = {
            let inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            inner
                .catalog
                .packages
                .values()
                .filter(|package| {
                    package.source != Source::Default
                        && (package.source == Source::Local
                            || inner.mirror.sidebar_auto_place.contains(&package.id))
                        && inner.mirror.apps.get(&package.id).is_some_and(|record| {
                            record.installed && record.enabled && !record.hidden
                        })
                })
                .flat_map(sections)
                .collect::<Vec<_>>()
        };
        if !sections.is_empty()
            && let Err(error) = self.router.place_sidebar_sections(&sections, true)
        {
            eprintln!("cmux-tui: app sidebar placement: {}", error.message);
        }
    }

    /// Explicit agent placement can restore a section the person removed.
    pub fn place_sidebar(
        &self,
        contribution: &str,
        region: Option<Region>,
    ) -> Result<Value, ApiError> {
        if region
            .as_ref()
            .is_some_and(|region| !matches!(region, Region::Top | Region::Middle | Region::Bottom))
        {
            return Err(ApiError::new("bad-request", "region must be top, middle or bottom"));
        }
        let (app, _) = contribution
            .split_once('#')
            .ok_or_else(|| ApiError::new("bad-request", "expected <app>#<section>"))?;
        let mut section = {
            let inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if !inner
                .mirror
                .apps
                .get(app)
                .is_some_and(|record| record.installed && record.enabled && !record.hidden)
            {
                return Err(ApiError::new("apps.unavailable", "app must be installed and visible"));
            }
            inner.catalog.packages.get(app).into_iter().flat_map(sections).find(|section| {
                matches!(&section.kind, SectionKind::App { contribution: name } if name == contribution)
            }).ok_or_else(|| ApiError::new("apps.section.unknown", "no such sidebar section"))?
        };
        if let Some(region) = region {
            section.scroll =
                cmux_layout_reducer::sidebar_doc::Scroll::default_for(&section.kind, &region);
            section.region = region;
        }
        self.router.place_sidebar_sections(&[section], false)
    }
}

/// v2 identifies a section by its interface; v1 by its contribution id,
/// matching AppManifest's native scene provider.
pub fn sections(package: &Package) -> Vec<Section> {
    let manifest = &package.manifest;
    let entries: Vec<(&str, &Value)> =
        if let Some(entry) = manifest.pointer("/implements/cmux.section~11") {
            vec![("cmux.section/1", entry.get("options").unwrap_or(&Value::Null))]
        } else {
            manifest
                .pointer("/contributes/sidebarSections")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|entry| Some((entry.get("id")?.as_str()?, entry)))
                .collect()
        };
    // One section per contribution id, the first entry's: a repeated id
    // hashes to the same section id, and two adds of one id in a placement
    // would fail the document transaction for every app placed with it.
    let mut seen = std::collections::HashSet::new();
    let entries: Vec<(&str, &Value)> =
        entries.into_iter().filter(|(id, _)| seen.insert(*id)).collect();
    entries
        .into_iter()
        .map(|(id, options)| {
            let contribution = format!("{}#{id}", package.id);
            let digest = Sha256::digest(contribution.as_bytes());
            let id = super::hex_lower_prefixed("sec_app_", &digest);
            let region = options
                .get("defaultRegion")
                .cloned()
                .and_then(|value| serde_json::from_value(value).ok())
                .unwrap_or(Region::Middle);
            let mut section = Section::new(&id, SectionKind::App { contribution }, region);
            // The scene provider resolves the current localized manifest title.
            // A person can still rename the document section after placement.
            section.max_rows = options.get("maxRows").and_then(Value::as_i64);
            // `showsTitle: false`: the section draws no header (its own view names it).
            section.shows_title =
                options.get("showsTitle").and_then(Value::as_bool).unwrap_or(true);
            section
        })
        .collect()
}

pub fn receipt_key(section: &Section) -> Option<String> {
    let SectionKind::App { contribution } = &section.kind else { return None };
    Some(format!("apps.sidebar.placed:{contribution}"))
}

pub fn has_receipt(connection: &Connection, key: &str) -> anyhow::Result<bool> {
    Ok(connection
        .query_row("SELECT value FROM meta WHERE key = ?1", [key], |row| row.get::<_, String>(0))
        .optional()?
        .is_some())
}

pub fn write_receipt(transaction: &Transaction<'_>, key: &str) -> anyhow::Result<()> {
    transaction.execute(
        "INSERT INTO meta(key, value) VALUES(?1, '1') ON CONFLICT(key) DO NOTHING",
        [key],
    )?;
    Ok(())
}

pub fn placement_ops(
    transaction: &Transaction<'_>,
    doc: &Doc,
    sections: &[Section],
    automatic: bool,
) -> anyhow::Result<Vec<Op>> {
    let mut ops = Vec::new();
    for section in sections {
        let SectionKind::App { contribution } = &section.kind else { continue };
        let Some(key) = receipt_key(section) else { continue };
        if automatic && has_receipt(transaction, &key)? {
            continue;
        }
        let existing = doc.sections().iter().find(|section| {
            matches!(&section.kind, SectionKind::App { contribution: name } if name == contribution)
        });
        if let Some(existing) = existing {
            if !automatic && existing.region != section.region {
                ops.push(Op::SectionMove {
                    id: existing.id.clone(),
                    place: SectionPlace {
                        region: Some(section.region.clone()),
                        ..Default::default()
                    },
                });
            }
        } else {
            ops.push(Op::SectionAdd { section: section.clone(), place: SectionPlace::default() });
        }
        write_receipt(transaction, &key)?;
    }
    Ok(ops)
}

#[cfg(test)]
#[path = "sidebar_tests.rs"]
mod tests;
