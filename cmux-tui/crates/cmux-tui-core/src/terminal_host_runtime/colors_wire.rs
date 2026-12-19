//! The terminal-host Colors frame payload: re-exported from
//! `cmux-terminal-host-protocol` so `cmux-tui-core` and `cmux-terminal-client`
//! share one wire codec.

pub use cmux_terminal_host_protocol::colors_wire::{
    decode_terminal_color_overrides, encode_terminal_color_overrides,
};
