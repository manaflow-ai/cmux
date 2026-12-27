# Numbered Antigravity profiles on chat moves

Transfer preview and receive now require the requested numbered profile and its own cached sign-in status. The destination checks moved from `transfer_in.rs` to `transfer_admission.rs`. A receive checks the local cache again before it accepts files. The check adds no provider calls, background probes or idle work.

The move checks both the profile name and its numbered family, including aliases like `work`. The source manifest names the profile, family and agent. Destination health reports local profile ID and sign-in state. Neither supplies a trusted provider account ID. Two different Google accounts with identical local labels and positive health therefore look the same to this check.

A removed `antigravity-work` alias can still appear in cached health. Antigravity preflight ignores that fallback after removal. Reusing an existing ID is still unresolved. If `work` changes from family `antigravity-2` to `antigravity-6` with the same executable, a cached positive observation for the former still admits a move for the latter. `HarnessHealth` retains neither the observed family nor a profile revision. A new check and a stale row can therefore look identical at admission.
