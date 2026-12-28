//! The JSON ops of `session.rs` and `tabs.rs` (the `CmuxNextRemoteViewSessions`
//! rules), on the same `cmux_rd_view_call` as the rest of `view/`. Their ops
//! carry the prefixes in `PREFIXES`; `view::call` hands those here first.

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::session::{
    self, Endpoint, MakeContext, PageEvent, PageSession, PaneButton, RfbError, SourceFence,
    VncEvent, VncSession, WheelScroll,
};
use super::tab::{TabDecision, TabRecord};
use super::tabs::{self, LiveTab};

/// The op prefixes this module answers.
pub const PREFIXES: [&str; 5] = ["vnc.", "vncSource.", "page.", "pageTab.", "tabs."];

#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all_fields = "camelCase", deny_unknown_fields)]
pub enum Request {
    #[serde(rename = "vnc.endpoint")]
    VncEndpoint {
        host: String,
        port: u16,
        #[serde(default = "mock_host")]
        demo_host: String,
    },
    #[serde(rename = "vnc.cloudEndpoint")]
    VncCloudEndpoint { host: String },
    #[serde(rename = "vnc.endFor")]
    VncEndFor {
        #[serde(default)]
        error: Option<RfbError>,
        #[serde(default)]
        had_credentials: bool,
    },
    #[serde(rename = "vnc.retryWait")]
    VncRetryWait { tries: u32 },
    #[serde(rename = "vnc.new")]
    VncNew {
        #[serde(default)]
        cloud: bool,
        #[serde(default)]
        demo: bool,
    },
    #[serde(rename = "vnc.reduce")]
    VncReduce { state: VncSession, event: VncEvent },
    #[serde(rename = "vnc.scroll")]
    VncScroll {
        #[serde(default)]
        state: WheelScroll,
        dx: i32,
        dy: i32,
        #[serde(default)]
        precise: bool,
    },
    #[serde(rename = "vnc.button")]
    VncButton { button: PaneButton },
    #[serde(rename = "vnc.credentialKey")]
    VncCredentialKey { endpoint: Endpoint },
    #[serde(rename = "vnc.debugCredentialsReadable")]
    VncDebugCredentialsReadable { mode: u32 },
    #[serde(rename = "vnc.signInIds")]
    VncSignInIds,
    #[serde(rename = "vncSource.connect")]
    SourceConnect { state: SourceFence },
    #[serde(rename = "vncSource.stop")]
    SourceStop { state: SourceFence },
    #[serde(rename = "vncSource.accepts")]
    SourceAccepts { state: SourceFence, generation: u64 },
    #[serde(rename = "page.make")]
    PageMake {
        record: TabRecord,
        #[serde(default)]
        context: MakeContext,
        #[serde(default)]
        display_name: Option<String>,
    },
    #[serde(rename = "page.startsInControl")]
    PageStartsInControl { record: TabRecord },
    #[serde(rename = "page.reduce")]
    PageReduce { state: PageSession, event: PageEvent },
    #[serde(rename = "page.selectMode")]
    PageSelectMode { state: PageSession, control: bool },
    #[serde(rename = "page.view")]
    PageView { state: PageSession },
    #[serde(rename = "pageTab.content")]
    PageTabContent { decision: TabDecision },
    #[serde(rename = "pageTab.gateTarget")]
    PageTabGateTarget {
        record: TabRecord,
        #[serde(default)]
        display_name: Option<String>,
    },
    #[serde(rename = "tabs.releaseMethods")]
    TabsReleaseMethods,
    #[serde(rename = "tabs.plan")]
    TabsPlan {
        tabs: Vec<LiveTab>,
        #[serde(default)]
        action: Option<String>,
        #[serde(default)]
        tab: Option<String>,
        #[serde(default)]
        mode: Option<String>,
        #[serde(default)]
        cloud_only: bool,
    },
    #[serde(rename = "tabs.rows")]
    TabsRows { tabs: Vec<LiveTab> },
}

fn mock_host() -> String {
    session::MOCK_HOST.to_owned()
}

#[derive(Deserialize)]
struct Op<'a> {
    #[serde(borrow)]
    op: std::borrow::Cow<'a, str>,
}

/// None when the request's op is not one of `PREFIXES` (or has no op).
pub fn call(request: &[u8]) -> Option<Result<Value, serde_json::Error>> {
    let op: Op = serde_json::from_slice(request).ok()?;
    if !PREFIXES.iter().any(|prefix| op.op.starts_with(prefix)) {
        return None;
    }
    Some(serde_json::from_slice(request).map(run))
}

