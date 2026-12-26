// The pane-native transport's refusals (the Swift host checks every frame the page sends:
// .cmux-scratch/pane-protocol/pane-native-transport-review.md). They arrive as a JSON-RPC error
// whose data.code is `transport.*` (direct.ts copies it to `error.code`), or as a native reply's
// code (NativeError). The text is chosen by that code, never by the message, in the pane's language.
import { translate, type StringKey } from "./i18n";

const TRANSPORT_TEXT: Record<string, StringKey> = {
  "transport.gesture_required": "transport.gestureRequired",
  "transport.path_outside_roots": "transport.pathOutsideRoots",
  // A folder or file that is not there: never the generic "The app refused this request."
  // (a Codex start after a reboot named a wiped folder and read as a dead end).
  "transport.path_invalid": "transport.pathInvalid",
  "transport.person_required": "transport.personRequired",
  "transport.session_not_in_pane": "transport.sessionNotInPane",
  "transport.intent_invalid": "transport.intentInvalid",
  "transport.mode_not_confirmed": "transport.modeNotConfirmed",
  "transport.full_access_off": "transport.fullAccessOff",
};

// acpmux's own refusals (`data.reason`, which direct.ts copies to `error.reason`) that read the
// same as the pane host's: start_mode.rs refuses full access with `full_access_off`, and
// hub/person.rs an allow from a client that is not the person at the app with
// `permission.person_required`.
const DAEMON_REASON_CODE: Record<string, string> = {
  full_access_off: "transport.full_access_off",
  "permission.person_required": "transport.person_required",
};

function refusalCode(error: unknown): unknown {
  if (typeof error !== "object" || error === null) return undefined;
  const { code, reason } = error as { code?: unknown; reason?: unknown };
  if (typeof code === "string" && code.startsWith("transport.")) return code;
  return (typeof reason === "string" ? DAEMON_REASON_CODE[reason] : undefined) ?? code;
}

/// The folder a `transport.path_invalid` names as gone (reason `path.missing`, AcpmuxPathPolicy):
/// the relay's refusal carries it as `detail`, a native reply (`workspace.useFolder`) in `details.path`.
export function missingFolder(error: unknown): string | undefined {
  if (typeof error !== "object" || error === null) return undefined;
  const typed = error as { code?: unknown; reason?: unknown; detail?: unknown; details?: unknown };
  if (typed.code !== "transport.path_invalid") return undefined;
  if (typed.reason === "path.missing" && typeof typed.detail === "string" && typed.detail) return typed.detail;
  const details = typed.details as { reason?: unknown; path?: unknown } | undefined;
  return details?.reason === "path.missing" && typeof details.path === "string" && details.path
    ? details.path
    : undefined;
}

/// Whether the pane's host or acpmux refused the request with a reason the user should see.
export function isHostRefusal(error: unknown): boolean {
  const code = refusalCode(error);
  return typeof code === "string" && code.startsWith("transport.");
}

// acpmux's refusals the pane words itself (`data.reason`; the daemon's message stays English for
// its CLI): the folder-trust gate (server/trust_gate.rs, hub/pool/mod.rs). They are not host
// refusals: the pane's trust route asks the question.
const DAEMON_REASON_TEXT: Record<string, StringKey> = {
  "trust.pending": "error.trustPending",
  "trust.untrusted": "error.trustUntrusted",
  // A Stop from a link that is not the chat's owner (remote_guard/cancel_owner.rs).
  "remote.session_cancel_ownership": "error.stopOwnerOnly",
  // A sub-session start (a plan build's worktree) refused at the chat's open sub-session limit
  // (hub/subsessions.rs): acpmux's message is written for the agent, the person reads this.
  "subsessions.width_limit": "error.subsessionsFull",
  // A remote link's folder outside the machine's webRoots and known projects
  // (server/remote_guard.rs `outside_roots`): a save that can never pass reads as one.
  "remote.cwd_outside_roots": "error.cwdOutsideRoots",
  // Switch to Chat on a terminal whose conversation one process runs (hub/terminal_owner.rs): the
  // terminal's agent did not quit, or the program in front there is not the agent.
  "terminal.still_runs": "error.terminalStillRuns",
  "terminal.not_agent": "error.terminalNotAgent",
  // The terminal's idle agent still runs a process it started, and nobody agreed to end it.
  "terminal.works_below": "error.terminalWorksBelow",
  // The copy here of a chat that runs in Cloud, or is on its way there (hub/in_cloud.rs): acpmux's
  // message names the thread and a command, for its CLI.
  "chat.in_cloud": "error.inCloud",
  "chat.moving_to_cloud": "error.movingToCloud",
  // Cloud was asked to take it and never said whether it did.
  "chat.waiting_for_cloud": "error.waitingForCloud",
};

