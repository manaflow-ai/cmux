//! Consolidated live integration test harness for `cmux-sdk`.

#[cfg(unix)]
#[path = "../byte_attachment_live.rs"]
mod byte_attachment_live;
#[cfg(unix)]
#[path = "../capabilities_per_connection_live.rs"]
mod capabilities_per_connection_live;
#[cfg(unix)]
#[path = "../home_conversation_live.rs"]
mod home_conversation_live;
#[cfg(unix)]
#[path = "../state_resources_live.rs"]
mod state_resources_live;
#[cfg(unix)]
#[path = "../typed_state_ops_live.rs"]
mod typed_state_ops_live;
