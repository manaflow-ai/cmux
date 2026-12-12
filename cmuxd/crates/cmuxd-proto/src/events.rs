use crate::ids::{AgentSessionId, EventSeq, PaneId, ScreenId, TabId, TerminalId, WorkspaceId};
use crate::wire::{AgentKind, SplitDirection, SplitPlacement, TabKind};
use serde::de::Error as DeError;
use serde::ser::SerializeMap;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{Map, Value};

/// Canonical state-change events emitted by `cmuxd-kernel`.
///
/// Kept compact (<= 24 variants) and manually serialized (zero `syn` proc-macro bloat).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KernelEvent {
    WorkspaceCreated {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
        pane_id: PaneId,
        title: String,
        cwd: String,
    },
    WorkspaceFocused {
        workspace_id: WorkspaceId,
    },
    WorkspaceRenamed {
        workspace_id: WorkspaceId,
        title: String,
    },
    WorkspaceClosed {
        workspace_id: WorkspaceId,
    },
    WorkspaceMoved {
        workspace_id: WorkspaceId,
        to_index: usize,
    },
    ScreenCreated {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
        pane_id: PaneId,
        title: String,
    },
    ScreenFocused {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
    },
    PaneSplit {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
        source_pane_id: PaneId,
        new_pane_id: PaneId,
        split_id: u64,
        direction: SplitDirection,
        placement: SplitPlacement,
        ratio_bps: u16,
    },
    SplitResized {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
        split_id: u64,
        ratio_bps: u16,
    },
    PaneFocused {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
        pane_id: PaneId,
    },
    PaneClosed {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
        pane_id: PaneId,
    },
    TabCreated {
        workspace_id: WorkspaceId,
        pane_id: PaneId,
        tab_id: TabId,
        kind: TabKind,
        title: String,
        terminal_id: Option<TerminalId>,
        agent_session_id: Option<AgentSessionId>,
    },
    TabFocused {
        pane_id: PaneId,
        tab_id: TabId,
    },
    TabRenamed {
        tab_id: TabId,
        title: String,
    },
    TabClosed {
        workspace_id: WorkspaceId,
        pane_id: PaneId,
        tab_id: TabId,
    },
    TabReopened {
        workspace_id: WorkspaceId,
        pane_id: PaneId,
        tab_id: TabId,
    },
    TabMoved {
        tab_id: TabId,
        from_pane_id: PaneId,
        to_workspace_id: WorkspaceId,
        to_pane_id: PaneId,
        index: Option<usize>,
    },
    TerminalBound {
        terminal_id: TerminalId,
        tab_id: Option<TabId>,
        cwd: String,
        cols: u16,
        rows: u16,
    },
    TerminalClosed {
        terminal_id: TerminalId,
        exit_code: Option<i32>,
    },
    AgentRegistered {
        session_id: AgentSessionId,
        kind: AgentKind,
        tab_id: Option<TabId>,
        title: String,
        cwd: String,
    },
    AgentStatusChanged {
        session_id: AgentSessionId,
        status: String,
    },
    AgentRenamed {
        session_id: AgentSessionId,
        title: String,
    },
    RoomUpdated {
        room_id: String,
        workspace_id: WorkspaceId,
        members: Vec<String>,
    },
}

