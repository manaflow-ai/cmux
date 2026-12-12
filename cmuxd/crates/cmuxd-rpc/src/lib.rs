//! `cmuxd-rpc`: Flat `HashMap`-based async RPC router and JSON/binary stream framing.

pub mod client;
pub mod framing;
pub mod router;

pub use client::RpcClient;
pub use framing::{
    WireMode, read_binary_frame, read_json_line, serve_connection, write_binary_frame,
    write_json_line,
};
pub use router::{BoxFuture, BoxedHandler, RpcContext, RpcRouter};
