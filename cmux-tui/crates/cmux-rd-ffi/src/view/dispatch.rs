//! Single-pass, zero-DOM JSON dispatch for `cmux_rd_view_call`.
//!
//! Uses `json_scan::peek_op` once to identify the op, then deserializes a
//! flat `#[serde(deny_unknown_fields)]` struct directly from `&[u8]` (bypassing
//! `#[serde(tag = "op")]`'s internal `Content` AST) and serializes the result
//! straight into the caller's reusable `Vec<u8>` buffer via `serde_json::to_writer`.

use cmux_rd_proto::{base64_decode, control::Control};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::keyboard::{
    InputEvent, KeyboardMode, KeyboardState, ReleaseChord, ScrollAccumulator, SystemShortcuts,
    TapConditions, TapKey,
};
use super::pane::{LatencyHold, PaneEvent, PaneState};
use super::tab::{TabRecord, TabSource, Target};
use super::transport::{StreamSplitter, SurfaceChange, SurfaceStreams, Transport};
use super::{
    Request, control, cursor, default_true, handshake, keyboard, pane, run, session_ops, tab,
    view_mode,
};

macro_rules! flat_args {
    ($name:ident { $($field:tt)* }) => {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase", deny_unknown_fields)]
        struct $name {
            #[serde(rename = "op")]
            _op: serde::de::IgnoredAny,
            $($field)*
        }
    };
}

