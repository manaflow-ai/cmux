//! The first-party wallpapers, embedded in the binary from `wallpapers/<id>/`
//! (build.rs), so the app gets the set without reading files: each one's
//! manifest, its WGSL and its Metal Shading Language, translated at build
//! time (a program the sandbox refuses fails the build). A motion scene
//! (plans/cmux-next/motion-scenes.md) carries its `scene.json` (or Lottie)
//! bytes and the scene engine's program ([`scene_engine_msl`]). `smoke` and
//! `scene-sample` are test samples: embedded but not shipped.
//!
//! All shader and manifest text is zstd-compressed at build time into
//! `cmux_embed::PackedStr` pools and inflated once on first access.

use std::sync::OnceLock;

/// The test sample's folder; never shipped.
pub const SMOKE_ID: &str = "smoke";
/// The scene test sample's folder (every shape kind once); never shipped.
pub const SCENE_SAMPLE_ID: &str = "scene-sample";
/// The samples: embedded, never shipped.
pub const SAMPLE_IDS: &[&str] = &[SMOKE_ID, SCENE_SAMPLE_ID];

/// One embedded wallpaper folder.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FirstParty {
    /// The folder name (the manifest's `id` must equal it).
    pub folder: &'static str,
    /// `wallpaper.json`.
    pub manifest_json: &'static str,
    /// `wallpaper.wgsl`; for a scene, the engine's ([`scene_engine_source`]).
    pub source: &'static str,
    /// The program translated to Metal Shading Language 2.1 at build time:
    /// `vertex vs_main`, `fragment fs_main`, the Frame uniform at buffer 0.
    /// For a scene, [`scene_engine_msl`].
    pub msl: &'static str,
    /// A scene's file, as the manifest names it: `scene.json`, or the Lottie
    /// file (`crate::scene::load` reads either). `None` for a program wallpaper.
    pub scene_json: Option<&'static str>,
}

impl FirstParty {
    /// Whether the scene engine draws it.
    pub fn is_scene(&self) -> bool {
        self.scene_json.is_some()
    }
}

#[derive(Clone, Copy)]
struct FirstPartySpec {
    folder: &'static str,
    from_samples: bool,
    manifest: (usize, usize),
    /// `None` for scene wallpapers, which share the scene engine's WGSL/MSL in `SHIPPED_POOL`.
    source: Option<(usize, usize)>,
    msl: Option<(usize, usize)>,
    scene: Option<(usize, usize)>,
}

fn slice_span(pool: &'static str, (start, end): (usize, usize)) -> &'static str {
    pool.get(start..end).unwrap_or("")
}

impl FirstPartySpec {
    fn resolve(self, shipped: &'static str, samples: Option<&'static str>) -> FirstParty {
        let pool = if self.from_samples { samples.unwrap_or("") } else { shipped };
        let source = match self.source {
            Some(span) => slice_span(pool, span),
            None => slice_span(shipped, SCENE_ENGINE_SOURCE_SPAN),
        };
        let msl = match self.msl {
            Some(span) => slice_span(pool, span),
            None => slice_span(shipped, SCENE_ENGINE_MSL_SPAN),
        };
        FirstParty {
            folder: self.folder,
            manifest_json: slice_span(pool, self.manifest),
            source,
            msl,
            scene_json: self.scene.map(|span| slice_span(pool, span)),
        }
    }
}

// `SHIPPED_POOL`, `SAMPLES_POOL`, `SCENE_ENGINE_GLSL_PACKED`,
// `SCENE_ENGINE_SOURCE_SPAN`, `SCENE_ENGINE_MSL_SPAN`, `EMBEDDED_SPECS`,
// and `SHIPPED_SPECS`, sorted by folder name.
include!(concat!(env!("OUT_DIR"), "/first_party.rs"));

/// `wallpapers/scene-engine/engine.wgsl`: the scene engine's WGSL.
pub fn scene_engine_source() -> &'static str {
    slice_span(SHIPPED_POOL.get(), SCENE_ENGINE_SOURCE_SPAN)
}

/// The scene engine in Metal Shading Language 2.1: `vertex vs_main`, `fragment fs_main`;
/// `frame` at buffer 0, `scene` at buffer 1, `scene_image` at texture 0, `scene_sampler` at sampler 0.
pub fn scene_engine_msl() -> &'static str {
    slice_span(SHIPPED_POOL.get(), SCENE_ENGINE_MSL_SPAN)
}

/// The scene engine as a GLSL ES 3.00 fragment shader (the gallery): the `Frame` and `Scene`
/// uniform blocks and one `sampler2D`.
pub fn scene_engine_glsl() -> &'static str {
    SCENE_ENGINE_GLSL_PACKED.get()
}

/// Every folder under `wallpapers/` with a `wallpaper.json`, sorted by name (samples too).
pub fn embedded() -> &'static [FirstParty] {
    static EMBEDDED: OnceLock<Vec<FirstParty>> = OnceLock::new();
    EMBEDDED.get_or_init(|| {
        let shipped = SHIPPED_POOL.get();
        let samples = SAMPLES_POOL.get();
        EMBEDDED_SPECS.iter().map(|spec| spec.resolve(shipped, Some(samples))).collect()
    })
}

/// The shipped set, sorted by folder name: every embedded folder but the samples.
pub fn first_party() -> &'static [FirstParty] {
    static SHIPPED: OnceLock<Vec<FirstParty>> = OnceLock::new();
    SHIPPED.get_or_init(|| {
        let shipped = SHIPPED_POOL.get();
        SHIPPED_SPECS.iter().map(|spec| spec.resolve(shipped, None)).collect()
    })
}

/// The `smoke` sample (tests and the gallery's sanity check).
pub fn smoke() -> Option<&'static FirstParty> {
    embedded().iter().find(|w| w.folder == SMOKE_ID)
}

/// Any embedded folder, samples too (tests and the gallery).
pub fn embedded_by_id(id: &str) -> Option<&'static FirstParty> {
    embedded().iter().find(|w| w.folder == id)
}

/// The shipped wallpaper at `index` in [`first_party`]'s order.
pub fn first_party_at(index: usize) -> Option<&'static FirstParty> {
    first_party().get(index)
}

/// The shipped wallpaper whose folder (id) is `id`.
pub fn first_party_by_id(id: &str) -> Option<&'static FirstParty> {
    first_party().iter().find(|w| w.folder == id)
}

/// `(raw_bytes, packed_bytes)` of the shipped shader & manifest pool, for tests and accounting.
pub fn shipped_pool_sizes() -> (usize, usize) {
    (SHIPPED_POOL.len(), SHIPPED_POOL.packed_len())
}

#[cfg(test)]
#[path = "first_party_tests.rs"]
mod tests;
