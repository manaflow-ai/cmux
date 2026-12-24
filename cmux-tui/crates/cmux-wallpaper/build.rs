//! Embeds the first-party wallpapers: every `wallpapers/<id>/` folder with a
//! `wallpaper.json` becomes one entry of `$OUT_DIR/first_party.rs` (sorted by
//! folder name): its manifest, its `wallpaper.wgsl`, and the program's Metal
//! Shading Language, translated here by src/program.rs (the same sandbox and
//! translation as the `compile` feature). A first-party program that the
//! sandbox or naga refuses fails the build, so shipped binaries carry Metal
//! source and no shader compiler. `EMBEDDED` has every folder, `SHIPPED`
//! every folder but `smoke` and `scene-sample` (the test samples).
//!
//! All embedded shader and manifest text is zstd-19 compressed at build time
//! into `cmux_embed::PackedStr` pools: `SHIPPED_POOL` packs the shipped
//! wallpapers + scene engine together so zstd deduplicates the shared Metal
//! `Frame`/prelude boilerplate across all shaders (~82% smaller in
//! `libcmux_app_ffi.dylib`), while `SAMPLES_POOL` and `SCENE_ENGINE_GLSL_PACKED`
//! stay separate so `-dead_strip` drops test samples and gallery GLSL from
//! shipped binaries.

use std::fmt::Write as _;
use std::path::Path;

#[allow(dead_code)]
#[path = "src/program.rs"]
mod program;

/// The engine, relative to `wallpapers/`.
const SCENE_ENGINE: &str = "scene-engine/engine.wgsl";
/// zstd level matching `cmux-embed-macros`.
const ZSTD_LEVEL: i32 = 19;

fn fail(message: &str) -> ! {
    println!("cargo::error={message}");
    eprintln!("{message}");
    std::process::exit(1)
}

/// `name`'s size in `wgsl`, laid out by naga.
fn struct_size(wgsl: &str, file: &str, name: &str) -> Option<u32> {
    let Ok(module) = naga::front::wgsl::parse_str(wgsl) else {
        fail(&format!("{file} does not parse"))
    };
    let mut layouter = naga::proc::Layouter::default();
    if layouter.update(module.to_ctx()).is_err() {
        fail(&format!("{file}: no layout for {name}"));
    }
    module
        .types
        .iter()
        .find(|(_, t)| t.name.as_deref() == Some(name))
        .map(|(h, _)| layouter[h].size)
}

/// The prelude's `Frame` is 432 bytes (src/frame.rs packs 108 floats).
fn check_frame_layout() {
    let size = struct_size(program::PRELUDE, "src/prelude.wgsl", "Frame");
    if size != Some(432) {
        fail(&format!("src/prelude.wgsl: Frame is {size:?} bytes, not 432 (src/frame.rs)"));
    }
}

/// The scene prelude's `Scene` is 2048 bytes (src/scene/mod.rs packs 128 rows).
fn check_scene_layout() {
    let text = format!("{}\n{}", program::PRELUDE, program::SCENE_PRELUDE);
    let size = struct_size(&text, "src/scene_prelude.wgsl", "Scene");
    if size != Some(2048) {
        fail(&format!(
            "src/scene_prelude.wgsl: Scene is {size:?} bytes, not 2048 (src/scene/mod.rs)"
        ));
    }
}

/// Writes the text unless the file already holds exactly it, so a rerun that generates the same bytes keeps the
/// file's mtime and an mtime-keyed cache (cargo dep-info, the fleet's restored targets) stays fresh.
fn write_if_changed(path: &Path, text: &str) {
    if std::fs::read(path).is_ok_and(|old| old == text.as_bytes()) {
        return;
    }
    if let Err(e) = std::fs::write(path, text) {
        fail(&format!("cannot write {}: {e}", path.display()));
    }
}

/// The file a scene wallpaper's manifest names (`scene`, else `lottie`), if any.
fn scene_file(manifest: &Path) -> Option<String> {
    let text = std::fs::read_to_string(manifest).ok()?;
    let v: serde_json::Value = serde_json::from_str(&text).ok()?;
    ["scene", "lottie"].iter().find_map(|k| v.get(*k)?.as_str().map(str::to_string))
}