#[derive(Deserialize)]
struct OpOnly {
    #[serde(rename = "op")]
    _op: serde::de::IgnoredAny,
}
flat_args!(KeyboardRouteArgs {
    key_code: u16,
    #[serde(default)]
    modifiers: u64,
    #[serde(default)]
    mode: KeyboardMode,
    #[serde(default)]
    send_system_shortcuts: bool,
    #[serde(default = "default_true")]
    input_source_is_ascii_capable: bool,
    #[serde(default)]
    release_chord: ReleaseChord,
    #[serde(default)]
    is_local_shortcut: bool,
});
flat_args!(KeyModArgs {
    key_code: u16,
    #[serde(default)]
    modifiers: u64,
});
flat_args!(SendsAsTextArgs {
    #[serde(default)]
    characters: Option<String>,
    #[serde(default)]
    layout_characters: Option<String>,
    #[serde(default)]
    modifiers: u64,
});
flat_args!(ReleaseChordArgs {
    #[serde(default)]
    release_chord: ReleaseChord,
    key_code: u16,
    #[serde(default)]
    modifiers: u64,
});
flat_args!(KeyCodeArgs { key_code: u16 });
flat_args!(UsageArgs { usage: u32 });
flat_args!(KeyDownArgs {
    #[serde(default)]
    state: KeyboardState,
    key_code: u16,
    #[serde(default)]
    is_repeat: bool,
});
flat_args!(KeyUpArgs {
    #[serde(default)]
    state: KeyboardState,
    key_code: u16,
});
flat_args!(FlagsChangedArgs {
    #[serde(default)]
    state: KeyboardState,
    key_code: u16,
    #[serde(default)]
    modifiers: u64,
});
flat_args!(ButtonArgs {
    #[serde(default)]
    state: KeyboardState,
    button: u8,
});
flat_args!(KeyboardStateArgs {
    #[serde(default)]
    state: KeyboardState,
});
flat_args!(MouseButtonArgs { number: i64 });
flat_args!(TapConditionsArgs { conditions: TapConditions });
flat_args!(ShortcutsTakesArgs {
    #[serde(default)]
    shortcuts: SystemShortcuts,
    key_code: u16,
    #[serde(default)]
    modifiers: u64,
});
flat_args!(ShortcutsRouteArgs {
    #[serde(default)]
    shortcuts: SystemShortcuts,
    #[serde(default)]
    keyboard: KeyboardState,
    key: TapKey,
});
flat_args!(ScrollAddArgs {
    #[serde(default)]
    state: ScrollAccumulator,
    dx: f64,
    dy: f64,
    #[serde(default)]
    precise: bool,
    #[serde(default)]
    phase: u64,
    #[serde(default)]
    momentum_phase: u64,
});
flat_args!(TextEventsArgs { text: String });
flat_args!(PaneReduceArgs { state: Box<PaneState>, event: PaneEvent, now: i64 });
flat_args!(PaneViewArgs { state: Box<PaneState> });
flat_args!(LatencySampleArgs {
    #[serde(default)]
    state: LatencyHold,
    over: bool,
    now: i64,
});
flat_args!(UrlArgs { url: String });
flat_args!(TabMakeArgs {
    host: String,
    #[serde(default)]
    target: Target,
    #[serde(default = "view_mode")]
    mode: pane::ControlMode,
    #[serde(default)]
    vnc_port: Option<u16>,
    #[serde(default)]
    cloud_desktop: bool,
    #[serde(default)]
    cloud_rd: bool,
});
flat_args!(TabUrlArgs { record: TabRecord });
flat_args!(HostArgs { host: String });
flat_args!(TabDecideArgs {
    #[serde(default)]
    record: Option<TabRecord>,
    source: TabSource,
    pane_available: bool,
    #[serde(default)]
    cloud_rd_available: bool,
});
flat_args!(JsonArgs { json: String });
flat_args!(ControlArgs { control: Control });
flat_args!(HelloCloudDesktopArgs {
    #[serde(default)]
    install: Option<String>,
});
flat_args!(HelloRemoteBrowserArgs {
    user: String,
    install: String,
    #[serde(default)]
    token: Option<String>,
});
flat_args!(HelloArgs { hello: control::Hello });
flat_args!(ServiceArgs { service: String });
flat_args!(HandshakeReceiveArgs { state: handshake::Handshake, message: Value });
flat_args!(ReasonArgs { reason: String });
flat_args!(HandshakeStateArgs { state: handshake::Handshake });
flat_args!(TransportNewArgs {
    hello: control::Hello,
    start_key: String,
    #[serde(default)]
    control: bool,
    #[serde(default)]
    clipboard: bool,
});
flat_args!(TransportStateArgs { state: Transport });
flat_args!(TransportTextArgs { state: Transport, text: String });
flat_args!(TransportReasonArgs { state: Transport, reason: String });
flat_args!(TransportErrorArgs { state: Transport, error: String });
flat_args!(TransportJsonArgs { state: Transport, json: String });
flat_args!(TransportServiceArgs { state: Transport, body: Value });
flat_args!(TransportStatusArgs {
    state: Transport,
    #[serde(default)]
    upstream: Option<pane::UpstreamStatus>,
});
flat_args!(SplitterSplitArgs {
    #[serde(default)]
    state: StreamSplitter,
    data: String,
});
flat_args!(CursorImageArgs {
    shape: u32,
    width: u32,
    height: u32,
    hot_x: u32,
    hot_y: u32,
    rgba: String,
});
flat_args!(CursorFeedShapeArgs {
    #[serde(default)]
    state: cursor::CursorFeed,
    id: u32,
});
flat_args!(CursorFeedDatagramArgs {
    #[serde(default)]
    state: cursor::CursorFeed,
    data: String,
});
flat_args!(SurfacesParseArgs { body: Value });
flat_args!(SurfacesApplyArgs {
    #[serde(default)]
    state: SurfaceStreams,
    change: SurfaceChange,
});
flat_args!(SurfacesStartArgs {
    #[serde(default)]
    state: SurfaceStreams,
    stream: u16,
    surface: u32,
});
flat_args!(SurfacesEndArgs {
    #[serde(default)]
    state: SurfaceStreams,
    stream: u16,
});
flat_args!(SurfacesStateArgs {
    #[serde(default)]
    state: SurfaceStreams,
});

#[derive(Serialize)]
struct KeyboardEventsOut<'a> {
    state: &'a KeyboardState,
    events: Vec<InputEvent>,
}

#[inline]
fn write_json<T: Serialize>(out: &mut Vec<u8>, value: &T) -> Result<(), serde_json::Error> {
    out.clear();
    serde_json::to_writer(out, value)
}

pub(super) fn call_into(request: &[u8], out: &mut Vec<u8>) -> Result<(), serde_json::Error> {
    if let Some(op) = crate::json_scan::peek_op(request) {
        if let Some(res) = session_ops::call_op_into(op, request, out) {
            return res;
        }
        if let Some(res) = call_op_into(op, request, out) {
            return res;
        }
    }
    // Fallback for escaped `"op"`, unknown op, or malformed JSON (preserves exact serde error).
    let val = match session_ops::call(request) {
        Some(answer) => answer?,
        None => {
            let parsed: Request = serde_json::from_slice(request)?;
            run(parsed)
        }
    };
    write_json(out, &val)
}

