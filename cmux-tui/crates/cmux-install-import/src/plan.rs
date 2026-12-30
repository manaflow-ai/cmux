//! The dry run: what an import from one install into another would do, per
//! category. Reads only.
//!
//! Each [`Item`] is one file or one merged document. Its [`Action`] says what
//! applying does: `add` writes what this build lacks, `merge` adds the
//! entries this build lacks to a document it has, `differs` is a file or an
//! entry this build has with another value (only replaced with consent),
//! `same` and `shared` change nothing. [`Step`]s are what only the running
//! app makes (workspaces, browser profiles, the Chief's memory).

use std::path::{Path, PathBuf};

use serde::Serialize;
use serde_json::Value;

use crate::install::Install;
use crate::settings::Members;
use crate::{files, settings, workspaces};

/// What an import can carry.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Category {
    /// `cmux-next.json`: every setting, merged key by key.
    Settings,
    /// `keybindings.json`, merged binding by binding.
    Keybindings,
    /// Theme files (`themes/*.json`).
    Themes,
    /// The rest of the config folder: `cmux.json`, custom commands, views,
    /// diff and agent pane settings, routes, skills, turn rules.
    Config,
    /// Agent harness profiles and presets.
    Harnesses,
    /// Browser profiles (names, colors, icons; never cookies or logins).
    BrowserProfiles,
    /// Workspaces with their screens, splits, folders and pages.
    Workspaces,
    /// The Chief's profile: person, instructions, avatar, settings.
    ChiefProfile,
    /// The Chief's memory, merged (deduplicated, secrets dropped).
    ChiefMemory,
    /// Automations (imported turned off, so they never run twice).
    Automations,
}

impl Category {
    pub const ALL: [Category; 10] = [
        Category::Settings,
        Category::Keybindings,
        Category::Themes,
        Category::Config,
        Category::Harnesses,
        Category::BrowserProfiles,
        Category::Workspaces,
        Category::ChiefProfile,
        Category::ChiefMemory,
        Category::Automations,
    ];

    pub fn id(self) -> &'static str {
        match self {
            Category::Settings => "settings",
            Category::Keybindings => "keybindings",
            Category::Themes => "themes",
            Category::Config => "config",
            Category::Harnesses => "harnesses",
            Category::BrowserProfiles => "browser-profiles",
            Category::Workspaces => "workspaces",
            Category::ChiefProfile => "chief-profile",
            Category::ChiefMemory => "chief-memory",
            Category::Automations => "automations",
        }
    }

    /// A category id; `chief` names both Chief categories' first,
    /// `profiles` the browser profiles.
    pub fn from_id(id: &str) -> Option<Category> {
        let id = id.trim();
        for category in Category::ALL {
            if category.id().eq_ignore_ascii_case(id) {
                return Some(category);
            }
        }
        if id.eq_ignore_ascii_case("profiles") || id.eq_ignore_ascii_case("browser") {
            Some(Category::BrowserProfiles)
        } else if id.eq_ignore_ascii_case("memory") {
            Some(Category::ChiefMemory)
        } else if id.eq_ignore_ascii_case("chief") {
            Some(Category::ChiefProfile)
        } else if id.eq_ignore_ascii_case("theme") {
            Some(Category::Themes)
        } else if id.eq_ignore_ascii_case("keys") || id.eq_ignore_ascii_case("shortcuts") {
            Some(Category::Keybindings)
        } else if id.eq_ignore_ascii_case("layouts") {
            Some(Category::Workspaces)
        } else {
            None
        }
    }

    const fn index(self) -> usize {
        match self {
            Category::Settings => 0,
            Category::Keybindings => 1,
            Category::Themes => 2,
            Category::Config => 3,
            Category::Harnesses => 4,
            Category::BrowserProfiles => 5,
            Category::Workspaces => 6,
            Category::ChiefProfile => 7,
            Category::ChiefMemory => 8,
            Category::Automations => 9,
        }
    }

    /// Whether two shipped builds keep this apart (they share the config
    /// folder, so the config categories differ only for DEV builds).
    pub fn is_per_build(self) -> bool {
        matches!(
            self,
            Category::Harnesses
                | Category::BrowserProfiles
                | Category::Workspaces
                | Category::ChiefProfile
                | Category::ChiefMemory
        )
    }
}

