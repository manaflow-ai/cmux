//! Picture ids and what they say (Swift `BackdropSelection`'s pure parts) and the picker's order
//! (`BackdropCatalog`, `BackdropCatalogStore.watchFolders`). The app keeps the words, the
//! images and the files; this decides which picture an id names, how it groups and what follows
//! light and dark.

use super::{apple, art, user_images};
use crate::ops::{OpError, OpResult, parse, reply};
use crate::wallpaper::shader;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

/// A live wallpaper id's prefix (`livePrefix`).
pub const LIVE_PREFIX: &str = "live:";
/// The desktop picture's id (`desktopID`).
pub const DESKTOP_ID: &str = "desktop";
/// A live pack's picker collection prefix (`livePackPrefix`).
pub const LIVE_PACK_PREFIX: &str = "live-pack:";
/// The live wallpapers' collection.
pub const LIVE_COLLECTION: &str = "live";

/// `BackdropSelection`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum Selection {
    /// A work of the art set, by its id.
    Art {
        id: String,
    },
    System {
        path: String,
    },
    File {
        path: String,
    },
    Desktop,
    Pair {
        light: Box<Selection>,
        dark: Box<Selection>,
    },
    Moment {
        path: String,
        frame: i64,
        dark: bool,
    },
    /// A shader, by its raw name.
    Shader {
        name: String,
    },
    Live {
        id: String,
    },
}

impl Selection {
    /// `init?(id:)`: art (retired ids as their replacement), a shader, the desktop, `system:/…`,
    /// `live:SLUG` (no whitespace), `file:/…`, in that order.
    pub fn parse(id: &str) -> Option<Self> {
        if let Some(work) = art::named(id) {
            return Some(Self::Art { id: work.id.clone() });
        }
        if let Some(shader) = shader::from_id(id) {
            return Some(Self::Shader { name: shader.raw });
        }
        if id == DESKTOP_ID {
            return Some(Self::Desktop);
        }
        if let Some(path) = id.strip_prefix("system:") {
            return path.starts_with('/').then(|| Self::System { path: path.to_string() });
        }
        if let Some(slug) = id.strip_prefix(LIVE_PREFIX) {
            return (!slug.is_empty() && !slug.chars().any(char::is_whitespace))
                .then(|| Self::Live { id: slug.to_string() });
        }
        if let Some(path) = id.strip_prefix("file:") {
            return path.starts_with('/').then(|| Self::File { path: path.to_string() });
        }
        None
    }

    /// `id`.
    pub fn id(&self) -> String {
        match self {
            Self::Art { id } => id.clone(),
            Self::System { path } => format!("system:{path}"),
            Self::File { path } => format!("file:{path}"),
            Self::Desktop => DESKTOP_ID.to_string(),
            Self::Pair { light, dark } => format!("appearance:{}|{}", light.id(), dark.id()),
            Self::Moment { path, frame, dark } => {
                format!("system:{path}|frame:{frame}|{}", if *dark { "dark" } else { "light" })
            }
            Self::Live { id } => format!("{LIVE_PREFIX}{id}"),
            Self::Shader { name } => format!("{}{name}", shader::ID_PREFIX),
        }
    }

    /// `isVideo`.
    pub fn is_video(&self) -> bool {
        match self {
            Self::System { path } | Self::File { path } => apple::is_video(path),
            Self::Pair { light, dark } => light.is_video() || dark.is_video(),
            _ => false,
        }
    }

    /// `shader`: the shader's raw name, the light side's first for a pair.
    pub fn shader(&self) -> Option<&str> {
        match self {
            Self::Shader { name } => Some(name),
            Self::Pair { light, dark } => light.shader().or_else(|| dark.shader()),
            _ => None,
        }
    }

    /// `pickerCollection`'s id; `live_pack` is the live wallpaper's pack, when its manifest has one.
    pub fn picker_collection(&self, live_pack: Option<&str>) -> Option<String> {
        match self {
            Self::Art { id } => art::by_raw(id).map(|w| w.collection.clone()),
            Self::File { .. } => Some(
                if self.is_video() { apple::VIDEO_COLLECTION } else { user_images::COLLECTION }
                    .to_string(),
            ),
            Self::System { .. } => Some(
                if self.is_video() { apple::VIDEO_COLLECTION } else { apple::COLLECTION }
                    .to_string(),
            ),
            Self::Moment { .. } => Some(apple::COLLECTION.to_string()),
            Self::Live { .. } => Some(match live_pack {
                Some(pack) => format!("{LIVE_PACK_PREFIX}{pack}"),
                None => LIVE_COLLECTION.to_string(),
            }),
            Self::Shader { .. } => Some(shader::COLLECTION.to_string()),
            Self::Desktop | Self::Pair { .. } => None,
        }
    }

