# Numbered Antigravity profiles on chat moves

Transfer preview and receive now require the requested numbered profile and its own cached sign-in status. The destination checks moved from `transfer_in.rs` to `transfer_admission.rs`. A receive checks the local cache again before it accepts files. The check adds no provider calls, background probes or idle work.