impl Serialize for KernelEvent {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(None)?;
        match self {
            Self::WorkspaceCreated {
                workspace_id,
                screen_id,
                pane_id,
                title,
                cwd,
            } => {
                map.serialize_entry("type", "workspace_created")?;
                map.serialize_entry("workspace_id", workspace_id)?;
                map.serialize_entry("screen_id", screen_id)?;
                map.serialize_entry("pane_id", pane_id)?;
                map.serialize_entry("title", title)?;
                map.serialize_entry("cwd", cwd)?;
            }
            Self::WorkspaceFocused { workspace_id } => {
                map.serialize_entry("type", "workspace_focused")?;
                map.serialize_entry("workspace_id", workspace_id)?;
            }
            Self::WorkspaceRenamed {
                workspace_id,
                title,
            } => {
                map.serialize_entry("type", "workspace_renamed")?;
                map.serialize_entry("workspace_id", workspace_id)?;
                map.serialize_entry("title", title)?;
            }
            Self::WorkspaceClosed { workspace_id } => {
                map.serialize_entry("type", "workspace_closed")?;
                map.serialize_entry("workspace_id", workspace_id)?;
            }
            Self::WorkspaceMoved {
                workspace_id,
                to_index,
            } => {
                map.serialize_entry("type", "workspace_moved")?;
                map.serialize_entry("workspace_id", workspace_id)?;
                map.serialize_entry("to_index", to_index)?;
            }
            Self::ScreenCreated {
                workspace_id,
                screen_id,
                pane_id,
                title,
            } => {
                map.serialize_entry("type", "screen_created")?;
                map.serialize_entry("workspace_id", workspace_id)?;
                map.serialize_entry("screen_id", screen_id)?;
                map.serialize_entry("pane_id", pane_id)?;
                map.serialize_entry("title", title)?;
            }
            Self::ScreenFocused {
                workspace_id,
                screen_id,
            } => {
                map.serialize_entry("type", "screen_focused")?;
                map.serialize_entry("workspace_id", workspace_id)?;
                map.serialize_entry("screen_id", screen_id)?;
            }
            Self::PaneSplit {
                workspace_id,
                screen_id,
                source_pane_id,
                new_pane_id,
                split_id,
                direction,
                placement,
                ratio_bps,
            } => {
                map.serialize_entry("type", "pane_split")?;
                map.serialize_entry("workspace_id", workspace_id)?;
                map.serialize_entry("screen_id", screen_id)?;
                map.serialize_entry("source_pane_id", source_pane_id)?;
                map.serialize_entry("new_pane_id", new_pane_id)?;
                map.serialize_entry("split_id", split_id)?;
                map.serialize_entry("direction", direction)?;
                map.serialize_entry("placement", placement)?;
                map.serialize_entry("ratio_bps", ratio_bps)?;
            }
            Self::PaneFocused {
                workspace_id,
                screen_id,
                pane_id,
            } => {
                map.serialize_entry("type", "pane_focused")?;
                map.serialize_entry("workspace_id", workspace_id)?;
                map.serialize_entry("screen_id", screen_id)?;
                map.serialize_entry("pane_id", pane_id)?;
            }
            Self::PaneClosed {
                workspace_id,
                screen_id,
                pane_id,
            } => {
                map.serialize_entry("type", "pane_closed")?;
                map.serialize_entry("workspace_id", workspace_id)?;
                map.serialize_entry("screen_id", screen_id)?;
                map.serialize_entry("pane_id", pane_id)?;
            }
            Self::TabCreated {
                workspace_id,
                pane_id,
                tab_id,
                kind,
                title,
                terminal_id,
                agent_session_id,
            } => {
                map.serialize_entry("type", "tab_created")?;
                map.serialize_entry("workspace_id", workspace_id)?;
                map.serialize_entry("pane_id", pane_id)?;
                map.serialize_entry("tab_id", tab_id)?;
                map.serialize_entry("kind", kind)?;
                map.serialize_entry("title", title)?;
                map.serialize_entry("terminal_id", terminal_id)?;
                map.serialize_entry("agent_session_id", agent_session_id)?;
            }
            Self::TabFocused { pane_id, tab_id } => {
                map.serialize_entry("type", "tab_focused")?;
                map.serialize_entry("pane_id", pane_id)?;
                map.serialize_entry("tab_id", tab_id)?;
            }
            Self::TabRenamed { tab_id, title } => {
                map.serialize_entry("type", "tab_renamed")?;
                map.serialize_entry("tab_id", tab_id)?;
                map.serialize_entry("title", title)?;
            }
            Self::TabClosed {
                workspace_id,
                pane_id,
                tab_id,
            } => {
                map.serialize_entry("type", "tab_closed")?;
                map.serialize_entry("workspace_id", workspace_id)?;
                map.serialize_entry("pane_id", pane_id)?;
                map.serialize_entry("tab_id", tab_id)?;
            }
            Self::TabReopened {
                workspace_id,
                pane_id,
                tab_id,
            } => {
                map.serialize_entry("type", "tab_reopened")?;
                map.serialize_entry("workspace_id", workspace_id)?;
                map.serialize_entry("pane_id", pane_id)?;
                map.serialize_entry("tab_id", tab_id)?;
            }
            Self::TabMoved {
                tab_id,
                from_pane_id,
                to_workspace_id,
                to_pane_id,
                index,
            } => {
                map.serialize_entry("type", "tab_moved")?;
                map.serialize_entry("tab_id", tab_id)?;
                map.serialize_entry("from_pane_id", from_pane_id)?;
                map.serialize_entry("to_workspace_id", to_workspace_id)?;
                map.serialize_entry("to_pane_id", to_pane_id)?;
                if let Some(idx) = index {
                    map.serialize_entry("index", idx)?;
                }
            }
            Self::TerminalBound {
                terminal_id,
                tab_id,
                cwd,
                cols,
                rows,
            } => {
                map.serialize_entry("type", "terminal_bound")?;
                map.serialize_entry("terminal_id", terminal_id)?;
                map.serialize_entry("tab_id", tab_id)?;
                map.serialize_entry("cwd", cwd)?;
                map.serialize_entry("cols", cols)?;
                map.serialize_entry("rows", rows)?;
            }
            Self::TerminalClosed {
                terminal_id,
                exit_code,
            } => {
                map.serialize_entry("type", "terminal_closed")?;
                map.serialize_entry("terminal_id", terminal_id)?;
                map.serialize_entry("exit_code", exit_code)?;
            }
            Self::AgentRegistered {
                session_id,
                kind,
                tab_id,
                title,
                cwd,
            } => {
                map.serialize_entry("type", "agent_registered")?;
                map.serialize_entry("session_id", session_id)?;
                map.serialize_entry("kind", kind)?;
                map.serialize_entry("tab_id", tab_id)?;
                map.serialize_entry("title", title)?;
                map.serialize_entry("cwd", cwd)?;
            }
            Self::AgentStatusChanged { session_id, status } => {
                map.serialize_entry("type", "agent_status_changed")?;
                map.serialize_entry("session_id", session_id)?;
                map.serialize_entry("status", status)?;
            }
            Self::AgentRenamed { session_id, title } => {
                map.serialize_entry("type", "agent_renamed")?;
                map.serialize_entry("session_id", session_id)?;
                map.serialize_entry("title", title)?;
            }
            Self::RoomUpdated {
                room_id,
                workspace_id,
                members,
            } => {
                map.serialize_entry("type", "room_updated")?;
                map.serialize_entry("room_id", room_id)?;
                map.serialize_entry("workspace_id", workspace_id)?;
                map.serialize_entry("members", members)?;
            }
            Self::SplitResized {
                workspace_id,
                screen_id,
                split_id,
                ratio_bps,
            } => {
                map.serialize_entry("type", "split_resized")?;
                map.serialize_entry("workspace_id", workspace_id)?;
                map.serialize_entry("screen_id", screen_id)?;
                map.serialize_entry("split_id", split_id)?;
                map.serialize_entry("ratio_bps", ratio_bps)?;
            }
        }
        map.end()
    }
}

