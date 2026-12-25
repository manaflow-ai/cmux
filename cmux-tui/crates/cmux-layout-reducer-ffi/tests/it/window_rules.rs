//! Window-handler, desktop-notification, and notification-ring rules through the C ABI,
//! grouped under `window_rules::` so the fleet's one-substring test filter selects all three.

#[path = "../window_rules_ffi/cases.rs"]
mod cases;
#[path = "../window_rules_ffi/desktop_cases.rs"]
mod desktop_cases;
#[path = "../notification_rings_ffi/cases.rs"]
mod notification_rings;
