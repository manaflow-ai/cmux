// Session Info's AutoCloud share of this Mac (autocloud.localShare): what App hands down to the slider
// in Remote Control's row (hybrid/LocalShareSlider.tsx) and to the native panel's row (native/environment.ts).
export type SessionInfoLocalShare = {
  /// The share the host holds, a whole percent 1-99 (chatDisplay.ts useLocalShare).
  value: number;
  /// A release: writes autocloud.localShare (chatDisplay.ts setLocalShare).
  onCommit: (percent: number) => void;
  /// No plan or signed out (p3's useCloudGate): drawn still; Session Info's one upsell row says why.
  disabled: boolean;
};
