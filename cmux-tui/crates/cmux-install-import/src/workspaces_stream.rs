//! Lenient zero-DOM streaming deserialization for [`super::read`].
//!
//! Skips every unknown field in `launch-snapshot.json` via `IgnoredAny` without allocating a
//! `serde_json::Value` DOM, while ignoring mistyped fields identically to `Value::as_*`.

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::marker::PhantomData;

use serde::Deserialize;
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::Value;

use super::{
    Screen, Workspace, chats_note, find_pane, first_cwd, leaf_value, normalize_panes, side_by_side,
    split_value,
};

macro_rules! ignore_primitives {
    ($ret:expr; $($name:ident($ty:ty)),* $(,)?) => {
        $(fn $name<E>(self, _: $ty) -> Result<Self::Value, E> { Ok($ret) })*
    };
}

macro_rules! ignore_containers {
    ($ret:expr) => {
        fn visit_unit<E>(self) -> Result<Self::Value, E> {
            Ok($ret)
        }
        fn visit_none<E>(self) -> Result<Self::Value, E> {
            Ok($ret)
        }
        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok($ret)
        }
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
            Ok($ret)
        }
    };
}

#[derive(Default)]
struct OptStr(Option<String>);

impl<'de> Deserialize<'de> for OptStr {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptStr;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(OptStr((!v.is_empty()).then(|| v.to_owned())))
            }
            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(OptStr((!v.is_empty()).then_some(v)))
            }
            ignore_primitives!(OptStr(None); visit_bool(bool), visit_i64(i64), visit_u64(u64), visit_f64(f64));
            ignore_containers!(OptStr(None));
        }
        d.deserialize_any(V)
    }
}

#[derive(Default)]
struct OptBool(Option<bool>);

impl<'de> Deserialize<'de> for OptBool {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptBool;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_bool<E>(self, v: bool) -> Result<Self::Value, E> {
                Ok(OptBool(Some(v)))
            }
            ignore_primitives!(OptBool(None); visit_i64(i64), visit_u64(u64), visit_f64(f64), visit_str(&str));
            ignore_containers!(OptBool(None));
        }
        d.deserialize_any(V)
    }
}

#[derive(Default)]
struct OptU64(Option<u64>);

impl<'de> Deserialize<'de> for OptU64 {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptU64;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(OptU64(Some(v)))
            }
            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(OptU64(u64::try_from(v).ok()))
            }
            ignore_primitives!(OptU64(None); visit_f64(f64), visit_bool(bool), visit_str(&str));
            ignore_containers!(OptU64(None));
        }
        d.deserialize_any(V)
    }
}

#[derive(Default)]
struct OptF64(Option<f64>);

impl<'de> Deserialize<'de> for OptF64 {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptF64;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_f64<E>(self, v: f64) -> Result<Self::Value, E> {
                Ok(OptF64(Some(v)))
            }
            #[allow(clippy::cast_precision_loss, reason = "matches serde_json::Value::as_f64")]
            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(OptF64(Some(v as f64)))
            }
            #[allow(clippy::cast_precision_loss, reason = "matches serde_json::Value::as_f64")]
            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(OptF64(Some(v as f64)))
            }
            ignore_primitives!(OptF64(None); visit_bool(bool), visit_str(&str));
            ignore_containers!(OptF64(None));
        }
        d.deserialize_any(V)
    }
}

#[derive(Default)]
struct NonNullFlag(bool);

impl<'de> Deserialize<'de> for NonNullFlag {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = NonNullFlag;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(NonNullFlag(false))
            }
            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(NonNullFlag(false))
            }
            ignore_primitives!(NonNullFlag(true); visit_bool(bool), visit_i64(i64), visit_u64(u64), visit_f64(f64), visit_str(&str));
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(NonNullFlag(true))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(NonNullFlag(true))
            }
        }
        d.deserialize_any(V)
    }
}

struct LenientVec<T>(Vec<T>);

impl<T> Default for LenientVec<T> {
    fn default() -> Self {
        Self(Vec::new())
    }
}

