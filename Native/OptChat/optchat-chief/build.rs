//! Compresses cold bundled text assets into `OUT_DIR` using raw DEFLATE (`flate2`):
//! - `inspector/index.html` (or placeholder when the web bundle was not built) -> `inspector.html.deflate`
//! - 16 built-in skills, 5 built-in toolpacks (`pack.toml` + `SKILL.md`), `toolpacks/gdocs/gdocs`,
//!   `prices.json`, and `routing/turn_models.json` -> one concatenated `bundled_assets.deflate` pool
//!   with span offsets in `bundled_assets.rs`.
//!
//! When `OPTCHAT_REQUIRE_INSPECTOR_PAGE=1` (set by `build-optchat-chief.sh`), a missing
//! `inspector/index.html` fails the build loudly so no release ships the placeholder.

use std::fmt::Write as _;
use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};

use flate2::Compression;
use flate2::read::DeflateDecoder;
use flate2::write::DeflateEncoder;

const PLACEHOLDER: &str = "<!doctype html><meta charset=utf-8><title>Chief Memory Inspector</title>\
<body style=\"font:14px -apple-system,sans-serif;margin:24px\"><p>The inspector bundle was not built \
into this binary (scripts/cmux-next/build-optchat-inspector-web.sh).</p>";

const SKILLS: [(&str, &str); 16] = [
    ("agent-harnesses", "skills/agent-harnesses/SKILL.md"),
    (
        "agent-session-teleport",
        "skills/agent-session-teleport/SKILL.md",
    ),
    (
        "chief-auth-escalation",
        "skills/chief-auth-escalation/SKILL.md",
    ),
    (
        "chief-cloud-machines",
        "skills/chief-cloud-machines/SKILL.md",
    ),
    ("chief-teleport", "skills/chief-teleport/SKILL.md"),
    ("ci-wait", "skills/ci-wait/SKILL.md"),
    ("cmux-adoption", "skills/cmux-adoption/SKILL.md"),
    ("cmux-setup", "skills/cmux-setup/SKILL.md"),
    ("cmux-custom-pane", "skills/cmux-custom-pane/SKILL.md"),
    (
        "cmux-native-pane",
        "../../../skills/cmux-native-pane/SKILL.md",
    ),
    ("cmux-settings", "skills/cmux-settings/SKILL.md"),
    ("cmux-views", "skills/cmux-views/SKILL.md"),
    ("landing", "skills/landing/SKILL.md"),
    ("paid-plans", "skills/paid-plans/SKILL.md"),
    ("send-agents", "skills/send-agents/SKILL.md"),
    ("whats-new", "skills/whats-new/SKILL.md"),
];

const TOOLPACKS: [(&str, &str, &str); 5] = [
    (
        "browser",
        "toolpacks/browser/pack.toml",
        "toolpacks/browser/SKILL.md",
    ),
    (
        "cmux",
        "toolpacks/cmux/pack.toml",
        "toolpacks/cmux/SKILL.md",
    ),
    (
        "gdocs",
        "toolpacks/gdocs/pack.toml",
        "toolpacks/gdocs/SKILL.md",
    ),
    (
        "github",
        "toolpacks/github/pack.toml",
        "toolpacks/github/SKILL.md",
    ),
    (
        "vercel",
        "toolpacks/vercel/pack.toml",
        "toolpacks/vercel/SKILL.md",
    ),
];

const TOOLPACK_SCRIPTS: [(&str, &str, &str); 1] = [("gdocs", "gdocs", "toolpacks/gdocs/gdocs")];

const PRICES_PATH: &str = "../../../cmux-tui/crates/acpmux/src/pricing/prices.json";
const TURN_MODELS_PATH: &str = "routing/turn_models.json";

fn deflate_and_verify(label: &str, raw: &[u8]) -> Vec<u8> {
    let mut encoder = DeflateEncoder::new(Vec::new(), Compression::best());
    encoder
        .write_all(raw)
        .unwrap_or_else(|e| panic!("deflate {label}: {e}"));
    let packed = encoder
        .finish()
        .unwrap_or_else(|e| panic!("finish deflate {label}: {e}"));
    let mut verify = Vec::with_capacity(raw.len());
    DeflateDecoder::new(packed.as_slice())
        .read_to_end(&mut verify)
        .unwrap_or_else(|e| panic!("verify inflate {label}: {e}"));
    assert_eq!(verify, raw, "{label}: round-trip inflate mismatch");
    packed
}

fn write_if_changed(path: &Path, bytes: &[u8]) {
    if std::fs::read(path).ok().as_deref() != Some(bytes) {
        std::fs::write(path, bytes).unwrap_or_else(|e| panic!("write {}: {e}", path.display()));
    }
}

fn read_asset(manifest_dir: &Path, rel: &str) -> String {
    println!("cargo:rerun-if-changed={rel}");
    let path = manifest_dir.join(rel);
    std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()))
}

