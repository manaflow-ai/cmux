//! cmux NEXT's action catalog, the source of truth for every action descriptor.
//!
//! Each action is declared once here (`catalog/<group>.rs`): its id, title, CLI name, default
//! shortcut and chord, arguments, targets, the surfaces that offer it (palette, CLI, right-click
//! menus, MCP) with a reason for each that does not, its menu bar menu and its run flags. The
//! titles of actions, arguments, values and menus are translated in [`strings`], in every
//! language the app ships. The default key bindings beyond an action's own shortcut are in
//! [`bindings`], the palette's tables in [`palette`].
//!
//! The macOS app reads the catalog at launch through the C ABI in [`ffi`]
//! (`cmux_action_catalog_json`), as JSON in its language ([`json::catalog`]). The Swift handlers
//! bind to these ids; they are not here.

// `json!` objects with every descriptor field nest deeper than the default limit.
#![recursion_limit = "512"]

pub mod bindings;
pub mod catalog;
pub mod context_menus;
pub mod copy_links;
pub mod customize_elements;
pub mod deep_link;
pub mod ffi;
pub mod hand_built_menus;
pub mod json;
pub mod key_tiers;
pub mod model;
pub mod palette;
pub mod request;
pub mod status_menus;
pub mod strings;
pub mod tables;
pub mod text;
pub mod when_clause;

use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;

pub use model::*;
pub use strings::LOCALES;

/// Every action, in catalog order.
pub fn actions() -> impl Iterator<Item = &'static Action> {
    catalog::GROUPS.iter().flat_map(|group| group.iter())
}

fn index() -> &'static HashMap<&'static str, &'static Action> {
    static INDEX: OnceLock<HashMap<&'static str, &'static Action>> = OnceLock::new();
    INDEX.get_or_init(|| {
        let mut map = HashMap::new();
        for action in actions() {
            map.entry(action.id).or_insert(action);
        }
        map
    })
}

/// The action with `id`, following a legacy alias (`app.quit` -> `quit`).
pub fn find(id: &str) -> Option<&'static Action> {
    let index = index();
    index
        .get(id)
        .copied()
        .or_else(|| legacy_alias(id).and_then(|canonical| index.get(canonical).copied()))
}

struct LookupTables {
    legacy_aliases: HashMap<&'static str, &'static str>,
    categories: HashMap<&'static str, &'static Category>,
    family_by_member: HashMap<&'static str, &'static PaletteFamily>,
    daily: HashSet<&'static str>,
    niche: HashSet<&'static str>,
    duplicates: HashMap<&'static str, &'static str>,
    suggestion_rank: HashMap<&'static str, usize>,
    default_aliases: HashMap<&'static str, Vec<&'static Binding>>,
}

fn lookups() -> &'static LookupTables {
    static LOOKUPS: OnceLock<LookupTables> = OnceLock::new();
    LOOKUPS.get_or_init(|| {
        let mut legacy_aliases = HashMap::with_capacity(tables::LEGACY_ALIASES.len());
        for &(old, new) in tables::LEGACY_ALIASES {
            legacy_aliases.entry(old).or_insert(new);
        }
        let mut categories = HashMap::with_capacity(tables::CATEGORIES.len());
        for category in tables::CATEGORIES {
            categories.entry(category.id).or_insert(category);
        }
        let mut family_by_member = HashMap::new();
        for family in palette::FAMILIES {
            for &member in family.members {
                family_by_member.entry(member).or_insert(family);
            }
        }
        let daily: HashSet<&'static str> = palette::DAILY.iter().copied().collect();
        let niche: HashSet<&'static str> = palette::NICHE.iter().copied().collect();
        let mut duplicates = HashMap::with_capacity(palette::DUPLICATES.len());
        for &(dup, canonical) in palette::DUPLICATES {
            duplicates.entry(dup).or_insert(canonical);
        }
        let mut suggestion_rank = HashMap::with_capacity(palette::SUGGESTIONS.len());
        for (rank, &id) in palette::SUGGESTIONS.iter().enumerate() {
            suggestion_rank.entry(id).or_insert(rank);
        }
        let mut default_aliases: HashMap<&'static str, Vec<&'static Binding>> = HashMap::new();
        for binding in bindings::alias_entries() {
            let entry = default_aliases.entry(binding.command).or_default();
            if !entry.iter().any(|existing| existing.keys == binding.keys) {
                entry.push(binding);
            }
        }
        LookupTables {
            legacy_aliases,
            categories,
            family_by_member,
            daily,
            niche,
            duplicates,
            suggestion_rank,
            default_aliases,
        }
    })
}

/// The catalog id an old id stands for, if `id` is one.
pub fn legacy_alias(id: &str) -> Option<&'static str> {
    lookups().legacy_aliases.get(id).copied()
}

/// The category with `id` (`ActionCategory` raw value).
pub fn category(id: &str) -> Option<&'static Category> {
    lookups().categories.get(id).copied()
}

/// The palette's frequency tier of an action.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PaletteTier {
    Daily,
    Standard,
    Niche,
}

impl PaletteTier {
    pub fn name(self) -> &'static str {
        match self {
            PaletteTier::Daily => "daily",
            PaletteTier::Standard => "standard",
            PaletteTier::Niche => "niche",
        }
    }
}

impl Action {
    /// The palette family whose row stands for this action on the empty query (the first
    /// family that lists it).
    pub fn palette_family(&self) -> Option<&'static PaletteFamily> {
        lookups().family_by_member.get(self.id).copied()
    }

    pub fn palette_tier(&self) -> PaletteTier {
        // Debug-only rows ("Debug: <name>", Internal Developer Mode) share one tier, so they keep the
        // catalog's order: last, sorted by name (the app's `withDebugActionsLast`).
        if self.is_debug_only {
            PaletteTier::Niche
        } else {
            let tables = lookups();
            if tables.daily.contains(self.id) {
                PaletteTier::Daily
            } else if tables.niche.contains(self.id)
                || tables.family_by_member.contains_key(self.id)
            {
                PaletteTier::Niche
            } else {
                PaletteTier::Standard
            }
        }
    }

    /// The action whose name this one carries: itself unless the palette folds it into another.
    pub fn canonical_action_id(&self) -> &'static str {
        lookups().duplicates.get(self.id).copied().unwrap_or(self.id)
    }

    /// The rank of the action among the palette's empty-query suggestions.
    pub fn palette_suggestion_rank(&self) -> Option<usize> {
        lookups().suggestion_rank.get(self.id).copied()
    }

    /// The default bindings for this action beyond its own shortcut, in table order, each key
    /// sequence once.
    pub fn default_aliases(&self) -> Vec<&'static Binding> {
        lookups().default_aliases.get(self.id).cloned().unwrap_or_default()
    }
}