    /// `followsAppearance`: a pair whose sides differ (or whose side follows), a shader, a video
    /// with light and dark cuts. A still macOS picture follows when it is dynamic or its light and
    /// dark frames differ, which only the image says: `still_follows` is that answer, and with
    /// none such a picture gives none.
    pub fn follows_appearance(&self, still_follows: Option<bool>) -> Option<bool> {
        match self {
            Self::Pair { light, dark } => {
                if light != dark {
                    Some(true)
                } else {
                    light.follows_appearance(still_follows)
                }
            }
            Self::Shader { .. } => Some(true),
            Self::System { path } if apple::is_video(path) => Some(apple::has_cuts(path)),
            Self::System { .. } => still_follows,
            _ => Some(false),
        }
    }

    /// `resolved(dark:)`: a pair's side for the appearance, all the way down.
    pub fn resolved(&self, dark: bool) -> &Self {
        match self {
            Self::Pair { light, dark: dark_side } => {
                let side = if dark { dark_side } else { light };
                side.resolved(dark)
            }
            _ => self,
        }
    }

    /// `variantID(dark:)`: the id, with `|dark` or `|light` when the picture follows.
    pub fn variant_id(&self, dark: bool, still_follows: Option<bool>) -> Option<String> {
        if let Self::Pair { .. } = self {
            return self.resolved(dark).variant_id(dark, still_follows);
        }
        let follows = self.follows_appearance(still_follows)?;
        Some(if follows {
            format!("{}|{}", self.id(), if dark { "dark" } else { "light" })
        } else {
            self.id()
        })
    }

    /// `pinnedFrame`.
    pub fn pinned_frame(&self) -> Option<(i64, bool)> {
        match self {
            Self::Moment { frame, dark, .. } => Some((*frame, *dark)),
            _ => None,
        }
    }

    /// `title`'s file name part for system, moment and file pictures (the rest are words the app
    /// holds): the file's stem, or for a video the aerial's name, else the stem without " Light",
    /// " Dark" and " Landscape".
    pub fn file_title(&self, aerial_names: &BTreeMap<String, String>) -> Option<String> {
        match self {
            Self::System { path } | Self::Moment { path, .. } => {
                Some(system_title(path, aerial_names))
            }
            Self::File { path } => Some(apple::stem(path)),
            _ => None,
        }
    }
}

/// `systemTitle(_:aerialNames:)`.
pub fn system_title(path: &str, aerial_names: &BTreeMap<String, String>) -> String {
    let name = apple::stem(path);
    if !apple::is_video(path) {
        return name;
    }
    if let Some(aerial) = aerial_names.get(&name) {
        return aerial.clone();
    }
    if !name.contains(' ') {
        return name;
    }
    [" Light", " Dark", " Landscape"]
        .iter()
        .fold(name, |name, cut| if name.contains(cut) { name.replace(cut, "") } else { name })
}

/// What the picker lists besides the art and shaders, as the app read it.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Found {
    /// Your pictures' ids (`file:` or `system:`), in their list order.
    #[serde(default)]
    pub yours: Vec<String>,
    /// The macOS stills' paths, in their order.
    #[serde(default)]
    pub apple: Vec<String>,
    /// The moving wallpapers' paths, present then missing.
    #[serde(default)]
    pub moving: Vec<String>,
    /// The live wallpapers' ids (`live:…`).
    #[serde(default)]
    pub live: Vec<String>,
    /// Which of `moving` exist on disk.
    #[serde(default)]
    pub existing: BTreeSet<String>,
}

/// `BackdropCatalog.bundled`'s ids.
pub fn bundled_ids() -> Vec<String> {
    art::bundled().iter().map(|w| w.id.clone()).collect()
}

/// `BackdropCatalog.init(systemDirectory:…)`'s `choices`: the art, your stills, the desktop, the
/// macOS stills, the moving wallpapers, your videos, the shaders and the live wallpapers.
pub fn choices(found: &Found) -> Vec<String> {
    let yours: Vec<Selection> = found.yours.iter().filter_map(|id| Selection::parse(id)).collect();
    let mut ids = bundled_ids();
    ids.extend(yours.iter().filter(|s| !s.is_video()).map(Selection::id));
    ids.push(DESKTOP_ID.to_string());
    ids.extend(found.apple.iter().map(|p| format!("system:{p}")));
    ids.extend(found.moving.iter().map(|p| format!("system:{p}")));
    ids.extend(yours.iter().filter(|s| s.is_video()).map(Selection::id));
    ids.extend(shader::all().into_iter().map(|s| s.id));
    ids.extend(found.live.iter().cloned());
    ids
}