/// What applying does to one item.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Action {
    /// This build lacks it: written.
    Add,
    /// This build has the document: the entries it lacks are added.
    Merge,
    /// This build has another value: replaced only with consent, after a
    /// backup.
    Differs,
    /// Identical already.
    Same,
    /// Both builds read the same file.
    Shared,
    /// Not carried; `note` says why.
    Skip,
}

/// One file or document of the plan.
#[derive(Clone, Debug, Serialize)]
pub struct Item {
    pub category: Category,
    /// The path relative to its root (`cmux-next.json`, `themes/Night.json`).
    pub id: String,
    pub action: Action,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target: Option<PathBuf>,
    /// Setting keys or bindings this build lacks (merge).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub added: Vec<String>,
    /// Setting keys or bindings this build has with another value.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub differing: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(skip)]
    pub write: Write,
}

impl Item {
    pub fn file(
        category: Category,
        id: String,
        source: &Path,
        target: &Path,
        action: Action,
    ) -> Self {
        Self {
            category,
            id,
            action,
            source: Some(source.to_path_buf()),
            target: Some(target.to_path_buf()),
            added: Vec::new(),
            differing: Vec::new(),
            note: None,
            write: Write::CopyFile,
        }
    }

    /// Whether applying (with `replace`) changes the target.
    pub fn changes(&self, replace: bool) -> bool {
        match self.action {
            Action::Add => true,
            Action::Merge => !self.added.is_empty() || (replace && !self.differing.is_empty()),
            Action::Differs => replace,
            Action::Same | Action::Shared | Action::Skip => false,
        }
    }
}

/// How an item is written.
#[derive(Clone, Debug, Default, PartialEq)]
pub enum Write {
    /// Nothing to write.
    #[default]
    None,
    /// The source file's bytes (an automation's with `enabled: false`).
    CopyFile,
    /// The same bytes with `"enabled": false` (an automation).
    CopyDisabled,
    /// JSONC members set at key paths, comments kept: `add` always,
    /// `replace` with consent.
    Members { add: Members, replace: Members },
    /// Array entries appended (`add`) or put at an index (`replace`).
    Entries { add: Vec<Value>, replace: Vec<(usize, Value)> },
}

/// What only the running app makes; the CLI runs these through the app.
#[derive(Clone, Debug, Serialize)]
#[serde(tag = "kind", rename_all = "kebab-case")]
pub enum Step {
    /// A workspace rebuilt from the source's layout.
    Workspace(workspaces::Workspace),
    /// A browser profile record (its site data stays in the source build:
    /// each build encrypts it with its own key).
    BrowserProfile { id: String, name: String, color: Option<String>, icon: Option<String> },
    /// The source Chief's memory merged into this build's
    /// (`optchat-chief memory import-from chief:<home>`).
    ChiefMemory { from: PathBuf, to: PathBuf },
}

impl Step {
    pub fn category(&self) -> Category {
        match self {
            Step::Workspace(_) => Category::Workspaces,
            Step::BrowserProfile { .. } => Category::BrowserProfiles,
            Step::ChiefMemory { .. } => Category::ChiefMemory,
        }
    }
}

/// An install as a plan names it.
#[derive(Clone, Debug, Serialize)]
pub struct Side {
    pub key: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bundle_id: Option<String>,
}

impl From<&Install> for Side {
    fn from(install: &Install) -> Self {
        Self {
            key: install.key.clone(),
            name: install.name.clone(),
            bundle_id: install.bundle_id.clone(),
        }
    }
}

/// The dry run.
#[derive(Clone, Debug, Serialize)]
pub struct Plan {
    pub source: Side,
    pub target: Side,
    pub items: Vec<Item>,
    pub steps: Vec<Step>,
    /// Per category: how many items add, differ, are the same, and steps.
    pub summary: Vec<Count>,
}

/// One category's counts.
#[derive(Clone, Debug, Default, Serialize, PartialEq, Eq)]
pub struct Count {
    pub category: Option<Category>,
    pub add: usize,
    pub differs: usize,
    pub same: usize,
    pub shared: usize,
    pub steps: usize,
}

impl Plan {
    /// Whether applying (with `replace`) changes anything.
    pub fn has_changes(&self, replace: bool) -> bool {
        self.items.iter().any(|item| item.changes(replace)) || !self.steps.is_empty()
    }

    /// Only these categories' items and steps.
    pub fn only(mut self, categories: &[Category]) -> Self {
        if !categories.is_empty() {
            self.items.retain(|item| categories.contains(&item.category));
            self.steps.retain(|step| categories.contains(&step.category()));
            self.summary = summarize(&self.items, &self.steps);
        }
        self
    }
}