impl<'de> Deserialize<'de> for KernelEvent {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let mut o = Map::<String, Value>::deserialize(deserializer)?;
        let ty = s(&mut o, "type")?;
        match ty.as_str() {
            "workspace_created" => Ok(Self::WorkspaceCreated {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
                screen_id: ScreenId::new(s(&mut o, "screen_id")?),
                pane_id: PaneId::new(s(&mut o, "pane_id")?),
                title: s(&mut o, "title")?,
                cwd: s(&mut o, "cwd")?,
            }),
            "workspace_focused" => Ok(Self::WorkspaceFocused {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
            }),
            "workspace_renamed" => Ok(Self::WorkspaceRenamed {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
                title: s(&mut o, "title")?,
            }),
            "workspace_closed" => Ok(Self::WorkspaceClosed {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
            }),
            "workspace_moved" => Ok(Self::WorkspaceMoved {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
                to_index: de(&mut o, "to_index")?,
            }),
            "screen_created" => Ok(Self::ScreenCreated {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
                screen_id: ScreenId::new(s(&mut o, "screen_id")?),
                pane_id: PaneId::new(s(&mut o, "pane_id")?),
                title: s(&mut o, "title")?,
            }),
            "screen_focused" => Ok(Self::ScreenFocused {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
                screen_id: ScreenId::new(s(&mut o, "screen_id")?),
            }),
            "pane_split" => Ok(Self::PaneSplit {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
                screen_id: ScreenId::new(s(&mut o, "screen_id")?),
                source_pane_id: PaneId::new(s(&mut o, "source_pane_id")?),
                new_pane_id: PaneId::new(s(&mut o, "new_pane_id")?),
                split_id: o.remove("split_id").and_then(|v| v.as_u64()).unwrap_or(0),
                direction: de(&mut o, "direction")?,
                placement: match o.remove("placement") {
                    Some(v) => serde_json::from_value(v).map_err(D::Error::custom)?,
                    None => SplitPlacement::After,
                },
                ratio_bps: u16_f(&mut o, "ratio_bps")?,
            }),
            "pane_focused" => Ok(Self::PaneFocused {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
                screen_id: ScreenId::new(s(&mut o, "screen_id")?),
                pane_id: PaneId::new(s(&mut o, "pane_id")?),
            }),
            "pane_closed" => Ok(Self::PaneClosed {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
                screen_id: ScreenId::new(s(&mut o, "screen_id")?),
                pane_id: PaneId::new(s(&mut o, "pane_id")?),
            }),
            "tab_created" => Ok(Self::TabCreated {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
                pane_id: PaneId::new(s(&mut o, "pane_id")?),
                tab_id: TabId::new(s(&mut o, "tab_id")?),
                kind: de(&mut o, "kind")?,
                title: s(&mut o, "title")?,
                terminal_id: opt_s(&mut o, "terminal_id").map(TerminalId::new),
                agent_session_id: opt_s(&mut o, "agent_session_id").map(AgentSessionId::new),
            }),
            "tab_focused" => Ok(Self::TabFocused {
                pane_id: PaneId::new(s(&mut o, "pane_id")?),
                tab_id: TabId::new(s(&mut o, "tab_id")?),
            }),
            "tab_renamed" => Ok(Self::TabRenamed {
                tab_id: TabId::new(s(&mut o, "tab_id")?),
                title: s(&mut o, "title")?,
            }),
            "tab_closed" => Ok(Self::TabClosed {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
                pane_id: PaneId::new(s(&mut o, "pane_id")?),
                tab_id: TabId::new(s(&mut o, "tab_id")?),
            }),
            "tab_reopened" => Ok(Self::TabReopened {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
                pane_id: PaneId::new(s(&mut o, "pane_id")?),
                tab_id: TabId::new(s(&mut o, "tab_id")?),
            }),
            "terminal_bound" => Ok(Self::TerminalBound {
                terminal_id: TerminalId::new(s(&mut o, "terminal_id")?),
                tab_id: opt_s(&mut o, "tab_id").map(TabId::new),
                cwd: s(&mut o, "cwd")?,
                cols: u16_f(&mut o, "cols")?,
                rows: u16_f(&mut o, "rows")?,
            }),
            "terminal_closed" => Ok(Self::TerminalClosed {
                terminal_id: TerminalId::new(s(&mut o, "terminal_id")?),
                exit_code: o
                    .remove("exit_code")
                    .and_then(|v| v.as_i64())
                    .and_then(|n| i32::try_from(n).ok()),
            }),
            "agent_registered" => Ok(Self::AgentRegistered {
                session_id: AgentSessionId::new(s(&mut o, "session_id")?),
                kind: de(&mut o, "kind")?,
                tab_id: opt_s(&mut o, "tab_id").map(TabId::new),
                title: s(&mut o, "title")?,
                cwd: s(&mut o, "cwd")?,
            }),
            "agent_status_changed" => Ok(Self::AgentStatusChanged {
                session_id: AgentSessionId::new(s(&mut o, "session_id")?),
                status: s(&mut o, "status")?,
            }),
            "agent_renamed" => Ok(Self::AgentRenamed {
                session_id: AgentSessionId::new(s(&mut o, "session_id")?),
                title: s(&mut o, "title")?,
            }),
            "room_updated" => Ok(Self::RoomUpdated {
                room_id: s(&mut o, "room_id")?,
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
                members: de(&mut o, "members")?,
            }),
            "split_resized" => Ok(Self::SplitResized {
                workspace_id: WorkspaceId::new(s(&mut o, "workspace_id")?),
                screen_id: ScreenId::new(s(&mut o, "screen_id")?),
                split_id: de(&mut o, "split_id")?,
                ratio_bps: u16_f(&mut o, "ratio_bps")?,
            }),
            "tab_moved" => Ok(Self::TabMoved {
                tab_id: TabId::new(s(&mut o, "tab_id")?),
                from_pane_id: PaneId::new(s(&mut o, "from_pane_id")?),
                to_workspace_id: WorkspaceId::new(s(&mut o, "to_workspace_id")?),
                to_pane_id: PaneId::new(s(&mut o, "to_pane_id")?),
                index: o
                    .remove("index")
                    .and_then(|v| v.as_u64())
                    .map(|n| n as usize),
            }),
            other => Err(D::Error::custom(format!("unknown KernelEvent `{other}`"))),
        }
    }
}

