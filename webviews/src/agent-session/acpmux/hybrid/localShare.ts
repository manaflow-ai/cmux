// autocloud.localShare's bounds (schemas/settings/source/machines.json): a whole percent of this Mac
// AutoCloud may use, 1-99, 50 unset. LocalShareSlider and its callers read them from here.
export const LOCAL_SHARE_MIN = 1;
export const LOCAL_SHARE_MAX = 99;
export const LOCAL_SHARE_DEFAULT = 50;

export const clampShare = (percent: number) =>
  Math.min(Math.max(Math.round(percent), LOCAL_SHARE_MIN), LOCAL_SHARE_MAX);