pub(crate) fn summarize(items: &[Item], steps: &[Step]) -> Vec<Count> {
    let mut counts: [Count; 10] = std::array::from_fn(|i| Count {
        category: Category::ALL.get(i).copied(),
        ..Count::default()
    });
    for item in items {
        if let Some(count) = counts.get_mut(item.category.index()) {
            match item.action {
                Action::Add => count.add = count.add.saturating_add(1),
                Action::Merge => {
                    count.add = count.add.saturating_add(item.added.len());
                    count.differs = count.differs.saturating_add(item.differing.len());
                }
                Action::Differs => count.differs = count.differs.saturating_add(1),
                Action::Same => count.same = count.same.saturating_add(1),
                Action::Shared => count.shared = count.shared.saturating_add(1),
                Action::Skip => {}
            }
        }
    }
    for step in steps {
        if let Some(count) = counts.get_mut(step.category().index()) {
            count.steps = count.steps.saturating_add(1);
        }
    }
    counts
        .into_iter()
        .filter(|c| c.add != 0 || c.differs != 0 || c.same != 0 || c.shared != 0 || c.steps != 0)
        .collect()
}

/// What importing `source` into `target` does. `done_workspaces` are the
/// source workspace keys an earlier run already made (the ledger).
pub fn plan(source: &Install, target: &Install, done_workspaces: &[String]) -> Plan {
    let (from, to) = (&source.places, &target.places);
    let mut items = Vec::new();
    let mut steps = Vec::new();
    if same_path(&from.config_dir, &to.config_dir) {
        for category in [
            Category::Settings,
            Category::Keybindings,
            Category::Themes,
            Category::Config,
            Category::Automations,
        ] {
            if source.has.contains(&category) {
                items.push(shared(category, &from.config_dir));
            }
        }
    } else {
        items.extend(settings::plan_settings(&from.config_dir, &to.config_dir));
        items.extend(settings::plan_keybindings(&from.config_dir, &to.config_dir));
        items.extend(files::plan_themes(&from.config_dir, &to.config_dir));
        items.extend(files::plan_config(&from.config_dir, &to.config_dir));
        items.extend(files::plan_automations(&from.config_dir, &to.config_dir));
    }
    items.extend(files::plan_harnesses(from, to));
    if same_path(&from.chief_home, &to.chief_home) {
        if source.has.contains(&Category::ChiefProfile) {
            items.push(shared(Category::ChiefProfile, &from.chief_home));
        }
    } else {
        items.extend(files::plan_chief_profile(&from.chief_home, &to.chief_home));
        let memory = from.chief_home.join("optchat").join("memory.sqlite3");
        if memory.is_file() {
            steps.push(Step::ChiefMemory {
                from: from.chief_home.clone(),
                to: to.chief_home.clone(),
            });
        }
    }
    steps.extend(files::plan_browser_profiles(from, to));
    if let Some(snapshot) = from.launch_snapshot.as_ref().filter(|file| file.is_file()) {
        let same = to.launch_snapshot.as_ref().is_some_and(|other| same_path(snapshot, other));
        if !same {
            let (found, skipped) = workspaces::read(snapshot);
            for workspace in found {
                if !done_workspaces.contains(&workspace.key) {
                    steps.push(Step::Workspace(workspace));
                }
            }
            if let Some(note) = skipped {
                items.push(Item {
                    category: Category::Workspaces,
                    id: "agent-chats".into(),
                    action: Action::Skip,
                    source: Some(snapshot.clone()),
                    target: None,
                    added: Vec::new(),
                    differing: Vec::new(),
                    note: Some(note),
                    write: Write::None,
                });
            }
        }
    }
    let summary = summarize(&items, &steps);
    Plan { source: source.into(), target: target.into(), items, steps, summary }
}

fn shared(category: Category, root: &Path) -> Item {
    Item {
        category,
        id: String::new(),
        action: Action::Shared,
        source: Some(root.to_path_buf()),
        target: Some(root.to_path_buf()),
        added: Vec::new(),
        differing: Vec::new(),
        note: Some("both builds read this folder: nothing to import".into()),
        write: Write::None,
    }
}

/// Whether two paths name one file or folder (after resolving links).
pub fn same_path(a: &Path, b: &Path) -> bool {
    if a == b {
        return true;
    }
    match (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
        (Ok(a), Ok(b)) => a == b,
        _ => false,
    }
}

#[cfg(test)]
#[path = "plan_tests.rs"]
mod tests;
