use std::collections::BTreeMap;

use super::{PARTICLES_ID, Signer};
use crate::first_party::first_party_by_id;
use crate::manifest::Manifest;

#[test]
fn particles_signer_matches_embedded_first_party_manifest() {
    let particles = first_party_by_id(PARTICLES_ID).expect("particles wallpaper embedded");
    let manifest =
        Manifest::parse(particles.manifest_json.as_bytes()).expect("particles manifest parses");
    let from_embedded = Signer::from_manifest_json(particles.manifest_json.as_bytes())
        .expect("particles manifest json parses");
    let signer = Signer::particles();
    assert_eq!(signer, from_embedded);

    let mut seen = BTreeMap::new();
    for i in 0..300 {
        let g = signer.glyph(&format!("{i:08x}-session-{}", i * 7919));
        seen.insert(g.variant, (g.accent, g.drift));
    }
    let default_speed =
        manifest.params.iter().find(|p| p.name == "speed").map_or(1.0, |p| p.default);
    for v in &manifest.variants {
        let expected_accent = v.accent.as_deref().unwrap_or("#3D7BFF");
        let expected_speed =
            (f64::from(v.params.get("speed").copied().unwrap_or(default_speed)) * 10_000.0).round()
                / 10_000.0;
        assert_eq!(
            seen.get(&v.name),
            Some(&(expected_accent.to_owned(), expected_speed)),
            "variant {} drifted between Manifest and Signer::particles()",
            v.name
        );
    }
}

#[test]
fn reexport_matches_signature_crate() {
    assert_eq!(crate::glyph("a"), cmux_wallpaper_signature::glyph("a"));
    assert_eq!(
        crate::glyph("01a1f1fd-638f-73f4-b295-534adfe6d7cc"),
        cmux_wallpaper_signature::glyph("01a1f1fd-638f-73f4-b295-534adfe6d7cc")
    );
}
