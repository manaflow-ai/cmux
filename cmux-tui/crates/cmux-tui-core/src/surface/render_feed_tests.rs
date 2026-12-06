//! A test helper for render viewers outside this module (an app's `terminal.attach`).
//! Named `*_tests.rs` so `crash_ratchet` does not count test-only unwraps as daemon code.

use super::*;

impl Surface {
    /// Apply `bytes` as PTY output and build the frame render viewers get, as the frame
    /// producer does after the reader.
    pub fn inject_output_with_frame_for_test(&self, bytes: &[u8]) {
        let pty = self.as_pty().expect("a PTY surface");
        let mut term = pty.term.lock().unwrap();
        term.vt_write(bytes);
        let generation = pty.render.lock().unwrap().built_generation + 1;
        pty.build_frame_locked(&mut term, generation, false).unwrap();
    }
}
