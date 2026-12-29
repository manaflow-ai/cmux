//! Recipes: ready-made customizations a person tries with one click (Leo,
//! 2026-11-14: "the ergonomics need to be real good like just ultra
//! braindead").
//!
//! A recipe is a cmux profile (`cmuxProfile: 1`, the format
//! `cmux customize save` writes and `cmux customize use` previews), plus the
//! words a guide shows for it. Nothing here previews, applies or rolls back:
//! the `cmux-customize` engine does that, so a recipe is a draft like any
//! other (live on screen, then Apply or Discard, every apply a generation).
//!
//! The profiles are files in `recipes/`; a recipe that ships a views app
//! takes its script from the customization skill's tested templates, so the
//! widget a recipe installs is the one the templates' tests run. [`problems`]
//! checks a recipe against the settings schema, and the tests hold every
//! shipped recipe to it.

use std::collections::{BTreeMap, HashMap};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use cmux_config::Schema;
use cmux_customize::Part;
use cmux_customize::profile::{Profile, valid_name};

/// Where a guide groups a recipe.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Group {
    Look,
    Layout,
    Type,
    Widgets,
    Keys,
    /// Looks and behavior like another app's, whole: theme file, chat stylesheet and settings.
    Apps,
}

impl Group {
    pub const ALL: &'static [Group] =
        &[Group::Look, Group::Layout, Group::Type, Group::Widgets, Group::Keys, Group::Apps];

    pub fn title(self) -> &'static str {
        match self {
            Group::Look => "Look",
            Group::Layout => "Layout",
            Group::Type => "Type",
            Group::Widgets => "Widgets",
            Group::Keys => "Keys",
            Group::Apps => "App looks",
        }
    }
}

/// One recipe: its profile text and what a guide says about it.
pub struct Recipe {
    /// The profile's name and its file name (`compact-sidebar`).
    pub name: &'static str,
    pub title: &'static str,
    pub group: Group,
    /// The same change said as a wish, for `cmux customize 'WISH'` when the
    /// person wants an agent to tailor it.
    pub ask: &'static str,
    /// The profile file (`recipes/NAME.json`).
    pub(crate) profile: &'static str,
    /// Files the profile takes from elsewhere in the repository, by logical
    /// path: a views app's manifest and script from a tested template.
    pub(crate) includes: &'static [(&'static str, &'static str)],
}

impl std::fmt::Debug for Recipe {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Recipe")
            .field("name", &self.name)
            .field("title", &self.title)
            .field("group", &self.group)
            .field("ask", &self.ask)
            .finish_non_exhaustive()
    }
}

mod catalog;
mod probe;
pub use catalog::RECIPES;

static ASSETS_INDEX: OnceLock<HashMap<&'static str, &'static str>> = OnceLock::new();
static RECIPE_INDEX: OnceLock<HashMap<&'static str, &'static Recipe>> = OnceLock::new();

fn asset_text(key: &str) -> &'static str {
    let index = ASSETS_INDEX.get_or_init(|| catalog::ASSETS.iter().collect());
    index.get(key).copied().unwrap_or_default()
}

fn recipe_index() -> &'static HashMap<&'static str, &'static Recipe> {
    RECIPE_INDEX.get_or_init(|| RECIPES.iter().map(|recipe| (recipe.name, recipe)).collect())
}

/// The recipe called `name`.
pub fn find(name: &str) -> Option<&'static Recipe> {
    recipe_index().get(name).copied()
}

impl Recipe {
    /// The whole profile, the files it takes from templates included.
    pub fn profile(&self) -> Result<Profile, String> {
        let raw = asset_text(self.profile);
        let mut profile: Profile = serde_json::from_str(raw).map_err(|error| {
            format!(
                "recipes/{}.json is not a cmux profile (line {}, column {}): {error}",
                self.name,
                error.line(),
                error.column()
            )
        })?;
        for (path, key) in self.includes {
            let text = asset_text(key).to_owned();
            profile.files.insert((*path).to_owned(), text);
        }
        Ok(profile)
    }

