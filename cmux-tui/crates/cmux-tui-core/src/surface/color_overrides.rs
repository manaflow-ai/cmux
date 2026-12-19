//! Terminal color overrides: re-exported from `cmux-terminal-host-protocol`
//! so `cmux-tui-core` and `cmux-terminal-client` share one implementation.

pub use cmux_terminal_host_protocol::color_overrides::apply_terminal_color_overrides;
#[cfg(any(unix, windows, test))]
pub(super) use cmux_terminal_host_protocol::color_overrides::{
    terminal_color_override_delta, terminal_color_override_full_state,
    terminal_color_overrides_match_applied,
};
