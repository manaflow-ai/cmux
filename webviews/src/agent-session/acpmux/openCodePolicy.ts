// Composer-only picks. Neither id is a native OpenCode agent or a new-chat default.
export const OPEN_CODE_ASK = "cmux-opencode-ask";
export const OPEN_CODE_FULL = "cmux-opencode-full-access";

export function openCodePolicy(modeId: string) {
  if (modeId === OPEN_CODE_ASK) return "ask";
  if (modeId === OPEN_CODE_FULL) return "approve-all";
  return undefined;
}
