use std::path::Path;

use super::claude::Switches;

/// Streaming reader for settings.json switch keys only, skipping unrelated top-level sections.
pub(super) fn read_settings_switches(path: &Path, out: &mut Switches, problems: &mut Vec<String>) {
    let Ok(text) = std::fs::read_to_string(path) else { return };
    struct SwitchVisitor<'a>(&'a mut Switches);
    impl<'de> serde::de::Visitor<'de> for SwitchVisitor<'_> {
        type Value = ();
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("any JSON value")
        }
        fn visit_bool<E>(self, _: bool) -> Result<(), E> {
            Ok(())
        }
        fn visit_i64<E>(self, _: i64) -> Result<(), E> {
            Ok(())
        }
        fn visit_u64<E>(self, _: u64) -> Result<(), E> {
            Ok(())
        }
        fn visit_f64<E>(self, _: f64) -> Result<(), E> {
            Ok(())
        }
        fn visit_str<E>(self, _: &str) -> Result<(), E> {
            Ok(())
        }
        fn visit_unit<E>(self) -> Result<(), E> {
            Ok(())
        }
        fn visit_none<E>(self) -> Result<(), E> {
            Ok(())
        }
        fn visit_seq<A: serde::de::SeqAccess<'de>>(self, mut seq: A) -> Result<(), A::Error> {
            while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
            Ok(())
        }
        fn visit_map<A: serde::de::MapAccess<'de>>(self, mut map: A) -> Result<(), A::Error> {
            struct StrListVisitor;
            impl<'de> serde::de::Visitor<'de> for StrListVisitor {
                type Value = Vec<String>;
                fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                    f.write_str("any JSON value")
                }
                fn visit_bool<E>(self, _: bool) -> Result<Vec<String>, E> {
                    Ok(Vec::new())
                }
                fn visit_i64<E>(self, _: i64) -> Result<Vec<String>, E> {
                    Ok(Vec::new())
                }
                fn visit_u64<E>(self, _: u64) -> Result<Vec<String>, E> {
                    Ok(Vec::new())
                }
                fn visit_f64<E>(self, _: f64) -> Result<Vec<String>, E> {
                    Ok(Vec::new())
                }
                fn visit_str<E>(self, _: &str) -> Result<Vec<String>, E> {
                    Ok(Vec::new())
                }
                fn visit_unit<E>(self) -> Result<Vec<String>, E> {
                    Ok(Vec::new())
                }
                fn visit_none<E>(self) -> Result<Vec<String>, E> {
                    Ok(Vec::new())
                }
                fn visit_map<M: serde::de::MapAccess<'de>>(
                    self,
                    mut m: M,
                ) -> Result<Vec<String>, M::Error> {
                    while m.next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?.is_some()
                    {
                    }
                    Ok(Vec::new())
                }
                fn visit_seq<S: serde::de::SeqAccess<'de>>(
                    self,
                    mut s: S,
                ) -> Result<Vec<String>, S::Error> {
                    let mut list = Vec::new();
                    struct OptStr;
                    impl<'de> serde::de::DeserializeSeed<'de> for OptStr {
                        type Value = Option<String>;
                        fn deserialize<D: serde::de::Deserializer<'de>>(
                            self,
                            d: D,
                        ) -> Result<Self::Value, D::Error> {
                            struct V;
                            impl<'de> serde::de::Visitor<'de> for V {
                                type Value = Option<String>;
                                fn expecting(
                                    &self,
                                    f: &mut std::fmt::Formatter<'_>,
                                ) -> std::fmt::Result {
                                    f.write_str("any JSON value")
                                }
                                fn visit_str<E>(self, v: &str) -> Result<Option<String>, E> {
                                    Ok(Some(v.to_owned()))
                                }
                                fn visit_string<E>(self, v: String) -> Result<Option<String>, E> {
                                    Ok(Some(v))
                                }
                                fn visit_bool<E>(self, _: bool) -> Result<Option<String>, E> {
                                    Ok(None)
                                }
                                fn visit_i64<E>(self, _: i64) -> Result<Option<String>, E> {
                                    Ok(None)
                                }
                                fn visit_u64<E>(self, _: u64) -> Result<Option<String>, E> {
                                    Ok(None)
                                }
                                fn visit_f64<E>(self, _: f64) -> Result<Option<String>, E> {
                                    Ok(None)
                                }
                                fn visit_unit<E>(self) -> Result<Option<String>, E> {
                                    Ok(None)
                                }
                                fn visit_none<E>(self) -> Result<Option<String>, E> {
                                    Ok(None)
                                }
                                fn visit_seq<A: serde::de::SeqAccess<'de>>(
                                    self,
                                    mut a: A,
                                ) -> Result<Option<String>, A::Error>
                                {
                                    while a.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                                    Ok(None)
                                }
                                fn visit_map<A: serde::de::MapAccess<'de>>(
                                    self,
                                    mut a: A,
                                ) -> Result<Option<String>, A::Error>
                                {
                                    while a
                                        .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>(
                                        )?
                                        .is_some()
                                    {}
                                    Ok(None)
                                }
                            }
                            d.deserialize_any(V)
                        }
                    }
                    while let Some(item) = s.next_element_seed(OptStr)? {
                        if let Some(val) = item {
                            list.push(val);
                        }
                    }
                    Ok(list)
                }
            }
            struct StrListSeed;
            impl<'de> serde::de::DeserializeSeed<'de> for StrListSeed {
                type Value = Vec<String>;
                fn deserialize<D: serde::de::Deserializer<'de>>(
                    self,
                    d: D,
                ) -> Result<Vec<String>, D::Error> {
                    d.deserialize_any(StrListVisitor)
                }
            }
            struct OptBoolSeed;
            impl<'de> serde::de::DeserializeSeed<'de> for OptBoolSeed {
                type Value = Option<bool>;
                fn deserialize<D: serde::de::Deserializer<'de>>(
                    self,
                    d: D,
                ) -> Result<Option<bool>, D::Error> {
                    struct V;
                    impl<'de> serde::de::Visitor<'de> for V {
                        type Value = Option<bool>;
                        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                            f.write_str("any JSON value")
                        }
                        fn visit_bool<E>(self, v: bool) -> Result<Option<bool>, E> {
                            Ok(Some(v))
                        }
                        fn visit_i64<E>(self, _: i64) -> Result<Option<bool>, E> {
                            Ok(None)
                        }
                        fn visit_u64<E>(self, _: u64) -> Result<Option<bool>, E> {
                            Ok(None)
                        }
                        fn visit_f64<E>(self, _: f64) -> Result<Option<bool>, E> {
                            Ok(None)
                        }
                        fn visit_str<E>(self, _: &str) -> Result<Option<bool>, E> {
                            Ok(None)
                        }
                        fn visit_unit<E>(self) -> Result<Option<bool>, E> {
                            Ok(None)
                        }
                        fn visit_none<E>(self) -> Result<Option<bool>, E> {
                            Ok(None)
                        }
                        fn visit_seq<A: serde::de::SeqAccess<'de>>(
                            self,
                            mut a: A,
                        ) -> Result<Option<bool>, A::Error> {
                            while a.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                            Ok(None)
                        }
                        fn visit_map<A: serde::de::MapAccess<'de>>(
                            self,
                            mut a: A,
                        ) -> Result<Option<bool>, A::Error> {
                            while a
                                .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
                                .is_some()
                            {}
                            Ok(None)
                        }
                    }
                    d.deserialize_any(V)
                }
            }
            struct BorrowedKey<'a>(std::borrow::Cow<'a, str>);
            impl<'de> serde::Deserialize<'de> for BorrowedKey<'de> {
                fn deserialize<D: serde::de::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                    struct V;
                    impl<'de> serde::de::Visitor<'de> for V {
                        type Value = BorrowedKey<'de>;
                        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                            f.write_str("a JSON key")
                        }
                        fn visit_borrowed_str<E>(self, v: &'de str) -> Result<Self::Value, E> {
                            Ok(BorrowedKey(std::borrow::Cow::Borrowed(v)))
                        }
                        fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                            Ok(BorrowedKey(std::borrow::Cow::Owned(v.to_owned())))
                        }
                        fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                            Ok(BorrowedKey(std::borrow::Cow::Owned(v)))
                        }
                    }
                    d.deserialize_str(V)
                }
            }
            let mut disabled_json: Option<Vec<String>> = None;
            let mut enabled_json: Option<Vec<String>> = None;
            let mut enable_all: Option<bool> = None;
            while let Some(BorrowedKey(key)) = map.next_key::<BorrowedKey<'de>>()? {
                match key.as_ref() {
                    "disabledMcpjsonServers" => {
                        disabled_json = Some(map.next_value_seed(StrListSeed)?);
                    }
                    "enabledMcpjsonServers" => {
                        enabled_json = Some(map.next_value_seed(StrListSeed)?);
                    }
                    "enableAllProjectMcpServers" => {
                        enable_all = map.next_value_seed(OptBoolSeed)?;
                    }
                    _ => {
                        let _ = map.next_value::<serde::de::IgnoredAny>()?;
                    }
                }
            }
            if let Some(items) = disabled_json {
                self.0.disabled_json.extend(items);
            }
            if let Some(items) = enabled_json {
                self.0.enabled_json.extend(items);
            }
            self.0.enable_all |= enable_all.unwrap_or(false);
            Ok(())
        }
    }
    let mut file_switches = Switches::default();
    let mut de = serde_json::Deserializer::from_str(&text);
    let parsed =
        serde::de::Deserializer::deserialize_any(&mut de, SwitchVisitor(&mut file_switches))
            .and_then(|()| de.end());
    match parsed {
        Ok(()) => {
            out.disabled_json.extend(file_switches.disabled_json);
            out.enabled_json.extend(file_switches.enabled_json);
            out.enable_all |= file_switches.enable_all;
        }
        Err(error) => {
            problems.push(format!("{}: {error}", path.display()));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trailing_text_discards_settings_switches() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("settings.json");
        std::fs::write(
            &path,
            r#"{"enableAllProjectMcpServers":true,"enabledMcpjsonServers":["a"],"disabledMcpjsonServers":["b"]} // comment"#,
        )
        .expect("write");
        let mut out = Switches::default();
        let mut problems = Vec::new();
        read_settings_switches(&path, &mut out, &mut problems);
        assert_eq!(problems.len(), 1, "expected parse problem for trailing text");
        assert!(!out.enable_all);
        assert!(out.enabled_json.is_empty());
        assert!(out.disabled_json.is_empty());
    }
}