fn call_op_into(
    op: &str,
    request: &[u8],
    out: &mut Vec<u8>,
) -> Option<Result<(), serde_json::Error>> {
    Some(match op {
        "keyboard.route" => serde_json::from_slice::<KeyboardRouteArgs>(request).and_then(|a| {
            write_json(
                out,
                &keyboard::route(
                    a.key_code,
                    a.modifiers,
                    a.mode,
                    a.send_system_shortcuts,
                    a.input_source_is_ascii_capable,
                    a.release_chord,
                    a.is_local_shortcut,
                ),
            )
        }),
        "keyboard.isSystemShortcut" => serde_json::from_slice::<KeyModArgs>(request)
            .and_then(|a| write_json(out, &keyboard::is_system_shortcut(a.key_code, a.modifiers))),
        "keyboard.typesText" => serde_json::from_slice::<KeyModArgs>(request)
            .and_then(|a| write_json(out, &keyboard::types_text(a.key_code, a.modifiers))),
        "keyboard.sendsAsText" => {
            serde_json::from_slice::<SendsAsTextArgs>(request).and_then(|a| {
                write_json(
                    out,
                    &keyboard::sends_as_text(
                        a.characters.as_deref(),
                        a.layout_characters.as_deref(),
                        a.modifiers,
                    ),
                )
            })
        }
        "keyboard.releaseChordMatches" => serde_json::from_slice::<ReleaseChordArgs>(request)
            .and_then(|a| {
                write_json(
                    out,
                    &a.release_chord
                        .matches(a.key_code, a.modifiers & keyboard::flags::DEVICE_INDEPENDENT),
                )
            }),
        "hid.table" => serde_json::from_slice::<OpOnly>(request)
            .and_then(|_| write_json(out, &keyboard::hid_table().as_slice())),
        "hid.usage" => serde_json::from_slice::<KeyCodeArgs>(request)
            .and_then(|a| write_json(out, &keyboard::usage(a.key_code))),
        "hid.keyCode" => serde_json::from_slice::<UsageArgs>(request)
            .and_then(|a| write_json(out, &keyboard::key_code(a.usage))),
        "keys.keyDown" => serde_json::from_slice::<KeyDownArgs>(request).and_then(|mut a| {
            let ev = a.state.key_down(a.key_code, a.is_repeat);
            write_json(out, &KeyboardEventsOut { state: &a.state, events: ev })
        }),
        "keys.keyUp" => serde_json::from_slice::<KeyUpArgs>(request).and_then(|mut a| {
            let ev = a.state.key_up(a.key_code);
            write_json(out, &KeyboardEventsOut { state: &a.state, events: ev })
        }),
        "keys.flagsChanged" => {
            serde_json::from_slice::<FlagsChangedArgs>(request).and_then(|mut a| {
                let ev = a.state.flags_changed(a.key_code, a.modifiers);
                write_json(out, &KeyboardEventsOut { state: &a.state, events: ev })
            })
        }
        "keys.buttonDown" => serde_json::from_slice::<ButtonArgs>(request).and_then(|mut a| {
            let ev = a.state.button_down(a.button);
            write_json(out, &KeyboardEventsOut { state: &a.state, events: ev })
        }),
        "keys.buttonUp" => serde_json::from_slice::<ButtonArgs>(request).and_then(|mut a| {
            let ev = a.state.button_up(a.button);
            write_json(out, &KeyboardEventsOut { state: &a.state, events: ev })
        }),
        "keys.releaseAll" => {
            serde_json::from_slice::<KeyboardStateArgs>(request).and_then(|mut a| {
                let ev = a.state.release_all();
                write_json(out, &KeyboardEventsOut { state: &a.state, events: ev })
            })
        }
        "mouse.button" => serde_json::from_slice::<MouseButtonArgs>(request)
            .and_then(|a| write_json(out, &keyboard::button_from_appkit(a.number))),
        "shortcuts.installs" => serde_json::from_slice::<TapConditionsArgs>(request)
            .and_then(|a| write_json(out, &a.conditions.installs())),
        "shortcuts.takes" => serde_json::from_slice::<ShortcutsTakesArgs>(request)
            .and_then(|a| write_json(out, &a.shortcuts.takes(a.key_code, a.modifiers))),
        "shortcuts.route" => {
            serde_json::from_slice::<ShortcutsRouteArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    shortcuts: &'a SystemShortcuts,
                    keyboard: &'a KeyboardState,
                    events: Option<Vec<InputEvent>>,
                }
                let ev = a.shortcuts.route(a.key, &mut a.keyboard);
                write_json(out, &Out { shortcuts: &a.shortcuts, keyboard: &a.keyboard, events: ev })
            })
        }
        "scroll.add" => serde_json::from_slice::<ScrollAddArgs>(request).and_then(|mut a| {
            #[derive(Serialize)]
            struct Out<'a> {
                state: &'a ScrollAccumulator,
                event: Option<InputEvent>,
            }
            let event = a.state.add(a.dx, a.dy, a.precise, a.phase, a.momentum_phase);
            write_json(out, &Out { state: &a.state, event })
        }),
        "text.events" => serde_json::from_slice::<TextEventsArgs>(request)
            .and_then(|a| write_json(out, &keyboard::text_events(&a.text))),
        "pane.reduce" => serde_json::from_slice::<PaneReduceArgs>(request).and_then(|a| {
            #[derive(Serialize)]
            struct Out<'a> {
                state: &'a PaneState,
                view: pane::PaneView,
            }
            let next = pane::reduce(&a.state, &a.event, a.now);
            let view = next.view();
            write_json(out, &Out { state: &next, view })
        }),
        "pane.view" => serde_json::from_slice::<PaneViewArgs>(request)
            .and_then(|a| write_json(out, &a.state.view())),
        "latency.sample" => {
            serde_json::from_slice::<LatencySampleArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a LatencyHold,
                    due: Option<i64>,
                }
                a.state.sample(a.over, a.now);
                let due = a.state.due();
                write_json(out, &Out { state: &a.state, due })
            })
        }
        "tab.parse" => serde_json::from_slice::<UrlArgs>(request)
            .and_then(|a| write_json(out, &TabRecord::parse(&a.url))),
        "tab.make" => serde_json::from_slice::<TabMakeArgs>(request).and_then(|a| {
            write_json(
                out,
                &TabRecord::new(&a.host, a.target, a.mode, a.vnc_port, a.cloud_desktop, a.cloud_rd),
            )
        }),
        "tab.url" => serde_json::from_slice::<TabUrlArgs>(request)
            .and_then(|a| write_json(out, &a.record.url())),
        "tab.isValidHost" => serde_json::from_slice::<HostArgs>(request)
            .and_then(|a| write_json(out, &tab::is_valid_host(&a.host))),
        "tab.decide" => serde_json::from_slice::<TabDecideArgs>(request).and_then(|a| {
            let record = a.record.and_then(TabRecord::validated);
            write_json(
                out,
                &tab::decide(record.as_ref(), a.source, a.pane_available, a.cloud_rd_available),
            )
        }),
        "tab.isPrivateNetwork" => serde_json::from_slice::<HostArgs>(request)
            .and_then(|a| write_json(out, &tab::is_private_network(&a.host))),
        "tab.isLoopback" => serde_json::from_slice::<HostArgs>(request)
            .and_then(|a| write_json(out, &tab::is_loopback(&a.host))),
        "control.parse" => serde_json::from_slice::<JsonArgs>(request).and_then(|a| {
            match control::parse(a.json.as_bytes()) {
                Ok(incoming) => {
                    #[derive(Serialize)]
                    struct Out {
                        ok: bool,
                        incoming: control::Incoming,
                    }
                    write_json(out, &Out { ok: true, incoming })
                }
                Err(error) => {
                    #[derive(Serialize)]
                    struct Out {
                        ok: bool,
                        error: String,
                    }
                    write_json(out, &Out { ok: false, error: error.to_string() })
                }
            }
        }),
        "control.encode" => serde_json::from_slice::<ControlArgs>(request)
            .and_then(|a| write_json(out, &control::encode(&a.control))),
        "hello.cloudDesktop" => serde_json::from_slice::<HelloCloudDesktopArgs>(request)
            .and_then(|a| write_json(out, &control::Hello::cloud_desktop(a.install.as_deref()))),
        "hello.remoteBrowser" => serde_json::from_slice::<HelloRemoteBrowserArgs>(request)
            .and_then(|a| {
                write_json(
                    out,
                    &control::Hello::remote_browser(&a.user, &a.install, a.token.as_deref()),
                )
            }),
        "hello.encode" => serde_json::from_slice::<HelloArgs>(request)
            .and_then(|a| write_json(out, &control::encode(&a.hello.control()))),
        "hello.redacted" => serde_json::from_slice::<HelloArgs>(request)
            .and_then(|a| write_json(out, &a.hello.redacted_description())),
        "handshake.new" => serde_json::from_slice::<ServiceArgs>(request)
            .and_then(|a| write_json(out, &handshake::Handshake::new(&a.service))),
        "handshake.receive" => {
            serde_json::from_slice::<HandshakeReceiveArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a handshake::Handshake,
                    parsed: bool,
                    session: pane::SessionState,
                }
                let parsed = control::parse_value(a.message);
                if let Ok(incoming) = &parsed {
                    a.state.receive(incoming);
                }
                let session = a.state.session_state();
                write_json(out, &Out { state: &a.state, parsed: parsed.is_ok(), session })
            })
        }
        "handshake.hostEnd" => serde_json::from_slice::<ReasonArgs>(request)
            .and_then(|a| write_json(out, &handshake::host_end(&a.reason))),
        "handshake.viewerStopped" => serde_json::from_slice::<HandshakeStateArgs>(request)
            .and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a handshake::Handshake,
                    session: pane::SessionState,
                }
                a.state.viewer_stopped();
                let session = a.state.session_state();
                write_json(out, &Out { state: &a.state, session })
            }),
        "handshake.closed" => {
            serde_json::from_slice::<HandshakeStateArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a handshake::Handshake,
                    session: pane::SessionState,
                }
                a.state.connection_closed();
                let session = a.state.session_state();
                write_json(out, &Out { state: &a.state, session })
            })
        }
        "transport.new" => serde_json::from_slice::<TransportNewArgs>(request).and_then(|a| {
            write_json(out, &Transport::new(a.hello, &a.start_key, a.control, a.clipboard))
        }),
        "transport.connect" => {
            serde_json::from_slice::<TransportStateArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a Transport,
                    start: bool,
                }
                let start = a.state.connect();
                write_json(out, &Out { state: &a.state, start })
            })
        }
        "transport.ready" => {
            serde_json::from_slice::<TransportStateArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a Transport,
                    send: Vec<Value>,
                }
                let send = a.state.ready();
                write_json(out, &Out { state: &a.state, send })
            })
        }
        "transport.progress" => {
            serde_json::from_slice::<TransportTextArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a Transport,
                }
                a.state.progress(&a.text);
                write_json(out, &Out { state: &a.state })
            })
        }
        "transport.closed" => {
            serde_json::from_slice::<TransportReasonArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a Transport,
                }
                a.state.closed(&a.reason);
                write_json(out, &Out { state: &a.state })
            })
        }
        "transport.rejected" => {
            serde_json::from_slice::<TransportErrorArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a Transport,
                }
                a.state.closed(&Transport::rejected_reason(&a.error));
                write_json(out, &Out { state: &a.state })
            })
        }
        "transport.stop" => {
            serde_json::from_slice::<TransportStateArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                #[serde(rename_all = "camelCase")]
                struct Out<'a> {
                    state: &'a Transport,
                    revoke_upstream: bool,
                    send: Option<Value>,
                }
                let send = a.state.stop();
                write_json(out, &Out { state: &a.state, revoke_upstream: send.is_some(), send })
            })
        }
        "transport.control" => {
            serde_json::from_slice::<TransportJsonArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a Transport,
                    actions: super::transport::ControlActions,
                }
                let actions = a.state.receive_control(a.json.as_bytes());
                write_json(out, &Out { state: &a.state, actions })
            })
        }
        "transport.service" => {
            serde_json::from_slice::<TransportServiceArgs>(request).and_then(|a| {
                #[derive(Serialize)]
                struct Out {
                    send: Option<Value>,
                }
                write_json(out, &Out { send: a.state.service_message(a.body) })
            })
        }
        "transport.finish" => {
            serde_json::from_slice::<TransportStateArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a Transport,
                }
                a.state.finish();
                write_json(out, &Out { state: &a.state })
            })
        }
        "transport.status" => serde_json::from_slice::<TransportStatusArgs>(request)
            .and_then(|a| write_json(out, &a.state.status(a.upstream))),
        "transport.gates" => serde_json::from_slice::<TransportStateArgs>(request).and_then(|a| {
            #[derive(Serialize)]
            #[serde(rename_all = "camelCase")]
            struct Out {
                accepts_data: bool,
                streaming: bool,
                ended: bool,
                service_input: bool,
                upstream_request: bool,
            }
            write_json(
                out,
                &Out {
                    accepts_data: a.state.accepts_data(),
                    streaming: a.state.handshake.is_streaming(),
                    ended: a.state.handshake.is_ended(),
                    service_input: a.state.allows_service_input(),
                    upstream_request: a.state.allows_upstream_request(),
                },
            )
        }),
        "splitter.split" => {
            serde_json::from_slice::<SplitterSplitArgs>(request).and_then(|mut a| {
                match base64_decode(&a.data) {
                    Some(bytes) => {
                        #[derive(Serialize)]
                        struct Out<'a> {
                            state: &'a StreamSplitter,
                            segments: Vec<super::transport::Segment>,
                        }
                        let segments = a.state.split(&bytes);
                        write_json(out, &Out { state: &a.state, segments })
                    }
                    None => {
                        #[derive(Serialize)]
                        struct Out<'a> {
                            state: &'a StreamSplitter,
                            error: &'static str,
                        }
                        write_json(out, &Out { state: &a.state, error: "data is not base64" })
                    }
                }
            })
        }
        "cursor.image" => serde_json::from_slice::<CursorImageArgs>(request).and_then(|a| {
            write_json(out, &cursor::image(a.shape, a.width, a.height, a.hot_x, a.hot_y, &a.rgba))
        }),
        "cursorFeed.shape" => {
            serde_json::from_slice::<CursorFeedShapeArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a cursor::CursorFeed,
                    result: cursor::ShapeResult,
                }
                let result = a.state.receive_shape(a.id);
                write_json(out, &Out { state: &a.state, result })
            })
        }
        "cursorFeed.datagram" => serde_json::from_slice::<CursorFeedDatagramArgs>(request)
            .and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a cursor::CursorFeed,
                    result: cursor::DatagramResult,
                }
                let result = match base64_decode(&a.data) {
                    Some(bytes) => a.state.receive_datagram(&bytes),
                    None => cursor::DatagramResult::NotCursor,
                };
                write_json(out, &Out { state: &a.state, result })
            }),
        "surfaces.parse" => serde_json::from_slice::<SurfacesParseArgs>(request)
            .and_then(|a| write_json(out, &SurfaceChange::parse(&a.body))),
        "surfaces.apply" => {
            serde_json::from_slice::<SurfacesApplyArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a SurfaceStreams,
                    plan: super::transport::SurfacePlan,
                }
                let plan = a.state.apply(a.change);
                write_json(out, &Out { state: &a.state, plan })
            })
        }
        "surfaces.start" => {
            serde_json::from_slice::<SurfacesStartArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a SurfaceStreams,
                }
                a.state.start(a.stream, a.surface);
                write_json(out, &Out { state: &a.state })
            })
        }
        "surfaces.end" => serde_json::from_slice::<SurfacesEndArgs>(request).and_then(|mut a| {
            #[derive(Serialize)]
            struct Out<'a> {
                state: &'a SurfaceStreams,
            }
            a.state.end(a.stream);
            write_json(out, &Out { state: &a.state })
        }),
        "surfaces.endAll" => {
            serde_json::from_slice::<SurfacesStateArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a SurfaceStreams,
                    ended: Vec<u16>,
                }
                let ended = a.state.end_all();
                write_json(out, &Out { state: &a.state, ended })
            })
        }
        _ => return None,
    })
}