fn read_text(path: &Path) -> String {
    match std::fs::read_to_string(path) {
        Ok(text) => text,
        Err(e) => fail(&format!("cannot read {}: {e}", path.display())),
    }
}

/// Concatenated UTF-8 string pool with `(start, end)` spans.
struct StringPool {
    buf: String,
}

impl StringPool {
    fn new() -> Self {
        Self { buf: String::new() }
    }

    fn push(&mut self, text: &str) -> (usize, usize) {
        let start = self.buf.len();
        self.buf.push_str(text);
        (start, self.buf.len())
    }

    /// Emits a `static <name>: cmux_embed::PackedStr = ...;` holding the zstd-19 compressed pool.
    /// Encoded inline as a byte-string literal (no absolute `$OUT_DIR` path) so warm compile
    /// caches stay identical across worktrees.
    fn emit_static(&self, out: &mut String, vis: &str, name: &str) {
        let raw = self.buf.as_bytes();
        let packed = match zstd::bulk::compress(raw, ZSTD_LEVEL) {
            Ok(bytes) => bytes,
            Err(e) => fail(&format!("cannot compress {name}: {e}")),
        };
        let check = match zstd::bulk::decompress(&packed, raw.len()) {
            Ok(bytes) => bytes,
            Err(e) => fail(&format!("cannot verify {name}: {e}")),
        };
        if check != raw {
            fail(&format!("{name}: decompressed bytes differ from input"));
        }
        let mut lit = String::with_capacity(packed.len() * 4 + 4);
        lit.push_str("b\"");
        for &b in &packed {
            match b {
                b'\\' => lit.push_str("\\\\"),
                b'"' => lit.push_str("\\\""),
                0x20..=0x7E => lit.push(b as char),
                _ => {
                    let _ = write!(lit, "\\x{b:02x}");
                }
            }
        }
        lit.push('"');
        let _ = writeln!(
            out,
            "{vis}static {name}: cmux_embed::PackedStr = cmux_embed::PackedStr::__new({lit}, {});",
            raw.len()
        );
    }
}

fn fmt_opt_span(span: Option<(usize, usize)>) -> String {
    match span {
        Some((a, b)) => format!("Some(({a}, {b}))"),
        None => "None".to_owned(),
    }
}

fn emit_spec(
    out: &mut String,
    folder: &str,
    from_samples: bool,
    manifest: (usize, usize),
    source: Option<(usize, usize)>,
    msl: Option<(usize, usize)>,
    scene: Option<(usize, usize)>,
) {
    let source_str = fmt_opt_span(source);
    let msl_str = fmt_opt_span(msl);
    let scene_str = fmt_opt_span(scene);
    let _ = writeln!(
        out,
        "    FirstPartySpec {{ folder: {folder:?}, from_samples: {from_samples}, manifest: {manifest:?}, source: {source_str}, msl: {msl_str}, scene: {scene_str} }},"
    );
}

