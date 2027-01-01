import { agentName } from "./agents";
import { failureCopy, failureKind } from "./failureCopy";
import { isRawDaemonText, peerLinkFailure, peerLinkLine } from "./hostLine";
import { knownRefusalText, startErrorMessage } from "./transportErrors";
import type { Translate } from "./i18n";
import { INSTALL_COMMANDS } from "./harnesses/harnessRows";
import { refusedReason, refusedText, unnamedRefusedText } from "./startRefusedText";
import {
  CMUX_ROUTER_HARNESS,
  HARNESS_MISSING,
  ROUTE_UNAVAILABLE,
  SIGN_IN_REQUIRED,
  startRefusalAction,
} from "./startRefusal";

/// The start-failed card's words (SwitchNotice.tsx): one plain sentence, the agent's raw words for
/// Details, and Install when the agent is missing and cmux knows its installer (Lawrence, 2026-11-07:
/// "better error messages in the chat ui itself"). A cmux-tui refusal with its own way out
/// (startRefusal.ts) stays the sentence, no Details. Other failures are classified like a failed turn
/// (failureCopy.ts): "connect ECONNREFUSED" reads "could not reach its server".
export type StartFailureView = {
  sentence: string;
  /// The raw words, for Details and Copy error; none when the sentence is already them.
  detail?: string;
  /// The command Install runs in a terminal tab.
  install?: string;
  /// The agent is not on the machine: a surface without a terminal (New Tab) still offers Install
  /// through Agents setup, which installs it and continues the draft.
  notInstalled?: true;
  /// The sentence is only "<agent> couldn't start.": the reason is all in `detail`. A surface with
  /// no Details (the pane's notice row) says the reason in its one line.
  unexplained?: true;
};

/// Spawn words for a missing binary: the spawn's `ENOENT`, a shell's "command not found", acpmux's
/// "is not installed". A missing file or folder the agent names is not a missing agent (`MISSING_FOLDER`).
const NOT_INSTALLED =
  /\bspawn\b[^\n]*(?:\bENOENT\b|no such file or directory)|command not found|executable (?:file )?not found|not found in \$?PATH|\bis not installed\b/i;
const MISSING_FOLDER = /\b(?:cwd|current_dir|working (?:dir|directory|folder)|folder)\b/i;

