//! Consolidated integration test harness for `cmux-rd-link` (`--features net`).

#[cfg(unix)]
#[path = "../support/fake_turn.rs"]
mod fake_turn;
#[cfg(unix)]
#[path = "../support/stun.rs"]
mod stun;

#[cfg(unix)]
#[path = "../dlink_turn.rs"]
mod dlink_turn;
#[path = "../net.rs"]
mod net;
#[cfg(unix)]
#[path = "../turn.rs"]
mod turn;
