use super::*;

#[derive(Default)]
pub(super) struct ClaudeHooksView {
    pub(super) disable_all_hooks: bool,
    pub(super) enabled_plugins: Vec<(String, bool)>,
    pub(super) hooks: Option<OJson>,
}

/// Streaming reader for Claude settings files: extracts only `disableAllHooks`, `enabledPlugins`,
/// and `hooks`, skipping unrelated top-level keys (env, mcpServers, permissions, etc.).
pub(super) fn read_claude_hooks_view(path: &Path) -> anyhow::Result<Option<ClaudeHooksView>> {
    let text = match fs::read_to_string(path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error).with_context(|| format!("reading {}", path.display())),
    };
    if text.trim().is_empty() {
        return Ok(Some(ClaudeHooksView::default()));
    }
    struct ViewVisitor;
    impl<'de> serde::de::Visitor<'de> for ViewVisitor {
        type Value = ClaudeHooksView;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("any JSON value")
        }
        fn visit_bool<E>(self, _: bool) -> Result<ClaudeHooksView, E> {
            Ok(ClaudeHooksView::default())
        }
        fn visit_i64<E>(self, _: i64) -> Result<ClaudeHooksView, E> {
            Ok(ClaudeHooksView::default())
        }
        fn visit_u64<E>(self, _: u64) -> Result<ClaudeHooksView, E> {
            Ok(ClaudeHooksView::default())
        }
        fn visit_f64<E>(self, _: f64) -> Result<ClaudeHooksView, E> {
            Ok(ClaudeHooksView::default())
        }
        fn visit_str<E>(self, _: &str) -> Result<ClaudeHooksView, E> {
            Ok(ClaudeHooksView::default())
        }
        fn visit_unit<E>(self) -> Result<ClaudeHooksView, E> {
            Ok(ClaudeHooksView::default())
        }
        fn visit_none<E>(self) -> Result<ClaudeHooksView, E> {
            Ok(ClaudeHooksView::default())
        }
        fn visit_seq<A: serde::de::SeqAccess<'de>>(
            self,
            mut seq: A,
        ) -> Result<ClaudeHooksView, A::Error> {
            while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
            Ok(ClaudeHooksView::default())
        }
        fn visit_map<A: serde::de::MapAccess<'de>>(
            self,
            mut map: A,
        ) -> Result<ClaudeHooksView, A::Error> {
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
            let mut view = ClaudeHooksView::default();
            while let Some(BorrowedKey(key)) = map.next_key::<BorrowedKey<'de>>()? {
                match key.as_ref() {
                    "disableAllHooks" => {
                        let val: OJson = map.next_value()?;
                        view.disable_all_hooks = val.as_bool() == Some(true);
                    }
                    "enabledPlugins" => {
                        let val: OJson = map.next_value()?;
                        view.enabled_plugins.clear();
                        if let Some(plugins) = val.as_object() {
                            view.enabled_plugins.reserve(plugins.len());
                            for (name, on) in plugins {
                                view.enabled_plugins
                                    .push((name.clone(), on.as_bool().unwrap_or(false)));
                            }
                        }
                    }
                    "hooks" => {
                        view.hooks = Some(map.next_value()?);
                    }
                    _ => {
                        let _ = map.next_value::<serde::de::IgnoredAny>()?;
                    }
                }
            }
            Ok(view)
        }
    }
    let mut de = serde_json::Deserializer::from_str(&text);
    let view = serde::de::Deserializer::deserialize_any(&mut de, ViewVisitor)
        .and_then(|v| {
            de.end()?;
            Ok(v)
        })
        .with_context(|| format!("parsing {}", path.display()))?;
    Ok(Some(view))
}
