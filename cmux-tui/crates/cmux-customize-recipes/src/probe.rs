//! Zero-DOM serde probes for extracting recipe summary and touched parts
//! without materializing full `Profile` settings maps or included template files.

use std::borrow::Cow;
use std::fmt;

use cmux_customize::Part;
use serde::de::{self, Deserialize, Deserializer, IgnoredAny, MapAccess, Visitor};

pub(crate) struct StrCheck;

impl<'de> Deserialize<'de> for StrCheck {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct StrCheckVisitor;
        impl Visitor<'_> for StrCheckVisitor {
            type Value = StrCheck;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a string")
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(StrCheck)
            }
        }
        deserializer.deserialize_str(StrCheckVisitor)
    }
}

#[derive(serde::Deserialize)]
pub(crate) struct ProfileSummary {
    #[serde(rename = "cmuxProfile")]
    pub(crate) _version: u32,
    #[serde(rename = "name")]
    pub(crate) _name: StrCheck,
    #[serde(default)]
    pub(crate) description: String,
}

pub(crate) const fn part_bit(part: Part) -> u8 {
    match part {
        Part::Settings => 1 << 0,
        Part::Keybindings => 1 << 1,
        Part::Themes => 1 << 2,
        Part::Views => 1 << 3,
        Part::Styles => 1 << 4,
        Part::Automations => 1 << 5,
    }
}

#[derive(Default)]
pub(crate) struct NonEmptyMap(pub(crate) bool);

impl<'de> Deserialize<'de> for NonEmptyMap {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct NonEmptyMapVisitor;
        impl<'de> Visitor<'de> for NonEmptyMapVisitor {
            type Value = NonEmptyMap;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a map")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut non_empty = false;
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {
                    non_empty = true;
                }
                Ok(NonEmptyMap(non_empty))
            }
        }
        deserializer.deserialize_map(NonEmptyMapVisitor)
    }
}

#[derive(Default)]
pub(crate) struct FilesPartMask(pub(crate) u8);

impl<'de> Deserialize<'de> for FilesPartMask {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct FilesPartMaskVisitor;
        impl<'de> Visitor<'de> for FilesPartMaskVisitor {
            type Value = FilesPartMask;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a map")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut mask = 0u8;
                while let Some((path, _)) = map.next_entry::<Cow<'de, str>, IgnoredAny>()? {
                    mask |= part_bit(Part::of(&path));
                }
                Ok(FilesPartMask(mask))
            }
        }
        deserializer.deserialize_map(FilesPartMaskVisitor)
    }
}

#[derive(serde::Deserialize)]
pub(crate) struct ProfileParts {
    #[serde(rename = "cmuxProfile")]
    pub(crate) _version: u32,
    #[serde(rename = "name")]
    pub(crate) _name: StrCheck,
    #[serde(default)]
    pub(crate) settings: NonEmptyMap,
    #[serde(default)]
    pub(crate) files: FilesPartMask,
}
