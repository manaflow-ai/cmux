//! A fleet step's acpmux home (~150 bytes) is past macOS's 104-byte sun_path: connect() on
//! `<home>/acpmux.sock` fails EINVAL (Chat move readback run 48087070755, L->C). acpmux binds the
//! short alias there, and every client must resolve the same one. The Cloud v2 bridge
//! (cloud-ts `test/cmux-bridge-acpmux-socket.test.ts`) and the Chat move readback
//! (`scripts/measure/tests/chat-move-nightly-readback.test.py`) pin this same path.

use std::path::Path;

use cmux_agent_pane_policy::environment::socket_path;
use cmux_unix_socket::PORTABLE_MAX_PATH_BYTES;

const FLEET_STEP_HOME: &str = "/Volumes/ephemeral0/cmux-ci/fleet-worker/steps/bbbbbbbbbbbbbbbbbbbbbbbb/home/acpmux-builds/com.cmuxterm.app.nightly.side-chatmove-6585fd";

#[test]
fn a_fleet_step_home_binds_the_short_alias_every_client_resolves() {
    let home = Path::new(FLEET_STEP_HOME);
    assert!(home.join("acpmux.sock").as_os_str().len() > PORTABLE_MAX_PATH_BYTES);
    let path = socket_path(None, home, 501);
    assert_eq!(path, "/tmp/acpmux-501/b5f5a8da8ed338c7.sock");
    assert!(path.len() <= PORTABLE_MAX_PATH_BYTES);
}