/// Prose for a person: whole sentences ending in a period, with no error machinery (`word:` prefix,
/// errno or all-caps code, hex, call, path, URL, frame).
const MACHINERY =
  /:\s|\b[A-Z]{2,}[A-Z_0-9]*\b|\b[Oo]s error\b|\berrno\b|0x[0-9a-fA-F]+|[\w-]+\.[\w-]+\(|\/\w+\/|https?:\/\/|\bat \S+:\d+/;
const END_PUNCT = /[.!?]$/;

function hasAtLeastSpaces(text: string, minSpaces: number): boolean {
  let count = 0;
  for (let i = 0; i < text.length; i += 1) {
    if (text.charCodeAt(i) === 32) {
      count += 1;
      if (count >= minSpaces) return true;
    }
  }
  return false;
}

function writtenForPeople(text: string): boolean {
  return END_PUNCT.test(text) && !text.includes("\n") && hasAtLeastSpaces(text, 3) && !MACHINERY.test(text);
}

/// Codes of a start that never reached the agent because the page's line to acpmux was down:
/// no daemon (`transport.connect_failed`, `transport.no_connection`), closed socket
/// (`transport.closed`, an overflow), or no open connection (`native.not_connected`). Also given by
/// harnessSwitch.ts to a start dropped before acpmux answered (direct.ts `rejectPending`,
/// `interrupted`), since its own `native.timed_out` is also a deadline's.
export const START_CONNECTION_LOST = "start.connection_lost";

const SERVICE_UNREACHABLE = new Set([
  START_CONNECTION_LOST,
  "native.not_connected",
  "transport.connect_failed",
  "transport.no_connection",
  "transport.closed",
  "transport.stale_connection",
  "transport.inbound_overflow",
  "transport.outbound_overflow",
]);

/// A start that failed only because the line to acpmux was down: nothing the person can do, so the
/// switch restarts by itself on the next connection instead of failing with "Try again" (Leo,
/// 2026-11-12, after a reboot: "if we do the recovery needs to be a lot better and it shouldn't talk
/// so much nonsense", and on a Try again line: "try what? no, it should just automatically do stuff").
export function isConnectionLoss(error: unknown): boolean {
  const code = startFailureCode(error);
  return code !== undefined && SERVICE_UNREACHABLE.has(code);
}

/// Codes whose card already says everything (startFailureSentence's own views).
const CODED = new Set([SIGN_IN_REQUIRED, HARNESS_MISSING, ROUTE_UNAVAILABLE]);

type StartFailure = {
  harness: string;
  name: string;
  error?: string;
  code?: string;
  signInExpired?: true;
  /// What actually failed, for Details and the log (`startFailureCause`).
  cause?: string;
};

/// The card's words, with the `cause` under Details whenever the sentence does not already say it:
/// a start failure never ends at a sentence with nothing behind it (#44964).
export function startFailureView(t: Translate, switching: StartFailure): StartFailureView {
  const view = startFailureSentence(t, switching);
  const cause = switching.cause?.trim();
  // A refusal with its own way out (startRefusal.ts) is written for people and keeps its view's Details.
  if (startRefusalAction(switching.code) || CODED.has(switching.code ?? "")) return view;
  if (view.detail || !cause || view.sentence.includes(cause)) return view;
  return { ...view, detail: cause };
}

/// What failed at a start, for Details, Copy error and the log: the failure's message, then the
/// fields that tell failures apart (code, acpmux reason and kind, refused method, host or acpmux
/// detail such as the refused param). None when only an empty message exists.
export function startFailureCause(error: unknown): string | undefined {
  const typed = (typeof error === "object" && error !== null ? error : {}) as Record<string, unknown>;
  // A start HarnessSwitch already failed hands back its cause.
  if (typeof typed.startCause === "string" && typed.startCause) return typed.startCause;
  const message = error instanceof Error ? error.message : typeof error === "string" ? error : "";
  const field = (key: string) => (typeof typed[key] === "string" && typed[key] ? (typed[key] as string) : undefined);
  const code = typeof typed.code === "number" ? String(typed.code) : field("code");
  const reason = field("reason");
  const errorKind = field("errorKind");
  const method = field("method");
  let facts = "";
  if (code) facts = `code ${code}`;
  if (reason && reason !== code) facts = facts ? `${facts}, reason ${reason}` : `reason ${reason}`;
  if (errorKind) facts = facts ? `${facts}, kind ${errorKind}` : `kind ${errorKind}`;
  if (method) facts = facts ? `${facts}, method ${method}` : `method ${method}`;
  const trimmed = message.trim();
  const detail = field("detail");
  const line = trimmed ? (detail && detail !== trimmed ? `${trimmed}: ${detail}` : trimmed) : (detail ?? "");
  const suffix = facts ? `(${facts})` : "";
  const text = line ? (suffix ? `${line} ${suffix}` : line) : suffix;
  return text || undefined;
}

/// A failed start's code for the card: the failure's own, except a connection dropped while acpmux
/// started the agent (direct.ts `rejectPending`, `interrupted`), which reads `START_CONNECTION_LOST`
/// because `native.timed_out` is also a deadline's.
export function startFailureCode(error: unknown): string | undefined {
  const typed = error as { code?: unknown; interrupted?: unknown; startCode?: unknown } | undefined;
  // A start HarnessSwitch already failed hands back its code.
  if (typeof typed?.startCode === "string") return typed.startCode;
  if (typed?.interrupted === true) return START_CONNECTION_LOST;
  // acpmux answers with a numeric code and names the refusal in `reason`: one with its own sentence
  // (startRefusedText.ts) is the card's code.
  return typeof typed?.code === "string" ? typed.code : refusedReason(error);
}

/// Logs a failed start (`console.error` reaches the unified log, ConsoleErrorCapture), with the chat
/// it was starting: `none` before acpmux made one.
export function logStartFailure(harness: string, sessionId: string | undefined, cause: string | undefined): void {
  console.error(`agent pane: couldn't start ${harness} session=${sessionId ?? "none"}: ${cause ?? "no error"}`);
}

/// Codes of a start that never reached the agent because acpmux was away: the pane's host line
/// already says so, so a sessionless send's start adds nothing (sendFailure.ts `host-away`, Leo
/// 2026-11-12); the log still has it.
const HOST_AWAY = new Set(["native.timed_out", ...SERVICE_UNREACHABLE]);

/// Whether a failed start clears by itself when asked again: it never reached the agent because the
/// line to acpmux was down (`HOST_AWAY`). The pane restarts it on its own (App.tsx, autoRetry.ts
/// `useAutoRetry`), drawing no card, only "Still trying to start <agent>…" once it lasts (Leo,
/// 2026-11-22: "vacuous decisions like that should be just done").
export function startFailureClearsByItself(code: string | undefined): boolean {
  return code !== undefined && HOST_AWAY.has(code);
}

/// A sessionless chat's start overtaken by another chat's selection or the page closing
/// (direct.ts `ensureSession`): no failure of the chat now shown.
export function isStartSuperseded(error: unknown): boolean {
  return (error as { superseded?: unknown } | null)?.superseded === true;
}

/// Words written for people, safe as a notice's reason: one short line, no code, path, stack or
/// protocol text (`hostLine.ts` `isRawDaemonText`, `MACHINERY`). acpmux refusals often lack a period
/// ("agent launch is disabled in this build session").
function plainReason(text: string | undefined): string | undefined {
  const words = text?.trim();
  if (!words || words.length > 160 || words.includes("\n") || !hasAtLeastSpaces(words, 3)) return undefined;
  return MACHINERY.test(words) || isRawDaemonText(words) ? undefined : words;
}

/// A chat's first send that started its own session (direct.ts `ensureSession`, no HarnessSwitch)
/// and failed: logs the cause and returns the notice line, or nothing for a start that waited for
/// acpmux (`HOST_AWAY`). Previously the prompt came back with no word of why (#44964). The notice
/// row has no Details, so the line carries the reason when it is plain words; raw text stays in the
/// log. `harness`: the agent the send started, if known.
export function startFailureNotice(t: Translate, harness: string | undefined, error: unknown): string | undefined {
  const cause = startFailureCause(error);
  logStartFailure(harness ?? "agent", undefined, cause);
  const code = startFailureCode(error);
  if (code && HOST_AWAY.has(code)) return undefined;
  // A peer chat whose machine is down names the machine, as its sends do.
  const peer = peerLinkFailure(error);
  if (peer) return peerLinkLine(peer, t);
  // A refusal that starting again does not change says what the person can do, whatever the agent.
  const refused = refusedText(t, code);
  if (refused) return refused;
  const known = knownRefusalText(error, "transport.intentInvalidStart");
  if (!harness) {
    const reason = known ?? plainReason(startErrorMessage(error));
    // retry-prompt-ok: a start that failed for its own reason; Retry starts again.
    return reason ? t("switch.failedUnnamed", { reason }) : (unnamedRefusedText(t, error) ?? t("chat.newFailed"));
  }
  const name = agentName(harness);
  const switching: Parameters<typeof startFailureView>[1] = {
    harness,
    name,
    error: startErrorMessage(error) || t("switch.unknownError"),
  };
  if (code) switching.code = code;
  if (cause) switching.cause = cause;
  const view = startFailureView(t, switching);
  if (!view.unexplained) return view.sentence;
  const reason = plainReason(view.detail);
  return reason ? t("switch.failed", { agent: name, reason }) : view.sentence;
}

/// The line for a new chat that did not start on another machine, and its cause in the log: the
/// machine that is down, the pane's or the host's own sentence, what the person can do about a refusal
/// that stays (startRefusedText.ts), else the general one.
export function peerStartFailureText(t: Translate, error: unknown): string {
  logStartFailure("agent", undefined, startFailureCause(error));
  const known = knownRefusalText(error);
  if (known) return known;
  // The host words another machine's typed refusal in the app's language (AgentRemoteStartRefusal).
  const code = startFailureCode(error);
  if (code?.startsWith("agent_session.") && error instanceof Error && error.message) return error.message;
  const peer = peerLinkFailure(error);
  // retry-prompt-ok: starting a chat again makes a new session.
  return peer ? peerLinkLine(peer, t) : (unnamedRefusedText(t, error) ?? t("chat.newFailed"));
}

function startFailureSentence(t: Translate, switching: StartFailure): StartFailureView {
  // The code and acpmux's words are the `cause`, which startFailureView puts under Details.
  const refused = refusedText(t, switching.code);
  if (refused) return { sentence: refused };
  if (switching.code && SERVICE_UNREACHABLE.has(switching.code))
    // Not shown by SwitchNotice: the pane restarts on its own (startFailureClearsByItself).
    // newtab/StartFailure still shows it.
    return { sentence: t("switch.serviceUnreachable", { agent: switching.name }) };
  if (switching.code === SIGN_IN_REQUIRED) return signInView(t, switching);
  if (switching.code === HARNESS_MISSING) return missingView(t, switching);
  if (switching.code === ROUTE_UNAVAILABLE) return routeView(t, switching);
  // The switch's stand-in "unknown error" is not worth a Details.
  const words = switching.error?.trim();
  const raw = words && words !== t("switch.unknownError") ? words : undefined;
  if (!raw) return { sentence: t("turn.failure.spawnFailed", { harness: switching.name }) };
  // A refusal with its own way out is written for people: it stays the sentence.
  if (startRefusalAction(switching.code))
    return { sentence: t("switch.failed", { agent: switching.name, reason: raw }) };
  const kind = failureKind(raw, { name: switching.name, harness: switching.harness }, switching.code);
  if ((kind === "spawn-failed" || kind === "other") && NOT_INSTALLED.test(raw) && !MISSING_FOLDER.test(raw)) {
    const install = INSTALL_COMMANDS[switching.harness];
    const out: StartFailureView = {
      sentence: t("switch.notInstalled", { agent: switching.name }),
      detail: raw,
      notInstalled: true,
    };
    if (install) out.install = install;
    return out;
  }
  // A sentence written for people (cmux-tui's "build-box did not start the agent in time. Try
  // again.") stays the sentence, after the not-installed check above.
  if (writtenForPeople(raw)) return { sentence: t("switch.failed", { agent: switching.name, reason: raw }) };
  // An unknown failure at start is a failed start, not "had a problem and stopped".
  if (kind === "other") {
    // Plain-word unclassified failures go in the sentence; only under Details nobody learned why
    // (#44964). Raw text stays under Details.
    const reason = plainReason(raw);
    if (reason) return { sentence: t("switch.failed", { agent: switching.name, reason }), detail: raw };
    return { sentence: t("turn.failure.spawnFailed", { harness: switching.name }), detail: raw, unexplained: true };
  }
  return {
    sentence: failureCopy(t, raw, { name: switching.name, harness: switching.harness }, switching.code),
    detail: raw,
  };
}

/// A start whose agent is not signed in (hq#11225): names the agent and the expired sign-in, with
/// the agent's or host's words under Details. Sign in is the card's action (startRefusal.ts), so the
/// sentence names only the cause.
function signInView(t: Translate, switching: { name: string; error?: string; signInExpired?: true }): StartFailureView {
  const agent = switching.name.trim();
  const sentence = !agent
    ? t("switch.signInRequiredUnnamed")
    : t(switching.signInExpired ? "switch.signInExpired" : "switch.signInRequired", { agent });
  return withDetail(t, sentence, switching.error);
}

/// The refusal's own words under Details, unless they add nothing.
function withDetail(t: Translate, sentence: string, error: string | undefined): StartFailureView {
  const words = error?.trim();
  const detail = words && words !== t("switch.unknownError") && words !== sentence ? words : undefined;
  return detail ? { sentence, detail } : { sentence };
}

/// A start of an agent the machine lacks (`agent_session.harness_missing`, hq#11225): names the
/// agent as a spawn that found no CLI reads, with Install where cmux knows its installer
/// (SwitchNotice offers it only for a chat on this Mac).
function missingView(t: Translate, switching: { harness: string; name: string; error?: string }): StartFailureView {
  const agent = switching.name.trim();
  const sentence = agent ? t("switch.notInstalled", { agent }) : t("switch.notInstalledUnnamed");
  const install = INSTALL_COMMANDS[switching.harness];
  const out: StartFailureView = { ...withDetail(t, sentence, switching.error), notInstalled: true };
  if (install) out.install = install;
  return out;
}

/// A start whose model route cannot serve it (`agent_session.route_unavailable`, hq#11225). The
/// cmux router is named as the router; any other agent by its route. Holds as long as the refusal
/// does: it comes only when the route truly cannot serve the start.
function routeView(t: Translate, switching: { harness: string; name: string; error?: string }): StartFailureView {
  const agent = switching.name.trim();
  const sentence =
    switching.harness === CMUX_ROUTER_HARNESS
      ? t("switch.routerUnavailable")
      : agent
        ? t("switch.routeUnavailable", { agent })
        : t("switch.routeUnavailableUnnamed");
  return withDetail(t, sentence, switching.error);
}
