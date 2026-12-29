//! A harness's icon (`config/harness_icon.rs`): profile-aware detection over the pure
//! icon primitives in `acpmux_store::config::harness_icon`.

use super::HarnessProfile;
pub use acpmux_store::config::harness_icon::*;

/// The icon clients draw for harness `id`.
pub fn resolve(
    id: &str,
    display_name: Option<&str>,
    profile: &HarnessProfile,
    family: &str,
    declared: Option<&LoadedIcon>,
) -> IconSpec {
    let none = LoadedIcon::default();
    let declared = declared.unwrap_or(&none);
    match (&declared.value, &declared.image) {
        (Some(IconValue::File(_)), Some((mime, data))) => {
            return IconSpec::Image {
                mime: mime.clone(),
                data: data.clone(),
                source: IconSource::Profile,
            };
        }
        (Some(IconValue::Brand(named)), _) => {
            let brand = exact_brand(named).unwrap_or(named.as_str()).to_owned();
            return IconSpec::Brand { brand, source: IconSource::Profile };
        }
        (Some(IconValue::Glyph(name)), _) => {
            return IconSpec::Glyph { name: name.clone(), source: IconSource::Profile };
        }
        (Some(IconValue::Emoji(text)), _) => {
            return IconSpec::Emoji { text: text.clone(), source: IconSource::Profile };
        }
        (Some(IconValue::Symbol(name)), _) => {
            return IconSpec::Symbol {
                name: name.clone(),
                text: monogram(display_name.filter(|n| !n.trim().is_empty()).unwrap_or(id)),
                hue: hue(id),
                source: IconSource::Profile,
            };
        }
        // A missing or bad file: the profile's diagnostics say so; pick one.
        (Some(IconValue::File(_)), None) | (None, _) => {}
    }
    detected(id, display_name, profile, family)
}

/// The icon a harness gets with no `icon` key.
pub fn detected(
    id: &str,
    display_name: Option<&str>,
    profile: &HarnessProfile,
    family: &str,
) -> IconSpec {
    let brand = |b: &str| b.to_owned();
    // The Chief is the person's own agent, drawn as Home draws a Chief with no
    // picture: the CH monogram (its command, `cmux-tui`, would read as cmux's mark).
    if family == super::CHIEF_FAMILY {
        return IconSpec::Monogram { text: "CH".into(), hue: hue(id), source: IconSource::Family };
    }
    if let Some(b) = crate::chats::brand::brand_for(id) {
        return IconSpec::Brand { brand: brand(b), source: IconSource::Id };
    }
    if let Some(b) =
        program_names(&profile.argv).iter().find_map(|p| crate::chats::brand::brand_for(p))
    {
        return IconSpec::Brand { brand: brand(b), source: IconSource::Command };
    }
    if let Some(b) = crate::chats::brand::brand_for(family) {
        return IconSpec::Brand { brand: brand(b), source: IconSource::Family };
    }
    if profile.kind == super::HarnessKind::Terminal {
        return IconSpec::Glyph { name: "terminal".into(), source: IconSource::Default };
    }
    IconSpec::Monogram {
        text: monogram(display_name.filter(|n| !n.trim().is_empty()).unwrap_or(id)),
        hue: hue(id),
        source: IconSource::Default,
    }
}


#[cfg(all(test, acpmux_tests_rest))]
#[path = "harness_icon_tests.rs"]
mod tests;
