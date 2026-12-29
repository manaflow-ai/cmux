// A send in a Cloud chat whose machine is paused, or whose link is down (the machine paused itself
// while the chat was open), wakes the machine instead of failing. The prompt leaves the composer and
// waits in the pane's hold (trustHeld.ts `hold(..., waking)`) under "Waking the machine…"; the
// native attach resumes or reconnects the machine (`cloudMachine.attach`, the paused card's Resume
// path, useCloudChatRecovery.ts `resume`), the pane connects again, and the hold sends each prompt
// once, in order, when the chat is back. A wake that fails gives the prompts back to the composer;
// a slow one keeps them held while the recovery keeps reading (useCloudChatRecovery has no deadline;
// past RESUME_SLOW_MS its card says so and offers Resume machine again).

export type CloudWakeState = {
  /// The chat runs on a Cloud machine of the account signed in (the handshake's identity).
  cloud: boolean;
  /// The chat shown, or the one the tab records while it is not listed (`missingSession`).
  chat: string | undefined;
  /// The pane can send to the chat's acpmux now: its link is up and its client took `chat.send`.
  linkUp: boolean;
  /// The machine reads paused (cloudChatRecovery.ts `cloudChatState`).
  paused: boolean;
  /// The tab's chat is not listed (the unavailable card shows).
  unavailable: boolean;
};

/// The chat a send now wakes its machine for, and waits in; undefined when it sends as usual.
export function cloudSendWakes(state: CloudWakeState): string | undefined {
  if (!state.cloud || !state.chat) return undefined;
  return !state.linkUp || state.paused || state.unavailable ? state.chat : undefined;
}

/// Leo, 2026-11-04: "as the user's selected cloud/is typing in it… that's when we can do an
/// optimistic resume". The person's keystroke in a Cloud chat whose machine the account reads as
/// paused wakes it then, so it is up (or on its way) by the time they send. Only a machine read as
/// asleep: a link that is only connecting (a chat just opened) is left alone. `woke` is the chat
/// this stretch of sleep already woke, so a wake runs once per stretch, not once per key; a send
/// then joins the wake in flight (useCloudChatRecovery `resume` runs one at a time).
export function cloudTypingWakes(
  state: CloudWakeState & { asleep: boolean; woke: string | undefined },
): string | undefined {
  if (!state.asleep) return undefined;
  const chat = cloudSendWakes(state);
  return chat !== state.woke ? chat : undefined;
}

/// Whether a send still waits on the machine as paused. The recovery's read (`recovery`, cloudChatRecovery.ts)
/// comes once a second, so after a wake it can still say `paused` while the app's link to the machine is
/// already back (`link`, machineLink.ts) and the pane's client is connected: then the machine runs, and the
/// held prompt goes now rather than a read later (cmux#66354). A link the app reads paused (a frozen machine
/// whose socket still reads up, cmux#57136) or anything short of connected leaves the read in charge.
export function cloudWakeStillPaused(
  recovery: string | undefined,
  link: { link: string } | null,
  connected: boolean,
): boolean {
  if (recovery !== "paused") return false;
  return !(connected && link?.link === "connected");
}

/// The user-facing stage of a Cloud machine wake (useCloudChatRecovery.ts, ChatUnavailableState.tsx):
/// - `wakingVm`: the VM is paused, requesting, creating, resuming, or booting.
/// - `connectingLink`: the VM is awake (`ready`, `running`, `connecting`) and the pane is
///   reconnecting its peer link to reopen the chat.
export type CloudWakeStage = "wakingVm" | "connectingLink";

const VM_WAKING_STAGES = new Set(["paused", "failed", "requesting", "creating", "booting", "resuming"]);
const LINK_CONNECTING_STAGES = new Set(["connecting", "ready", "running"]);

/// The wake progress stage while a Cloud machine resume is in flight (`resuming` true), or
/// undefined when no wake is running.
export function cloudWakeStage({
  resuming,
  machineStage,
  recovery,
}: {
  resuming: boolean;
  machineStage?: string | undefined;
  recovery?: string | undefined;
}): CloudWakeStage | undefined {
  if (!resuming) return undefined;
  if (machineStage !== undefined) {
    if (LINK_CONNECTING_STAGES.has(machineStage)) return "connectingLink";
    if (VM_WAKING_STAGES.has(machineStage)) return "wakingVm";
  }
  return recovery === "live" ? "connectingLink" : "wakingVm";
}

/// Catalog key for a wake progress stage (`Waking VM…` -> `Connecting peer link…`).
export function cloudWakeStageKey(
  stage: CloudWakeStage,
): "unavailable.wake.wakingVm" | "unavailable.wake.connectingLink" {
  return stage === "connectingLink" ? "unavailable.wake.connectingLink" : "unavailable.wake.wakingVm";
}
