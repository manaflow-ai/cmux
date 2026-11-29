//! The art set (Swift `BackdropArt`, its records `BackdropArtEntry`, `BackdropArt+Library` and
//! `+Accent`). The works come from the same source the Swift generator reads,
//! `art/manifest.json` (scripts/cmux-next/art/generate_backdrop_art.py), parsed once.

use crate::ops::{OpError, OpResult, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::sync::OnceLock;

/// The manifest the Swift enum and records are generated from.
const MANIFEST: &str = include_str!("../../../../../../art/manifest.json");

/// The picker collections, in the picker's order (Swift `BackdropArtCollection.allCases`).
pub const COLLECTIONS: [&str; 5] = ["darkArt", "museumIcons", "calm", "dore", "eastAsian"];

/// A collection's English title (`BackdropArtCollection.title`'s default value).
pub fn collection_title(collection: &str) -> Option<&'static str> {
    match collection {
        "darkArt" => Some("Dark Art"),
        "museumIcons" => Some("Museum Icons"),
        "calm" => Some("Calm"),
        "dore" => Some("Doré"),
        "eastAsian" => Some("East Asian Painting"),
        _ => None,
    }
}

/// Ids the catalog dropped: a stored one shows nothing and is no error (`removedIDs`).
pub const REMOVED_IDS: [&str; 28] = [
    "bocklin-isle-of-the-dead",
    "bocklin-self-portrait-death",
    "bosch-garden-right",
    "bruegel-triumph-death",
    "bundy-death-general",
    "caravaggio-david-goliath",
    "caravaggio-medusa",
    "dore-flood",
    "draper-lament-icarus",
    "durer-knight-death-devil",
    "ensor-skeleton-painter",
    "fuseli-nightmare",
    "fuseli-nightmare-2",
    "gentileschi-judith",
    "gericault-raft-of-the-medusa",
    "gerome-pollice-verso",
    "goya-saturn",
    "goya-witches-sabbath",
    "hiremy-hirschl-souls-of-acheron",
    "klimt-death-and-life",
    "klimt-judith",
    "klimt-medicine",
    "millais-ophelia",
    "moreau-apparition",
    "repin-ivan",
    "schiele-death-and-the-maiden",
    "van-gogh-skeleton-cigarette",
    "vereshchagin-apotheosis-war",
];

/// Old ids and the works that replaced them (`retiredIDs`).
pub const RETIRED_IDS: [(&str, &str); 11] = [
    ("wheat-field-with-cypresses", "van-gogh-wheat-field-cypresses"),
    ("met-sunflowers-436524", "van-gogh-sunflowers"),
    ("met-women-picking-olives-436536", "van-gogh-almond-blossom"),
    ("met-saint-catherine-436908", "raphael-sistine-madonna"),
    ("met-woman-man-casement-436896", "vermeer-pearl-earring"),
    ("nga-degas-halevy-standing-66489", "degas-blue-dancers"),
    ("nga-degas-dancer-from-behind-32137", "degas-green-dancers"),
    ("nga-carpaccio-groups-of-male-figures-73858", "bruegel-fall-rebel-angels"),
    ("nga-perino-del-vaga-figure-studies-57613", "michelangelo-creation-of-adam"),
    ("nga-rubens-battle-of-nude-men-63034", "rubens-st-francis-xavier"),
    ("nga-teniers-market-figures-62615", "bruegel-hunters-snow"),
];

/// HSV value below which a color reads as black (`minimumAccentValue`).
pub const MINIMUM_ACCENT_VALUE: f64 = 0.15;
/// HSV saturation below which a color reads as gray (`minimumAccentSaturation`).
pub const MINIMUM_ACCENT_SATURATION: f64 = 0.3;