/// `pendingVideoPaths`: the moving wallpapers not on disk.
pub fn pending_video_paths(found: &Found) -> BTreeSet<String> {
    found.moving.iter().filter(|p| !found.existing.contains(*p)).cloned().collect()
}

/// The folder a path is in (`URL.deletingLastPathComponent().path`).
fn parent(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    match trimmed.rfind('/') {
        Some(0) => "/".to_string(),
        Some(at) => trimmed.get(..at).unwrap_or("/").to_string(),
        None => ".".to_string(),
    }
}

/// `BackdropCatalogStore`'s watch list: the system folder, its `.wallpapers`, the aerials, the
/// asset folders, your folder, and the folder of every moving `system:` choice.
pub fn watch_folders(
    system_directory: &str,
    aerials: &str,
    asset_folders: &[String],
    user_folder: Option<&str>,
    choices: &[String],
) -> BTreeSet<String> {
    let mut folders: BTreeSet<String> = BTreeSet::new();
    folders.insert(system_directory.to_string());
    folders.insert(format!("{}/.wallpapers", system_directory.trim_end_matches('/')));
    folders.insert(aerials.to_string());
    folders.extend(asset_folders.iter().cloned());
    folders.extend(user_folder.map(str::to_string));
    for id in choices {
        if let Some(Selection::System { path }) = Selection::parse(id)
            && apple::is_video(&path)
        {
            folders.insert(parent(&path));
        }
    }
    folders
}

#[derive(Deserialize)]
#[serde(untagged)]
enum SelectionIn {
    Id(String),
    Selection(Selection),
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Ask {
    selection: SelectionIn,
    #[serde(default)]
    dark: bool,
    #[serde(default)]
    aerial_names: BTreeMap<String, String>,
    live_pack: Option<String>,
    still_follows: Option<bool>,
}

fn describe(s: &Selection, ask: &Ask) -> Value {
    json!({
        "selection": s,
        "id": s.id(),
        "isVideo": s.is_video(),
        "shader": s.shader(),
        "pickerCollection": s.picker_collection(ask.live_pack.as_deref()),
        "followsAppearance": s.follows_appearance(ask.still_follows),
        "resolved": s.resolved(ask.dark),
        "variantId": s.variant_id(ask.dark, ask.still_follows),
        "pinnedFrame": s.pinned_frame().map(|(index, dark)| json!({"index": index, "dark": dark})),
        "fileTitle": s.file_title(&ask.aerial_names),
    })
}

/// Runs the selection ops: `selectionParse` (`{id}`: the selection or null), `selectionInfo`
/// (`{selection, dark?, aerialNames?, livePack?, stillFollows?}`, `selection` an id or a
/// selection: its id, video, shader, collection, follows, resolved side, variant id, pinned frame
/// and file title; null for an id that names nothing), `catalogBundled`, `catalogChoices`
/// (`Found`: `{choices, pendingVideoPaths}`), `catalogWatchFolders` (`{systemDirectory,
/// aerials, assetFolders, userFolder?, choices}`).
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "selectionParse" => {
            #[derive(Deserialize)]
            struct R {
                id: String,
            }
            let r: R = parse(request)?;
            reply(&Selection::parse(&r.id))
        }
        "selectionInfo" => {
            let ask: Ask = parse(request)?;
            let selection = match &ask.selection {
                SelectionIn::Id(id) => Selection::parse(id),
                SelectionIn::Selection(s) => Some(s.clone()),
            };
            Ok(selection.map_or(Value::Null, |s| describe(&s, &ask)))
        }
        "catalogBundled" => reply(&bundled_ids()),
        "catalogChoices" => {
            let found: Found = parse(request)?;
            reply(&json!({
                "choices": choices(&found),
                "pendingVideoPaths": pending_video_paths(&found),
            }))
        }
        "catalogWatchFolders" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct R {
                system_directory: String,
                aerials: String,
                #[serde(default)]
                asset_folders: Vec<String>,
                user_folder: Option<String>,
                #[serde(default)]
                choices: Vec<String>,
            }
            let r: R = parse(request)?;
            reply(&watch_folders(
                &r.system_directory,
                &r.aerials,
                &r.asset_folders,
                r.user_folder.as_deref(),
                &r.choices,
            ))
        }
        _ => Err(OpError::Unknown),
    }
}