impl<'de, T: Deserialize<'de>> Deserialize<'de> for LenientVec<T> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V<T>(PhantomData<T>);
        impl<'de, T: Deserialize<'de>> Visitor<'de> for V<T> {
            type Value = LenientVec<T>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::with_capacity(seq.size_hint().unwrap_or(0));
                while let Some(item) = seq.next_element::<T>()? {
                    out.push(item);
                }
                Ok(LenientVec(out))
            }
            ignore_primitives!(LenientVec(Vec::new()); visit_bool(bool), visit_i64(i64), visit_u64(u64), visit_f64(f64), visit_str(&str));
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(LenientVec(Vec::new()))
            }
            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(LenientVec(Vec::new()))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(LenientVec(Vec::new()))
            }
        }
        d.deserialize_any(V(PhantomData))
    }
}

struct OptObj<T>(Option<T>);

impl<T> Default for OptObj<T> {
    fn default() -> Self {
        Self(None)
    }
}

impl<'de, T: Deserialize<'de>> Deserialize<'de> for OptObj<T> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V<T>(PhantomData<T>);
        impl<'de, T: Deserialize<'de>> Visitor<'de> for V<T> {
            type Value = OptObj<T>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
                let value = T::deserialize(de::value::MapAccessDeserializer::new(map))?;
                Ok(OptObj(Some(value)))
            }
            ignore_primitives!(OptObj(None); visit_bool(bool), visit_i64(i64), visit_u64(u64), visit_f64(f64), visit_str(&str));
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(OptObj(None))
            }
            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(OptObj(None))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(OptObj(None))
            }
        }
        d.deserialize_any(V(PhantomData))
    }
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct RawRootInner {
    personal: OptObj<RawPersonal>,
    tree: OptObj<RawTree>,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct RawPersonal {
    groups: LenientVec<OptObj<RawGroup>>,
    workspaces: LenientVec<OptObj<RawPersonalWorkspace>>,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct RawGroup {
    id: OptStr,
    name: OptStr,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct RawPersonalWorkspace {
    workspace_key: OptStr,
    group: OptStr,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct RawTree {
    workspaces: LenientVec<OptObj<RawWorkspace>>,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct RawWorkspace {
    kind: OptStr,
    key: OptStr,
    name: OptStr,
    title: OptStr,
    color: OptStr,
    icon: OptStr,
    pinned: OptBool,
    screens: LenientVec<OptObj<RawScreen>>,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct RawScreen {
    name: OptStr,
    panes: LenientVec<OptObj<RawPane>>,
    columns: LenientVec<OptObj<RawColumn>>,
    layout: OptObj<RawLayout>,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct RawPane {
    id: OptU64,
    tabs: LenientVec<OptObj<RawTab>>,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct RawTab {
    kind: OptStr,
    url: OptStr,
    cwd: OptStr,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct RawColumn {
    dock: NonNullFlag,
    layout: OptObj<RawLayout>,
    width: OptF64,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct RawLayout {
    #[serde(rename = "type")]
    kind: OptStr,
    pane: OptU64,
    dir: OptStr,
    ratio: OptF64,
    a: OptObj<Box<RawLayout>>,
    b: OptObj<Box<RawLayout>>,
}

pub(super) fn from_slice(bytes: &[u8]) -> Option<(Vec<Workspace>, Option<String>)> {
    let raw: OptObj<RawRootInner> = serde_json::from_slice(bytes).ok()?;
    let Some(root) = raw.0 else {
        return Some((Vec::new(), None));
    };
    Some(build_from_raw(root))
}

fn build_from_raw(raw: RawRootInner) -> (Vec<Workspace>, Option<String>) {
    let mut group_names: HashMap<&str, &str> = HashMap::new();
    let mut group_of: HashMap<&str, &str> = HashMap::new();
    if let Some(personal) = &raw.personal.0 {
        group_names.reserve(personal.groups.0.len());
        for group in personal.groups.0.iter().filter_map(|g| g.0.as_ref()) {
            if let (Some(id), Some(name)) = (group.id.0.as_deref(), group.name.0.as_deref()) {
                group_names.insert(id, name);
            }
        }
        group_of.reserve(personal.workspaces.0.len());
        for record in personal.workspaces.0.iter().filter_map(|w| w.0.as_ref()) {
            if let (Some(group), Some(ws_key)) =
                (record.group.0.as_deref(), record.workspace_key.0.as_deref())
                && let Some(&group_name) = group_names.get(group)
            {
                group_of.insert(ws_key, group_name);
            }
        }
    }

    let mut chats = 0usize;
    let Some(tree) = raw.tree.0 else {
        return (Vec::new(), None);
    };
    let mut out = Vec::with_capacity(tree.workspaces.0.len());
    for ws in tree.workspaces.0.into_iter().filter_map(|w| w.0) {
        if matches!(ws.kind.0.as_deref(), Some("home" | "ephemeral")) {
            continue;
        }
        let Some(key) = ws.key.0 else { continue };
        let mut screens = Vec::with_capacity(ws.screens.0.len());
        for screen in ws.screens.0.into_iter().filter_map(|s| s.0) {
            let (built, screen_chats) = build_raw_screen(screen);
            chats = chats.saturating_add(screen_chats);
            if let Some(built) = built {
                screens.push(built);
            }
        }
        if screens.is_empty() {
            continue;
        }
        let name = ws.name.0.or(ws.title.0).unwrap_or_else(|| "Workspace".to_owned());
        let group = group_of.get(key.as_str()).map(|&g| g.to_owned());
        out.push(Workspace {
            key,
            name,
            color: ws.color.0,
            icon: ws.icon.0,
            pinned: ws.pinned.0.unwrap_or(false),
            group,
            screens,
        });
    }
    (out, chats_note(chats))
}

fn build_raw_screen(screen: RawScreen) -> (Option<Screen>, usize) {
    let mut panes: Vec<(u64, &RawPane)> = Vec::with_capacity(screen.panes.0.len());
    for pane in screen.panes.0.iter().filter_map(|p| p.0.as_ref()) {
        if let Some(id) = pane.id.0 {
            panes.push((id, pane));
        }
    }
    normalize_panes(&mut panes);

    let mut chats = 0usize;
    let mut urls: Vec<String> = Vec::new();
    let mut seen_urls: HashSet<&str> = HashSet::new();
    let mut terminals = 0usize;
    for (_, pane) in &panes {
        for tab in pane.tabs.0.iter().filter_map(|t| t.0.as_ref()) {
            match tab.kind.0.as_deref() {
                Some("conversation") => chats = chats.saturating_add(1),
                Some("browser") => {
                    if let Some(url) = tab
                        .url
                        .0
                        .as_deref()
                        .filter(|u| u.starts_with("https://") || u.starts_with("http://"))
                        && seen_urls.insert(url)
                    {
                        urls.push(url.to_owned());
                    }
                }
                Some("pty" | "terminal") => terminals = terminals.saturating_add(1),
                _ => {}
            }
        }
    }

    let mut layouts: Vec<(Value, f64)> = Vec::new();
    for column in screen.columns.0.iter().filter_map(|c| c.0.as_ref()) {
        if column.dock.0 {
            continue;
        }
        let Some(layout) = column.layout.0.as_ref() else { continue };
        let width = column.width.0.unwrap_or(1.0);
        if let Some(built) = build_raw_node(layout, &panes) {
            layouts.push((built, width));
        }
    }
    if layouts.is_empty()
        && let Some(layout) = screen.layout.0.as_ref().and_then(|l| build_raw_node(l, &panes))
    {
        layouts.push((layout, 1.0));
    }
    if terminals == 0 && urls.is_empty() {
        return (None, chats);
    }
    let layout = side_by_side(layouts).unwrap_or_else(|| leaf_value(None));
    let cwd = first_cwd(&layout).map(str::to_owned);
    (Some(Screen { name: screen.name.0, layout, cwd, urls }), chats)
}

fn build_raw_node(layout: &RawLayout, panes: &[(u64, &RawPane)]) -> Option<Value> {
    match layout.kind.0.as_deref()? {
        "leaf" => {
            let pane = layout.pane.0.and_then(|id| find_pane(panes, id)).copied();
            let cwd = pane.and_then(|pane| {
                pane.tabs.0.iter().filter_map(|t| t.0.as_ref()).find_map(|tab| {
                    matches!(tab.kind.0.as_deref(), Some("pty" | "terminal"))
                        .then(|| tab.cwd.0.as_deref())
                        .flatten()
                })
            });
            Some(leaf_value(cwd))
        }
        "split" => {
            let a = build_raw_node(layout.a.0.as_deref()?, panes);
            let b = build_raw_node(layout.b.0.as_deref()?, panes);
            match (a, b) {
                (Some(a), Some(b)) => {
                    let dir = match layout.dir.0.as_deref() {
                        Some("down" | "up" | "vertical") => "down",
                        _ => "right",
                    };
                    let ratio = layout.ratio.0.unwrap_or(0.5).clamp(0.1, 0.9);
                    Some(split_value(dir, ratio, a, b))
                }
                (one, other) => one.or(other),
            }
        }
        _ => None,
    }
}