pub fn run(request: Request) -> Value {
    use Request as R;
    match request {
        R::VncEndpoint { host, port, demo_host } => {
            let (endpoint, demo) = session::vnc_endpoint(&host, port, &demo_host);
            json!({"endpoint": endpoint, "demo": demo, "label": endpoint.label()})
        }
        R::VncCloudEndpoint { host } => {
            let endpoint = session::cloud_endpoint(&host);
            json!({"endpoint": endpoint, "label": endpoint.label()})
        }
        R::VncEndFor { error, had_credentials } => {
            json!(session::end_for(error, had_credentials))
        }
        R::VncRetryWait { tries } => json!(session::retry_wait_seconds(tries)),
        R::VncNew { cloud, demo } => json!(VncSession::new(cloud, demo)),
        R::VncReduce { mut state, event } => {
            let effects = state.reduce(event);
            json!({"state": state, "effects": effects})
        }
        R::VncScroll { mut state, dx, dy, precise } => {
            let (x, y) = state.add(dx, dy, precise);
            json!({"state": state, "x": x, "y": y})
        }
        R::VncButton { button } => json!(session::rfb_button(button)),
        R::VncCredentialKey { endpoint } => json!({
            "service": session::CREDENTIAL_SERVICE,
            "account": session::credential_account(&endpoint),
            "debugEnv": session::DEBUG_CREDENTIALS_ENV,
        }),
        R::VncDebugCredentialsReadable { mode } => json!(session::debug_file_readable(mode)),
        R::VncSignInIds => json!({
            "user": session::SIGN_IN_USER_FIELD,
            "password": session::SIGN_IN_PASSWORD_FIELD,
            "connect": session::SIGN_IN_CONNECT_BUTTON,
            "identifier": session::SIGN_IN_IDENTIFIER,
        }),
        R::SourceConnect { mut state } => {
            let generation = state.connect();
            json!({"state": state, "generation": generation})
        }
        R::SourceStop { mut state } => {
            let generation = state.stop();
            json!({"state": state, "generation": generation})
        }
        R::SourceAccepts { state, generation } => json!(state.accepts(generation)),
        R::PageMake { record, context, display_name } => {
            json!(session::make(&record, context, display_name.as_deref()))
        }
        R::PageStartsInControl { record } => json!(session::starts_in_control(&record)),
        R::PageReduce { mut state, event } => {
            let effects = state.reduce(event);
            json!({"state": state, "effects": effects})
        }
        R::PageSelectMode { mut state, control } => {
            let effects = state.select_mode(control);
            json!({"state": state, "changed": effects.is_some(), "effects": effects.unwrap_or_default()})
        }
        R::PageView { state } => json!({
            "source": state.kind.name(),
            "modeControl": state.mode_control(),
            "control": state.rd_control,
        }),
        R::PageTabContent { decision } => json!(tabs::content(decision)),
        R::PageTabGateTarget { record, display_name } => {
            json!(tabs::gate_target_name(&record, display_name.as_deref()))
        }
        R::TabsReleaseMethods => json!(tabs::RELEASE_METHODS),
        R::TabsPlan { tabs: live, action, tab, mode, cloud_only } => {
            json!(tabs::plan(&live, action.as_deref(), tab.as_deref(), mode.as_deref(), cloud_only))
        }
        R::TabsRows { tabs: live } => {
            json!({"tabs": live.iter().map(tabs::row).collect::<Vec<_>>()})
        }
    }
}

