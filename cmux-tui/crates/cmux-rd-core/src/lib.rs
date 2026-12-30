//! Pure core of the cmux remote desktop engine (`cmux-rd`): forward error
//! correction, packetizing and reassembly of frames, frame flow control,
//! delay-based congestion control, loss measurement, the resolution ladder,
//! input delivery, the viewer's upstream media sender, and the host's
//! session table with its access policy. No I/O; every function
//! that needs time takes it as an argument. Design: plans/cmux-next/remote-desktop.md.

pub mod bulk;
pub mod cc;
pub mod clock;
pub mod fec;
mod fec_simd;
pub mod flow;
pub mod input;
pub mod ledger;
pub mod link;
pub mod loss;
#[cfg(feature = "app")]
pub mod mac_screen;
mod num;
pub mod pacer;
pub mod packetize;
pub mod policy;
pub mod probe;
pub mod profile;
#[cfg(feature = "app")]
pub mod rd_devices;
#[cfg(feature = "app")]
pub mod rd_hub;
pub mod reassembly;
mod reassembly_store;
pub mod resolution;
pub mod screen_kit;
pub mod scroll_phase;
mod seq_map;
pub mod service;
pub mod session;
pub mod session_report;
pub mod upstream;