/// One work's record, as the manifest has it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Work {
    pub id: String,
    /// The English title (the Swift `title`'s default value).
    pub title: String,
    /// The title in each other language the catalog carries.
    #[serde(default)]
    pub titles: std::collections::BTreeMap<String, String>,
    pub artist: String,
    pub year: String,
    pub museum: String,
    pub collection: String,
    pub source: String,
    pub license: String,
    pub sha256: String,
    pub bundled: bool,
    /// The subject's point, fractions of the image from its top-left corner.
    pub focal: [f64; 2],
    /// `[minX, minY, maxX, maxY]` to keep whole and clear of the panes.
    pub subject: [f64; 4],
    /// `dark` or `light`.
    pub tone: String,
    /// The dominant colors, most common first, `#RRGGBB`.
    pub palette: Vec<String>,
    /// `left` or `right`: the dark, quiet side for text.
    pub quiet: String,
    pub tint: f64,
    pub darkest: String,
    pub lightest: String,
    /// `[minX, minY, maxX, maxY]`: for a side-framed work (the painting at full height on the
    /// right, over a blurred, darkened copy of itself), the painting's clear part, past the
    /// feathered inner edge; none when the work fills the whole image. The window shows this part
    /// aspect-filled when no `appearance.backgroundPlacement` places the picture.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub work: Option<[f64; 4]>,
}

/// The renderer's canvas width in pixels (`render_backdrop_art.py` `W`).
const CANVAS_WIDTH: f64 = 1600.0;

/// The clear part of a work `render_backdrop_art.py` framed on the right side (`render_side`),
/// from its recorded focal x: the painting is `2 * (1 - x)` of the canvas wide, ending at the
/// right edge; its inner edge is feathered over `max(8, round(8%))` pixels, and 4 more pixels
/// absorb the focal's rounding to three places. Rounded up to three places.
pub fn side_work_rect(focal_x: f64) -> [f64; 4] {
    let width = 2.0 * (1.0 - focal_x) * CANVAS_WIDTH;
    let feather = (width * 0.08).round().max(8.0);
    let min_x = ((CANVAS_WIDTH - width + feather + 4.0) / CANVAS_WIDTH * 1000.0).ceil() / 1000.0;
    [min_x.clamp(0.0, 1.0), 0.0, 1.0, 1.0]
}

/// A rectangle as fractions of the image (`quietZone`).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Zone {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// An 8-bit color.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Rgb {
    pub r: u8,
    pub g: u8,
    pub b: u8,
}

/// `0xRRGGBB` from `#RRGGBB` (the generator's `hex_literal`).
pub fn hex(color: &str) -> Option<u32> {
    let digits = color.strip_prefix('#').unwrap_or(color);
    if digits.len() != 6 {
        return None;
    }
    u32::from_str_radix(digits, 16).ok()
}

/// A `0xRRGGBB` color's channels (`BackdropArtEntry.metadata`'s palette mapping).
pub fn rgb(value: u32) -> Rgb {
    let byte = |shift: u32| u8::try_from(value >> shift & 0xFF).unwrap_or(0);
    Rgb { r: byte(16), g: byte(8), b: byte(0) }
}

impl Work {
    /// Whether the quiet side is the left one (`quietLeft`).
    pub fn quiet_left(&self) -> bool {
        self.quiet == "left"
    }

    /// `metadata.quietZone`.
    pub fn quiet_zone(&self) -> Zone {
        let x = if self.quiet_left() { 0.02 } else { 0.56 };
        Zone { x, y: 0.06, width: 0.42, height: 0.88 }
    }

    /// `metadata.dominantPalette`.
    pub fn palette_rgb(&self) -> Vec<Rgb> {
        self.palette.iter().map(|c| rgb(hex(c).unwrap_or(0))).collect()
    }

    /// `label`: "Title — Artist".
    pub fn label(&self) -> String {
        format!("{} — {}", self.title, self.artist)
    }

    /// `attribution`: title, artist, year, museum and "Public domain", joined with " · ".
    pub fn attribution(&self) -> String {
        [self.title.as_str(), &self.artist, &self.year, &self.museum, "Public domain"].join(" · ")
    }

    /// The part of the image the window shows when the picture is not placed: the painting of a
    /// side-framed work, else the whole image.
    pub fn work_rect(&self) -> [f64; 4] {
        self.work.unwrap_or([0.0, 0.0, 1.0, 1.0])
    }

    /// `accentHue`: the most colorful dominant color that reads as a hue, the first of equals.
    pub fn accent_hue(&self) -> Option<Rgb> {
        accent_hue(&self.palette_rgb())
    }
}