macro_rules! session_flat_args {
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
session_flat_args!(VncEndpointArgs {
    host: String,
    port: u16,
    #[serde(default = "mock_host")]
    demo_host: String,
});
session_flat_args!(HostArgs { host: String });
session_flat_args!(VncEndForArgs {
    #[serde(default)]
    error: Option<RfbError>,
    #[serde(default)]
    had_credentials: bool,
});
session_flat_args!(VncRetryWaitArgs { tries: u32 });
session_flat_args!(VncNewArgs {
    #[serde(default)]
    cloud: bool,
    #[serde(default)]
    demo: bool,
});
session_flat_args!(VncReduceArgs { state: VncSession, event: VncEvent });
session_flat_args!(VncScrollArgs {
    #[serde(default)]
    state: WheelScroll,
    dx: i32,
    dy: i32,
    #[serde(default)]
    precise: bool,
});
session_flat_args!(VncButtonArgs { button: PaneButton });
session_flat_args!(VncCredentialKeyArgs { endpoint: Endpoint });
session_flat_args!(ModeArgs { mode: u32 });
session_flat_args!(SourceStateArgs { state: SourceFence });
session_flat_args!(SourceAcceptsArgs { state: SourceFence, generation: u64 });
session_flat_args!(PageMakeArgs {
    record: TabRecord,
    #[serde(default)]
    context: MakeContext,
    #[serde(default)]
    display_name: Option<String>,
});
session_flat_args!(RecordArgs { record: TabRecord });
session_flat_args!(PageReduceArgs { state: PageSession, event: PageEvent });
session_flat_args!(PageSelectModeArgs { state: PageSession, control: bool });
session_flat_args!(PageStateArgs { state: PageSession });
session_flat_args!(DecisionArgs { decision: TabDecision });
session_flat_args!(GateTargetArgs {
    record: TabRecord,
    #[serde(default)]
    display_name: Option<String>,
});
session_flat_args!(TabsPlanArgs {
    tabs: Vec<LiveTab>,
    #[serde(default)]
    action: Option<String>,
    #[serde(default)]
    tab: Option<String>,
    #[serde(default)]
    mode: Option<String>,
    #[serde(default)]
    cloud_only: bool,
});
session_flat_args!(TabsRowsArgs { tabs: Vec<LiveTab> });

#[inline]
fn write_json<T: Serialize>(out: &mut Vec<u8>, value: &T) -> Result<(), serde_json::Error> {
    out.clear();
    serde_json::to_writer(out, value)
}

/// Single-pass zero-DOM handler for session/tabs ops already identified by `peek_op`.
pub(crate) fn call_op_into(
    op: &str,
    request: &[u8],
    out: &mut Vec<u8>,
) -> Option<Result<(), serde_json::Error>> {
    Some(match op {
        "vnc.endpoint" => serde_json::from_slice::<VncEndpointArgs>(request).and_then(|a| {
            #[derive(Serialize)]
            struct Out<'a> {
                endpoint: &'a Endpoint,
                demo: bool,
                label: String,
            }
            let (endpoint, demo) = session::vnc_endpoint(&a.host, a.port, &a.demo_host);
            let label = endpoint.label();
            write_json(out, &Out { endpoint: &endpoint, demo, label })
        }),
        "vnc.cloudEndpoint" => serde_json::from_slice::<HostArgs>(request).and_then(|a| {
            #[derive(Serialize)]
            struct Out<'a> {
                endpoint: &'a Endpoint,
                label: String,
            }
            let endpoint = session::cloud_endpoint(&a.host);
            let label = endpoint.label();
            write_json(out, &Out { endpoint: &endpoint, label })
        }),
        "vnc.endFor" => serde_json::from_slice::<VncEndForArgs>(request)
            .and_then(|a| write_json(out, &session::end_for(a.error, a.had_credentials))),
        "vnc.retryWait" => serde_json::from_slice::<VncRetryWaitArgs>(request)
            .and_then(|a| write_json(out, &session::retry_wait_seconds(a.tries))),
        "vnc.new" => serde_json::from_slice::<VncNewArgs>(request)
            .and_then(|a| write_json(out, &VncSession::new(a.cloud, a.demo))),
        "vnc.reduce" => serde_json::from_slice::<VncReduceArgs>(request).and_then(|mut a| {
            #[derive(Serialize)]
            struct Out<'a> {
                state: &'a VncSession,
                effects: Vec<session::VncEffect>,
            }
            let effects = a.state.reduce(a.event);
            write_json(out, &Out { state: &a.state, effects })
        }),
        "vnc.scroll" => serde_json::from_slice::<VncScrollArgs>(request).and_then(|mut a| {
            #[derive(Serialize)]
            struct Out<'a> {
                state: &'a WheelScroll,
                x: i64,
                y: i64,
            }
            let (x, y) = a.state.add(a.dx, a.dy, a.precise);
            write_json(out, &Out { state: &a.state, x, y })
        }),
        "vnc.button" => serde_json::from_slice::<VncButtonArgs>(request)
            .and_then(|a| write_json(out, &session::rfb_button(a.button))),
        "vnc.credentialKey" => {
            serde_json::from_slice::<VncCredentialKeyArgs>(request).and_then(|a| {
                #[derive(Serialize)]
                #[serde(rename_all = "camelCase")]
                struct Out {
                    service: &'static str,
                    account: String,
                    debug_env: &'static str,
                }
                write_json(
                    out,
                    &Out {
                        service: session::CREDENTIAL_SERVICE,
                        account: session::credential_account(&a.endpoint),
                        debug_env: session::DEBUG_CREDENTIALS_ENV,
                    },
                )
            })
        }
        "vnc.debugCredentialsReadable" => serde_json::from_slice::<ModeArgs>(request)
            .and_then(|a| write_json(out, &session::debug_file_readable(a.mode))),
        "vnc.signInIds" => serde_json::from_slice::<OpOnly>(request).and_then(|_| {
            #[derive(Serialize)]
            struct Out {
                user: &'static str,
                password: &'static str,
                connect: &'static str,
                identifier: &'static str,
            }
            write_json(
                out,
                &Out {
                    user: session::SIGN_IN_USER_FIELD,
                    password: session::SIGN_IN_PASSWORD_FIELD,
                    connect: session::SIGN_IN_CONNECT_BUTTON,
                    identifier: session::SIGN_IN_IDENTIFIER,
                },
            )
        }),
        "vncSource.connect" => {
            serde_json::from_slice::<SourceStateArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a SourceFence,
                    generation: u64,
                }
                let generation = a.state.connect();
                write_json(out, &Out { state: &a.state, generation })
            })
        }
        "vncSource.stop" => serde_json::from_slice::<SourceStateArgs>(request).and_then(|mut a| {
            #[derive(Serialize)]
            struct Out<'a> {
                state: &'a SourceFence,
                generation: Option<u64>,
            }
            let generation = a.state.stop();
            write_json(out, &Out { state: &a.state, generation })
        }),
        "vncSource.accepts" => serde_json::from_slice::<SourceAcceptsArgs>(request)
            .and_then(|a| write_json(out, &a.state.accepts(a.generation))),
        "page.make" => serde_json::from_slice::<PageMakeArgs>(request).and_then(|a| {
            write_json(out, &session::make(&a.record, a.context, a.display_name.as_deref()))
        }),
        "page.startsInControl" => serde_json::from_slice::<RecordArgs>(request)
            .and_then(|a| write_json(out, &session::starts_in_control(&a.record))),
        "page.reduce" => serde_json::from_slice::<PageReduceArgs>(request).and_then(|mut a| {
            #[derive(Serialize)]
            struct Out<'a> {
                state: &'a PageSession,
                effects: Vec<session::PageEffect>,
            }
            let effects = a.state.reduce(a.event);
            write_json(out, &Out { state: &a.state, effects })
        }),
        "page.selectMode" => {
            serde_json::from_slice::<PageSelectModeArgs>(request).and_then(|mut a| {
                #[derive(Serialize)]
                struct Out<'a> {
                    state: &'a PageSession,
                    changed: bool,
                    effects: Vec<session::PageEffect>,
                }
                let effects = a.state.select_mode(a.control);
                write_json(
                    out,
                    &Out {
                        state: &a.state,
                        changed: effects.is_some(),
                        effects: effects.unwrap_or_default(),
                    },
                )
            })
        }
        "page.view" => serde_json::from_slice::<PageStateArgs>(request).and_then(|a| {
            #[derive(Serialize)]
            #[serde(rename_all = "camelCase")]
            struct Out {
                source: &'static str,
                mode_control: super::pane::ModeControl,
                control: bool,
            }
            write_json(
                out,
                &Out {
                    source: a.state.kind.name(),
                    mode_control: a.state.mode_control(),
                    control: a.state.rd_control,
                },
            )
        }),
        "pageTab.content" => serde_json::from_slice::<DecisionArgs>(request)
            .and_then(|a| write_json(out, &tabs::content(a.decision))),
        "pageTab.gateTarget" => serde_json::from_slice::<GateTargetArgs>(request).and_then(|a| {
            write_json(out, &tabs::gate_target_name(&a.record, a.display_name.as_deref()))
        }),
        "tabs.releaseMethods" => serde_json::from_slice::<OpOnly>(request)
            .and_then(|_| write_json(out, &tabs::RELEASE_METHODS)),
        "tabs.plan" => serde_json::from_slice::<TabsPlanArgs>(request).and_then(|a| {
            write_json(
                out,
                &tabs::plan(
                    &a.tabs,
                    a.action.as_deref(),
                    a.tab.as_deref(),
                    a.mode.as_deref(),
                    a.cloud_only,
                ),
            )
        }),
        "tabs.rows" => serde_json::from_slice::<TabsRowsArgs>(request).and_then(|a| {
            #[derive(Serialize)]
            struct Out<T: Serialize> {
                tabs: Vec<T>,
            }
            let rows: Vec<_> = a.tabs.iter().map(tabs::row).collect();
            write_json(out, &Out { tabs: rows })
        }),
        _ => return None,
    })
}