    /// The profile's one line about itself.
    pub fn summary(&self) -> String {
        let raw = asset_text(self.profile);
        serde_json::from_str::<probe::ProfileSummary>(raw)
            .map(|summary| summary.description)
            .unwrap_or_default()
    }

    /// The parts it changes, by name (`settings`, `views`, `keybindings`).
    pub fn parts(&self) -> Vec<&'static str> {
        let raw = asset_text(self.profile);
        let Ok(probed) = serde_json::from_str::<probe::ProfileParts>(raw) else {
            return Vec::new();
        };
        let mut mask = probed.files.0;
        if probed.settings.0 {
            mask |= probe::part_bit(Part::Settings);
        }
        for (path, _) in self.includes {
            mask |= probe::part_bit(Part::of(path));
        }
        let mut names = Vec::with_capacity(usize::try_from(mask.count_ones()).unwrap_or(0));
        for &part in Part::ALL {
            if mask & probe::part_bit(part) != 0 {
                names.push(part.name());
            }
        }
        names
    }

    /// Every problem with this recipe, one line each; empty when it is good.
    pub fn problems(&self) -> Vec<String> {
        match self.profile() {
            Ok(profile) => {
                let mut found = problems(&profile);
                if profile.name != self.name {
                    found.push(format!(
                        "recipes/{}.json names itself {:?}; a recipe's name is its file name",
                        self.name, profile.name
                    ));
                }
                found
            }
            Err(error) => vec![error],
        }
    }
}

/// What is wrong with a recipe's profile, before the engine sees it: the
/// format, its name, a description to show, and every setting a key the
/// schema has, that an agent may set, with a value its row accepts. The
/// engine checks the same things and the files' contents again when the
/// recipe is previewed; this says it at build time, for every recipe.
pub fn problems(profile: &Profile) -> Vec<String> {
    let mut found = Vec::new();
    if profile.version != 1 {
        found.push(format!("format {} (recipes are format 1)", profile.version));
    }
    if !valid_name(&profile.name) {
        found.push(format!("{:?} is not a profile name", profile.name));
    }
    if profile.description.trim().is_empty() {
        found.push("has no description for the guide to show".to_owned());
    }
    if profile.settings.is_empty() && profile.files.is_empty() {
        found.push("changes nothing".to_owned());
    }
    let schema = Schema::embedded();
    for (key, value) in &profile.settings {
        let Some(row) = schema.row(key) else {
            found.push(format!("names the setting {key}, which the settings schema does not have"));
            continue;
        };
        if !row.agent_settable {
            found.push(format!("sets {key}, which only the person may change"));
        } else if cmux_config::schema::accepts(row, value, &Default::default()).is_err() {
            found.push(format!("sets {key} to a value that setting does not accept"));
        }
    }
    for path in profile.files.keys() {
        if matches!(Part::of(path), Part::Settings | Part::Automations) {
            found.push(format!("writes {path}, which a profile may not write"));
        }
    }
    found
}

/// The guide page (docs/cmux-next/customize-recipes.md), the same text in
/// the docs and in the app.
pub static GUIDE: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../../../docs/cmux-next/customize-recipes.md"));

/// The folder the guide's commands name; [`guide`] puts the real one there.
pub const GUIDE_DIR: &str = "~/.local/state/cmux/customize/recipes";

fn push_shell_escaped(out: &mut String, text: &str) {
    let mut rest = text;
    while let Some(idx) = rest.find('\'') {
        if let Some(head) = rest.get(..idx) {
            out.push_str(head);
        }
        out.push_str(r"'\''");
        rest = rest.get(idx.saturating_add(1)..).unwrap_or_default();
    }
    out.push_str(rest);
}

