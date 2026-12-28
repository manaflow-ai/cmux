//! JSON-RPC 2.0 framing, wire-size watch, and compact JSON byte sizing for `acpmux`.

#![allow(
    unused_qualifications,
    clippy::uninlined_format_args,
    clippy::semicolon_if_nothing_returned,
    clippy::redundant_clone
)]

pub mod json_bytes;
pub mod rpc;
pub mod wire_size;