// What a malformed-request refusal blocked, by the method the host names (`data.method`): the
// line says that much ("cmux blocked opening this chat"), not just "Something went wrong" (#42460:
// every chat typed on New Tab failed with the generic line, and nothing said the chat's open was
// what the app refused). Any other method keeps the generic text.
const INTENT_INVALID_TEXT: Record<string, StringKey> = {
  // Only the chat's own open: `_acpmux/watch` (the session list) and `_acpmux/events` (an older
  // page) are no chat the person opened, and keep the generic line.
  "_acpmux/attach": "transport.intentInvalidOpen",
  "session/new": "transport.intentInvalidStart",
  "session/load": "transport.intentInvalidStart",
  "session/resume": "transport.intentInvalidStart",
  "session/prompt": "transport.intentInvalidSend",
  "session/set_mode": "transport.intentInvalidSetting",
  "session/set_config_option": "transport.intentInvalidSetting",
  "session/set_model": "transport.intentInvalidSetting",
};

function intentInvalidKey(error: unknown, fallback: StringKey): StringKey {
  const method = typeof error === "object" && error !== null ? (error as { method?: unknown }).method : undefined;
  return typeof method === "string" && Object.hasOwn(INTENT_INVALID_TEXT, method)
    ? INTENT_INVALID_TEXT[method]!
    : fallback;
}

/// The text to show for `error`: a transport refusal's own text (a code without one reads as the
/// generic refusal, never the host's English message), acpmux's worded reasons, else the error's
/// message.
export function errorMessage(error: unknown): string {
  return knownRefusalText(error) ?? (error instanceof Error ? error.message : typeof error === "string" ? error : "");
}

/// The pane's own words for a refusal it knows (a transport code, an acpmux reason it words), else
/// undefined: the text a notice may say after "Couldn't …". Any other failure's message is the
/// daemon's, the bridge's or the browser's ("Failed to fetch"), for the log or Details, never the line.
export function knownRefusalText(
  error: unknown,
  intentInvalid: StringKey = "transport.intentInvalid",
): string | undefined {
  const reason = typeof error === "object" && error !== null ? (error as { reason?: unknown }).reason : undefined;
  const reasonKey = typeof reason === "string" ? DAEMON_REASON_TEXT[reason] : undefined;
  if (reasonKey) return translate(reasonKey);
  const code = refusalCode(error);
  const key =
    typeof code === "string"
      ? (TRANSPORT_TEXT[code] ?? (code.startsWith("transport.") ? "transport.refused" : undefined))
      : undefined;
  if (key) {
    // A malformed request is the pane's bug, not the user's: log it, show the generic text.
    if (code === "transport.intent_invalid") {
      console.error("agent pane: the host refused a request", error);
      return translate(intentInvalidKey(error, intentInvalid));
    }
    const missing = missingFolder(error);
    if (missing) return translate("transport.pathMissing", { path: missing });
    return translate(key);
  }
  return undefined;
}

/// The text for a failed chat start (harnessSwitch.ts): as `errorMessage`, but a malformed-request
/// refusal of a method the line does not name (a gesture ticket, a request with no `method`) still
/// says the start was blocked, never "Something went wrong, so that didn't go through." (#44964).
export function startErrorMessage(error: unknown): string {
  return (
    knownRefusalText(error, "transport.intentInvalidStart") ??
    (error instanceof Error ? error.message : typeof error === "string" ? error : "")
  );
}

/// "Couldn't switch to {mode}." (or model) for a pick the agent or acpmux refused, with the pane's
/// own reason when it knows one. The agent's own words go to the log: a transcript line has no
/// Details to keep them behind, and a bare "?" once stood where they were missing.
export function switchFailedText(kind: "mode" | "model", name: string, error: unknown): string {
  const reason = knownRefusalText(error);
  if (!reason) console.warn(`agent pane: switching to ${name} was refused`, error);
  if (kind === "mode")
    return reason
      ? translate("switch.modeFailed", { mode: name, reason })
      : translate("switch.modeFailedPlain", { mode: name });
  return reason
    ? translate("switch.modelFailed", { model: name, reason })
    : translate("switch.modelFailedPlain", { model: name });
}

/// "Couldn't set {option} to {value}: {reason}" for a held pick of a start (its level, its machine size) the host
/// refused: the option and the choice by the names the menu showed, so the person knows which pick to make again.
/// Before, the line was the bare reason ("Click the choice again to apply it.") and named no choice. A pick whose
/// option the chat does not name (`option` undefined) keeps the bare reason.
export function optionFailedText(option: string | undefined, value: string, error: unknown): string {
  const reason = errorMessage(error);
  return option ? translate("switch.optionFailed", { option, value, reason }) : reason;
}

/// A New Tab start that ended because it was cancelled, not because it failed: Not now on the
/// folder's Trust question, a newer folder request, or another chat or another start taking the page
/// before it finished. Its sender settles (the page can send again), and no notice calls it a failure.
const START_CANCELLED = "start.cancelled";

export function startCancelled(): Error {
  return Object.assign(new Error(translate("switch.cancelled")), { code: START_CANCELLED });
}

export function isStartCancelled(error: unknown): boolean {
  return typeof error === "object" && error !== null && (error as { code?: unknown }).code === START_CANCELLED;
}