/// Sequenced, timestamped event record stored in the append-only journal.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EventRecord {
    pub seq: EventSeq,
    pub ts_ms: u64,
    pub event: KernelEvent,
}

impl Serialize for EventRecord {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(3))?;
        map.serialize_entry("seq", &self.seq)?;
        map.serialize_entry("ts_ms", &self.ts_ms)?;
        map.serialize_entry("event", &self.event)?;
        map.end()
    }
}

impl<'de> Deserialize<'de> for EventRecord {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let mut o = Map::<String, Value>::deserialize(deserializer)?;
        let seq = EventSeq(
            o.remove("seq")
                .and_then(|v| v.as_u64())
                .ok_or_else(|| D::Error::missing_field("seq"))?,
        );
        let ts_ms = o
            .remove("ts_ms")
            .and_then(|v| v.as_u64())
            .ok_or_else(|| D::Error::missing_field("ts_ms"))?;
        let event = de(&mut o, "event")?;
        Ok(Self { seq, ts_ms, event })
    }
}

fn s<E: DeError>(o: &mut Map<String, Value>, k: &'static str) -> Result<String, E> {
    match o.remove(k) {
        Some(Value::String(v)) => Ok(v),
        Some(_) => Err(E::custom(format!("field `{k}` must be a string"))),
        None => Err(E::missing_field(k)),
    }
}

fn opt_s(o: &mut Map<String, Value>, k: &'static str) -> Option<String> {
    match o.remove(k) {
        Some(Value::String(v)) => Some(v),
        _ => None,
    }
}

fn u16_f<E: DeError>(o: &mut Map<String, Value>, k: &'static str) -> Result<u16, E> {
    o.remove(k)
        .and_then(|v| v.as_u64())
        .and_then(|n| u16::try_from(n).ok())
        .ok_or_else(|| E::missing_field(k))
}

fn de<T: for<'a> Deserialize<'a>, E: DeError>(
    o: &mut Map<String, Value>,
    k: &'static str,
) -> Result<T, E> {
    let v = o.remove(k).ok_or_else(|| E::missing_field(k))?;
    serde_json::from_value(v).map_err(E::custom)
}
