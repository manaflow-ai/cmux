// autocloud.localShare's bounds (schemas/settings/source/machines.json): a whole percent of this Mac
// AutoCloud may use, 1-99, 50 unset (Leo, 2026-11-29: "say like minimum 1%, maximum 99%"). Rust
// holds and clamps the number; LocalShareSlider and its callers only keep what they draw in range.
export const LOCAL_SHARE_MIN = 1;
export const LOCAL_SHARE_MAX = 99;
export const LOCAL_SHARE_DEFAULT = 50;

/// A whole percent inside the slider's ends; anything not a number draws as the default.
export const clampShare = (percent: number) =>
  Number.isFinite(percent)
    ? Math.min(Math.max(Math.round(percent), LOCAL_SHARE_MIN), LOCAL_SHARE_MAX)
    : LOCAL_SHARE_DEFAULT;