fn push_span(pool: &mut String, text: &str) -> (usize, usize) {
    let start = pool.len();
    pool.push_str(text);
    (start, pool.len())
}

fn main() {
    let manifest_dir =
        PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"));
    let out_dir = PathBuf::from(std::env::var("OUT_DIR").expect("cargo sets OUT_DIR"));

    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=inspector/index.html");
    println!("cargo:rerun-if-env-changed=OPTCHAT_REQUIRE_INSPECTOR_PAGE");
    println!("cargo::rustc-check-cfg=cfg(optchat_inspector_placeholder)");

    // 1. Inspector page (separate blob so it is never inflated unless Inspector opens).
    let page_path = manifest_dir.join("inspector").join("index.html");
    let inspector_raw = match std::fs::read(&page_path) {
        Ok(bytes) => bytes,
        Err(error) => {
            if std::env::var("OPTCHAT_REQUIRE_INSPECTOR_PAGE").as_deref() == Ok("1") {
                panic!(
                    "the memory inspector page {} is missing ({error}); run scripts/cmux-next/build-web-bundles.sh \
                     (or build-optchat-inspector-web.sh) before an app or brain build",
                    page_path.display()
                );
            }
            println!(
                "cargo:warning=optchat-chief: {} is missing; the inspector serves a placeholder page",
                page_path.display()
            );
            println!("cargo:rustc-cfg=optchat_inspector_placeholder");
            PLACEHOLDER.as_bytes().to_vec()
        }
    };
    let inspector_packed = deflate_and_verify("inspector.html", &inspector_raw);
    write_if_changed(&out_dir.join("inspector.html.deflate"), &inspector_packed);

    // 2. Cold bundled assets pool (skills, toolpacks, scripts, pricing, routing).
    let mut pool = String::new();
    let mut skill_spans = Vec::with_capacity(SKILLS.len());
    for (name, rel) in SKILLS {
        let text = read_asset(&manifest_dir, rel);
        skill_spans.push((name, push_span(&mut pool, &text)));
    }
    let mut toolpack_spans = Vec::with_capacity(TOOLPACKS.len());
    for (name, toml_rel, skill_rel) in TOOLPACKS {
        let toml_text = read_asset(&manifest_dir, toml_rel);
        let skill_text = read_asset(&manifest_dir, skill_rel);
        toolpack_spans.push((
            name,
            push_span(&mut pool, &toml_text),
            push_span(&mut pool, &skill_text),
        ));
    }
    let mut script_spans = Vec::with_capacity(TOOLPACK_SCRIPTS.len());
    for (pack, file, rel) in TOOLPACK_SCRIPTS {
        let text = read_asset(&manifest_dir, rel);
        script_spans.push((pack, file, push_span(&mut pool, &text)));
    }
    let prices_text = read_asset(&manifest_dir, PRICES_PATH);
    let prices_span = push_span(&mut pool, &prices_text);
    let turn_models_text = read_asset(&manifest_dir, TURN_MODELS_PATH);
    let turn_models_span = push_span(&mut pool, &turn_models_text);

    let pool_packed = deflate_and_verify("bundled_assets", pool.as_bytes());
    write_if_changed(&out_dir.join("bundled_assets.deflate"), &pool_packed);

    let mut rs = String::new();
    let _ = writeln!(
        rs,
        "pub(crate) const INSPECTOR_RAW_LEN: usize = {};",
        inspector_raw.len()
    );
    let _ = writeln!(rs, "pub(crate) const POOL_RAW_LEN: usize = {};", pool.len());
    let _ = writeln!(
        rs,
        "pub(crate) const PRICES_SPAN: (usize, usize) = {prices_span:?};"
    );
    let _ = writeln!(
        rs,
        "pub(crate) const TURN_MODELS_SPAN: Span = {turn_models_span:?};"
    );
    let _ = writeln!(
        rs,
        "pub(crate) const SKILL_SPANS: [(&str, Span); {}] = [",
        skill_spans.len()
    );
    for (name, span) in &skill_spans {
        let _ = writeln!(rs, "    ({name:?}, {span:?}),");
    }
    let _ = writeln!(rs, "];");
    let _ = writeln!(
        rs,
        "pub(crate) const TOOLPACK_SPANS: [(&str, Span, Span); {}] = [",
        toolpack_spans.len()
    );
    for (name, toml_span, skill_span) in &toolpack_spans {
        let _ = writeln!(rs, "    ({name:?}, {toml_span:?}, {skill_span:?}),");
    }
    let _ = writeln!(rs, "];");
    let _ = writeln!(
        rs,
        "pub(crate) const SCRIPT_SPANS: [(&str, &str, Span); {}] = [",
        script_spans.len()
    );
    for (pack, file, span) in &script_spans {
        let _ = writeln!(rs, "    ({pack:?}, {file:?}, {span:?}),");
    }
    let _ = writeln!(rs, "];");
    write_if_changed(&out_dir.join("bundled_assets.rs"), rs.as_bytes());
}
