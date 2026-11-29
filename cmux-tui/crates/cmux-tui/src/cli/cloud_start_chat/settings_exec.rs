//! Step 3b's exec, asked again when the exec itself fails on the way ([`super::apply_settings`]).
//!
//! "Couldn't reach cmux Cloud", "the Cloud service is busy", "the machine did not answer": 32 of 33
//! `chat.settings_refused` in 24 h (2026-11-28) were that, with the chat already started. The script only sets two
//! values, so asking again is safe. A script that ran and was refused (`@@exit` not 0) comes back `Ok` and is judged
//! by the caller; a missing or forbidden machine and a command too long are never asked again. Never past the deadline.

use std::time::Duration;

use super::{Deadline, Runner, at, command_too_long, exec};

/// How many times [`exec_settings`] runs its exec when the exec itself fails (not when the script refuses).
pub(super) const SETTINGS_EXEC_TRIES: u32 = 4;

/// [`exec`] of `script` on `machine_id`, up to [`SETTINGS_EXEC_TRIES`] times while the exec fails on the way and the
/// deadline holds; else the last error's words.
pub(super) fn exec_settings(
    runner: &mut dyn Runner,
    machine_id: &str,
    script: &str,
    deadline: Deadline,
) -> Result<String, String> {
    let mut tries = 1;
    loop {
        match exec(runner, machine_id, script) {
            Ok(ran) => return Ok(ran),
            Err(error) => {
                let final_refusal = matches!(
                    at(&error, "code").as_str().unwrap_or_default(),
                    "vm_not_found" | "vm_forbidden"
                ) || command_too_long(&error);
                if final_refusal || tries >= SETTINGS_EXEC_TRIES || deadline.passed(runner) {
                    return Err(at(&error, "message")
                        .as_str()
                        .unwrap_or("cloud exec failed")
                        .to_owned());
                }
                let pause = deadline.bound(runner, Duration::from_secs(2 * u64::from(tries)));
                runner.pause(pause);
                tries += 1;
            }
        }
    }
}