/// The guide with its commands pointing at `dir`, where [`write_all`] put
/// the recipe files. Each command's path is shell-quoted, since the Run
/// button hands the line to a shell: a folder with a space or `;` in its
/// name stays one argument and never runs as a command of its own.
pub fn guide(dir: &Path) -> String {
    let template = GUIDE.get();
    let dir_cow = dir.to_string_lossy();
    let dir_str: &str = &dir_cow;
    if dir_str.contains(GUIDE_DIR) || std::path::MAIN_SEPARATOR != '/' {
        let mut page = template.to_owned();
        for recipe in RECIPES {
            let file = format!("{}.json", recipe.name);
            let path = dir.join(&file).display().to_string();
            page = page.replace(&format!("{GUIDE_DIR}/{file}"), &shell_quote(&path));
        }
        return page.replace(GUIDE_DIR, dir_str);
    }

    let needs_sep = !dir_str.is_empty() && !dir_str.ends_with('/');
    let mut out = String::with_capacity(template.len().saturating_add(256));
    let mut rest = template;
    while let Some(idx) = rest.find(GUIDE_DIR) {
        if let Some(head) = rest.get(..idx) {
            out.push_str(head);
        }
        let after = rest.get(idx.saturating_add(GUIDE_DIR.len())..).unwrap_or_default();
        if let Some(after_slash) = after.strip_prefix('/') {
            let name_len = after_slash
                .bytes()
                .take_while(|&b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
                .count();
            if name_len > 0
                && let Some(candidate) = after_slash.get(..name_len)
                && let Some(after_name) = after_slash.get(name_len..)
                && let Some(after_ext) = after_name.strip_prefix(".json")
                && let Some(recipe) = find(candidate)
            {
                out.push('\'');
                push_shell_escaped(&mut out, dir_str);
                if needs_sep {
                    out.push('/');
                }
                out.push_str(recipe.name);
                out.push_str(".json'");
                rest = after_ext;
                continue;
            }
        }
        out.push_str(dir_str);
        rest = after;
    }
    out.push_str(rest);
    out
}

/// `text` as one POSIX shell word: single-quoted, each `'` written `'\''`.
pub fn shell_quote(text: &str) -> String {
    if !text.as_bytes().contains(&b'\'') {
        let mut out = String::with_capacity(text.len().saturating_add(2));
        out.push('\'');
        out.push_str(text);
        out.push('\'');
        return out;
    }
    let quotes = text.bytes().filter(|&b| b == b'\'').count();
    let cap = text.len().saturating_add(2).saturating_add(quotes.saturating_mul(3));
    let mut out = String::with_capacity(cap);
    out.push('\'');
    push_shell_escaped(&mut out, text);
    out.push('\'');
    out
}

/// What [`write_all`] wrote.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct Written {
    pub dir: PathBuf,
    /// The guide page, for the Markdown viewer.
    pub guide: PathBuf,
    /// Each recipe's profile file, by name.
    pub files: BTreeMap<String, PathBuf>,
}

/// Writes every recipe as a profile file (`NAME.json`) and the guide
/// (`README.md`) into `dir`, so `cmux customize use FILE` and the guide's
/// Try it buttons have a real path. A file that already holds the same
/// text is left alone, so running it again writes nothing.
pub fn write_all(dir: &Path) -> io::Result<Written> {
    std::fs::create_dir_all(dir)?;
    let mut files = BTreeMap::new();
    let mut json_buf = Vec::with_capacity(4096);
    let mut file_name = String::with_capacity(64);
    for recipe in RECIPES {
        let profile = recipe.profile().map_err(io::Error::other)?;
        json_buf.clear();
        serde_json::to_writer_pretty(&mut json_buf, &profile).map_err(io::Error::other)?;
        json_buf.push(b'\n');
        file_name.clear();
        file_name.push_str(recipe.name);
        file_name.push_str(".json");
        let path = dir.join(&file_name);
        write_if_changed(&path, &json_buf)?;
        files.insert(recipe.name.to_owned(), path);
    }
    let guide_path = dir.join("README.md");
    write_if_changed(&guide_path, guide(dir).as_bytes())?;
    Ok(Written { dir: dir.to_path_buf(), guide: guide_path, files })
}

fn write_if_changed(path: &Path, bytes: &[u8]) -> io::Result<()> {
    if std::fs::read(path).is_ok_and(|existing| existing == bytes) {
        return Ok(());
    }
    cmux_config::fsio::write_atomic(path, bytes)
}

#[cfg(test)]
#[path = "lib_tests.rs"]
mod tests;
