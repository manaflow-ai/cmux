use std::path::Path;

use cmux_customize::Part;

use crate::{GUIDE, GUIDE_DIR, RECIPES, find, guide, shell_quote};

fn reference_guide(dir: &Path) -> String {
    let mut page = GUIDE.inflate();
    for recipe in RECIPES {
        let file = format!("{}.json", recipe.name);
        let path = dir.join(&file).display().to_string();
        page = page
            .replace(&format!("{GUIDE_DIR}/{file}"), &format!("'{}'", path.replace('\'', r"'\''")));
    }
    page.replace(GUIDE_DIR, &dir.display().to_string())
}

#[test]
fn summary_and_parts_match_full_profile_for_every_recipe() {
    for recipe in RECIPES {
        let profile = recipe.profile().expect("shipped recipe parses");
        assert_eq!(recipe.summary(), profile.description, "summary parity for {}", recipe.name);

        let mut expected_parts: Vec<Part> =
            profile.files.keys().map(|path| Part::of(path)).collect();
        if !profile.settings.is_empty() {
            expected_parts.push(Part::Settings);
        }
        expected_parts.sort();
        expected_parts.dedup();
        let expected_names: Vec<&'static str> =
            expected_parts.into_iter().map(Part::name).collect();
        assert_eq!(recipe.parts(), expected_names, "parts parity for {}", recipe.name);
        assert_eq!(find(recipe.name).map(|r| r.name), Some(recipe.name));
    }
    assert!(find("not-a-real-recipe").is_none());
}

#[test]
fn guide_and_shell_quote_match_reference_across_edge_paths() {
    let dirs = [
        "",
        "/",
        "/tmp/cmux/recipes",
        "/tmp/cmux/recipes/",
        "relative/dir",
        "/tmp/has space and 'quotes'; echo hi",
        "/tmp/'''triple'''",
        GUIDE_DIR,
    ];
    for raw in dirs {
        let dir = Path::new(raw);
        assert_eq!(guide(dir), reference_guide(dir), "guide parity for {raw:?}");
        assert_eq!(shell_quote(raw), format!("'{}'", raw.replace('\'', r"'\''")), "quote {raw:?}");
    }
}