fn main() {
    // Read at run time, not with env!(): fleet Macs share one cargo target folder across checkouts, so a build
    // script compiled for another (since deleted) tree would otherwise look for wallpapers/ there (cmux25, step
    // 6f3eb2bc: "wallpapers/scene-engine/engine.wgsl: missing").
    let here = std::env::var("CARGO_MANIFEST_DIR")
        .unwrap_or_else(|_| fail("CARGO_MANIFEST_DIR is not set"));
    let here = Path::new(&here);
    let root = here.join("wallpapers");
    // Package-relative paths so warm targets reused across worktrees/slots stay fresh.
    println!("cargo:rerun-if-changed=wallpapers");
    for f in ["src/program.rs", "src/prelude.wgsl", "src/scene_prelude.wgsl", "src/epilogue.wgsl"] {
        println!("cargo:rerun-if-changed={f}");
    }
    check_frame_layout();
    check_scene_layout();
    let out_dir = std::env::var("OUT_DIR").unwrap_or_default();
    let out_dir = Path::new(&out_dir);

    // The scene engine, once.
    let engine_path = root.join(SCENE_ENGINE);
    println!("cargo:rerun-if-changed=wallpapers/{SCENE_ENGINE}");
    let Ok(engine_source) = std::fs::read_to_string(&engine_path) else {
        fail(&format!("wallpapers/{SCENE_ENGINE}: missing"))
    };
    let engine = match program::compile_scene_engine(&engine_source) {
        Ok(c) => c,
        Err(e) => fail(&format!("wallpapers/{SCENE_ENGINE}:{e}")),
    };

    let mut shipped_pool = StringPool::new();
    let mut samples_pool = StringPool::new();
    let mut glsl_pool = StringPool::new();

    let engine_source_span = shipped_pool.push(&engine_source);
    let engine_msl_span = shipped_pool.push(&engine.msl);
    let _ = glsl_pool.push(&engine.glsl);

    let mut folders: Vec<_> = std::fs::read_dir(&root)
        .map(|entries| {
            entries
                .filter_map(Result::ok)
                .map(|e| e.path())
                .filter(|p| p.join("wallpaper.json").is_file())
                .collect()
        })
        .unwrap_or_default();
    folders.sort();
    let mut embedded_specs = String::new();
    let mut shipped_specs = String::new();
    for dir in folders {
        let Some(folder) = dir.file_name().and_then(|n| n.to_str()) else { continue };
        let manifest = dir.join("wallpaper.json");
        println!("cargo:rerun-if-changed=wallpapers/{folder}");
        println!("cargo:rerun-if-changed=wallpapers/{folder}/wallpaper.json");
        let is_sample = folder == "smoke" || folder == "scene-sample";
        let manifest_text = read_text(&manifest);
        let pool = if is_sample { &mut samples_pool } else { &mut shipped_pool };
        let manifest_span = pool.push(&manifest_text);

        let (source_span, msl_span, scene_span) = if let Some(file) = scene_file(&manifest) {
            // A scene: its file's bytes, drawn by the engine.
            let scene_path = dir.join(&file);
            println!("cargo:rerun-if-changed=wallpapers/{folder}/{file}");
            if !scene_path.is_file() {
                fail(&format!("wallpapers/{folder}: no {file}"));
            }
            let scene_text = read_text(&scene_path);
            let scene_span = pool.push(&scene_text);
            // Scene wallpapers reuse the shared engine WGSL/MSL from `SHIPPED_POOL` (`None` spans).
            (None, None, Some(scene_span))
        } else {
            let program_path = dir.join("wallpaper.wgsl");
            println!("cargo:rerun-if-changed=wallpapers/{folder}/wallpaper.wgsl");
            let Ok(source) = std::fs::read_to_string(&program_path) else {
                fail(&format!("wallpapers/{folder}: no wallpaper.wgsl"))
            };
            let compiled = match program::compile(&source) {
                Ok(c) => c,
                Err(e) => fail(&format!("wallpapers/{folder}/wallpaper.wgsl:{e}")),
            };
            let source_span = pool.push(&source);
            let msl_span = pool.push(&compiled.msl);
            (Some(source_span), Some(msl_span), None)
        };
        emit_spec(
            &mut embedded_specs,
            folder,
            is_sample,
            manifest_span,
            source_span,
            msl_span,
            scene_span,
        );
        if !is_sample {
            emit_spec(
                &mut shipped_specs,
                folder,
                false,
                manifest_span,
                source_span,
                msl_span,
                scene_span,
            );
        }
    }

    let mut out = String::new();
    shipped_pool.emit_static(&mut out, "", "SHIPPED_POOL");
    samples_pool.emit_static(&mut out, "", "SAMPLES_POOL");
    glsl_pool.emit_static(&mut out, "", "SCENE_ENGINE_GLSL_PACKED");
    let _ =
        writeln!(out, "const SCENE_ENGINE_SOURCE_SPAN: (usize, usize) = {engine_source_span:?};");
    let _ = writeln!(out, "const SCENE_ENGINE_MSL_SPAN: (usize, usize) = {engine_msl_span:?};");
    let _ = writeln!(out, "const EMBEDDED_SPECS: &[FirstPartySpec] = &[\n{embedded_specs}];");
    let _ = writeln!(out, "const SHIPPED_SPECS: &[FirstPartySpec] = &[\n{shipped_specs}];");
    write_if_changed(&out_dir.join("first_party.rs"), &out);
}