/// `BackdropArt.accentHue` on a palette: a color counts when its HSV value is at least
/// [`MINIMUM_ACCENT_VALUE`] and its chroma at least [`MINIMUM_ACCENT_SATURATION`] of that value;
/// the highest chroma wins and of equals the first (Swift `max(by:)` keeps the first).
pub fn accent_hue(palette: &[Rgb]) -> Option<Rgb> {
    let mut best: Option<(Rgb, f64)> = None;
    for &color in palette {
        let channels = [color.r, color.g, color.b].map(|c| f64::from(c) / 255.0);
        let high = channels.iter().copied().fold(f64::MIN, f64::max);
        let low = channels.iter().copied().fold(f64::MAX, f64::min);
        let chroma = high - low;
        if high < MINIMUM_ACCENT_VALUE || chroma < high * MINIMUM_ACCENT_SATURATION {
            continue;
        }
        if best.is_none_or(|(_, top)| top < chroma) {
            best = Some((color, chroma));
        }
    }
    best.map(|(color, _)| color)
}

#[derive(Deserialize)]
struct Manifest {
    works: Vec<Work>,
}

/// Every work, in catalog order (Swift `BackdropArt.allCases`).
pub fn works() -> &'static [Work] {
    static WORKS: OnceLock<Vec<Work>> = OnceLock::new();
    WORKS.get_or_init(|| {
        serde_json::from_str::<Manifest>(MANIFEST).map(|m| m.works).unwrap_or_default()
    })
}

/// The work a raw id names (`BackdropArt(rawValue:)`).
pub fn by_raw(id: &str) -> Option<&'static Work> {
    works().iter().find(|w| w.id == id)
}

/// `BackdropArt(id:)`: a work's id, or a retired id as the work that replaced it.
pub fn named(id: &str) -> Option<&'static Work> {
    by_raw(id).or_else(|| RETIRED_IDS.iter().find(|r| r.0 == id).and_then(|r| by_raw(r.1)))
}

/// Whether `id` is one the catalog dropped (`removedIDs`).
pub fn is_removed(id: &str) -> bool {
    REMOVED_IDS.contains(&id)
}

/// `BackdropCatalog.bundled`: each collection's works in catalog order, collection by collection.
pub fn bundled() -> Vec<&'static Work> {
    COLLECTIONS.iter().flat_map(|c| works().iter().filter(move |w| w.collection == *c)).collect()
}

/// A work as the ops send it: its record and what Swift derives from it.
pub fn describe(work: &Work) -> Value {
    json!({
        "id": work.id,
        "title": work.title,
        "titles": work.titles,
        "artist": work.artist,
        "year": work.year,
        "museum": work.museum,
        "collection": work.collection,
        "collectionTitle": collection_title(&work.collection),
        "source": work.source,
        "license": work.license,
        "sha256": work.sha256,
        "bundled": work.bundled,
        "focal": work.focal,
        "subject": work.subject,
        "work": work.work_rect(),
        "tone": work.tone,
        "palette": work.palette_rgb(),
        "quietLeft": work.quiet_left(),
        "quietZone": work.quiet_zone(),
        "tint": work.tint,
        "darkest": rgb(hex(&work.darkest).unwrap_or(0)),
        "lightest": rgb(hex(&work.lightest).unwrap_or(0)),
        "label": work.label(),
        "attribution": work.attribution(),
        "accentHue": work.accent_hue(),
    })
}

#[derive(Deserialize)]
struct Id {
    id: String,
}

/// Runs the art ops: `artWorks` (every work, catalog order), `artCollections` (each
/// collection's id, title and works in the picker's order), `art` (`{id}`: the work a raw or
/// retired id names, null for none, with `removed` for a dropped id), `accentHue` (`{palette}`).
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "artWorks" => reply(&works().iter().map(describe).collect::<Vec<_>>()),
        "artCollections" => reply(
            &COLLECTIONS
                .iter()
                .map(|c| {
                    let ids: Vec<&str> = works()
                        .iter()
                        .filter(|w| w.collection == *c)
                        .map(|w| w.id.as_str())
                        .collect();
                    json!({"id": c, "title": collection_title(c), "works": ids})
                })
                .collect::<Vec<_>>(),
        ),
        "art" => {
            let r: Id = parse(request)?;
            match named(&r.id) {
                Some(work) => reply(&describe(work)),
                None if is_removed(&r.id) => Ok(json!({"removed": true})),
                None => Ok(Value::Null),
            }
        }
        "accentHue" => {
            #[derive(Deserialize)]
            struct R {
                palette: Vec<Rgb>,
            }
            let r: R = parse(request)?;
            reply(&accent_hue(&r.palette))
        }
        _ => Err(OpError::Unknown),
    }
}
