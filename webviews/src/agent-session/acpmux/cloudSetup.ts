import { CLOUD_CHATGPT_SIGN_IN_READY } from "../shared/cloudModelConnections";
import { CLOUD_SIGN_IN_ANSWERS, type CloudSignInWait } from "./cloudSignIn";
import type { CloudStartAnswer } from "./cloudRun";
import { translate } from "./i18n";

/// Cloud first use (cmux-tui/docs/model-connections.md, "Cloud first use"): the host refused a Cloud
/// start with `cloud_setup_required` because no connection serves the picker's model (CloudSetup.swift).
/// The card opens Settings > Cloud > Cloud models for that family (`cloud.setUp {key, action, family}`). Once
/// the host finds a connection, the start goes again on the click it kept, with no retyping.

export function cloudSetupName(family: string): string {
  switch (family) {
    case "claude":
      return "Claude";
    case "codex":
      return "Codex";
    case "gemini":
      return "Gemini";
    case "antigravity":
      return "Antigravity";
    case "grok":
      return "Grok";
    case "cursor":
      return "Cursor";
    case "github-copilot":
      return "GitHub Copilot";
    case "openrouter":
      return "OpenRouter";
    default:
      return family;
  }
}

function setupFamily(value: unknown): value is string {
  if (typeof value !== "string") return false;
  const len = value.length;
  if (len === 0 || len > 128) return false;
  let partLen = 0;
  for (let i = 0; i < len; i += 1) {
    const c = value.charCodeAt(i);
    if (c === 47) {
      if (partLen === 0) return false;
      partLen = 0;
      continue;
    }
    if (
      (c >= 97 && c <= 122) ||
      (c >= 65 && c <= 90) ||
      (c >= 48 && c <= 57) ||
      c === 45 ||
      c === 46 ||
      c === 58 ||
      c === 64 ||
      c === 95
    ) {
      partLen += 1;
      continue;
    }
    return false;
  }
  return partLen > 0;
}

function isSetupMachine(value: unknown): value is string {
  if (typeof value !== "string") return false;
  const len = value.length;
  if (len === 0 || len > 128) return false;
  for (let i = 0; i < len; i += 1) {
    const c = value.charCodeAt(i);
    if ((c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 95 || c === 45) {
      continue;
    }
    return false;
  }
  return true;
}

/// What the card names: the picker's agent family and its model id, when the host said one.
/// `error`: why the last set up's sign-in ended without a connection (`cloud_setup_failed`'s words).
export type CloudSetupNeed = { family: string; model?: string; machine?: string; timedOut?: true; error?: string };

/// The card's ways in, as `cloud.setUp {action}` names them (CloudSetup.Action).
export const CLOUD_SETUP_ACTIONS = ["connectChatGPT", "setUpClaude", "addKey", "openSettings"] as const;
export type CloudSetupAction = (typeof CLOUD_SETUP_ACTIONS)[number];

/// The host's refusal code for a start nothing serves.
export const CLOUD_SETUP_REQUIRED = "cloud_setup_required";

/// `cloud.setUp`'s answer when the sign-in its button ran ended without a connection: its words say why.
export const CLOUD_SETUP_FAILED = "cloud_setup_failed";

/// How long a set up waits for a connection before the card offers its buttons again: a browser
/// sign-in's deadline (`CLOUD_SIGN_IN_LIMIT_MS`) doubled, for a key pasted in Settings.
export const CLOUD_SETUP_LIMIT_MS = 600_000;

/// The refusal's details (`{family, model}`) as the card's need; undefined for anything else.
export function readCloudSetupNeed(details: unknown): CloudSetupNeed | undefined {
  if (!details || typeof details !== "object") return undefined;
  const raw = details as {
    family?: unknown;
    model?: unknown;
    machine?: unknown;
    timedOut?: unknown;
    error?: unknown;
  };
  if (!setupFamily(raw.family)) return undefined;
  const out: CloudSetupNeed = { family: raw.family };
  if (typeof raw.model === "string") {
    const trimmed = raw.model.trim();
    if (trimmed) out.model = trimmed.length > 128 ? trimmed.slice(0, 128) : trimmed;
  }
  if (isSetupMachine(raw.machine)) out.machine = raw.machine;
  if (raw.timedOut === true) out.timedOut = true;
  if (typeof raw.error === "string") {
    const trimmed = raw.error.trim();
    if (trimmed) out.error = trimmed.length > 240 ? trimmed.slice(0, 240) : trimmed;
  }
  return out;
}

/// The card's single way in: open Settings > Cloud > Cloud models for the family so the person
/// sets up the model in Cloud Settings without an inline sign-in modal.
export function cloudSetupAction(_need: CloudSetupNeed, _chatGPTReady = CLOUD_CHATGPT_SIGN_IN_READY): CloudSetupAction {
  return "openSettings";
}

/// A failed send owns Connect for its family, including while its setup is already pending.
export function connectHeldCloudSend(
  family: string,
  need: CloudSetupNeed | undefined,
  waiting: boolean,
  setUp: (action: CloudSetupAction) => void,
): boolean {
  if (!need || need.family !== family) return false;
  if (!waiting) setUp(cloudSetupAction(need));
  return true;
}

type Native = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

/// Runs `action` for start `key` on the card's click and waits for a connection serving `need`'s family,
/// ending at the first of: the host's answer, the page's withdraw, or `limitMs`. Shaped as a sign-in's
/// wait (cloudSignIn.ts), so the start goes again the same way (`startAfterSignIn`).
export function waitForCloudSetUp(
  call: Native,
  key: string,
  action: CloudSetupAction,
  need: CloudSetupNeed,
  schedule = (run: () => void) => {
    const deadline = setTimeout(run, CLOUD_SETUP_LIMIT_MS);
    return () => clearTimeout(deadline);
  },
  machine?: string,
  environment?: string,
): CloudSignInWait {
  let finish!: (end: "signedIn" | CloudStartAnswer) => void;
  const ended = new Promise<"signedIn" | CloudStartAnswer>((resolve) => {
    finish = resolve;
  });
  let over = false;
  // Not set up yet: the card again, naming the same model (and no earlier attempt's error).
  const { timedOut: _timedOut, error: _earlier, ...details } = need;
  const notReady: CloudStartAnswer = { ok: false, code: CLOUD_SETUP_REQUIRED, details };
  const end = (value: "signedIn" | CloudStartAnswer, cancel = false) => {
    if (over) return;
    over = true;
    cancelDeadline();
    // The host's wait ends with the page's: `cloud.signInCancel` cancels it and keeps no click.
    if (cancel) void call("cloud.signInCancel", {}).catch(() => undefined);
    finish(value);
  };
  const cancelDeadline = schedule(() => end({ ...notReady, details: { ...details, timedOut: true } }, true));
  const target = machine ?? need.machine;
  call("cloud.setUp", {
    key,
    action,
    family: need.family,
    ...(target ? { machine: target } : {}),
    ...(environment ? { environment } : {}),
  }).then(
    () => end("signedIn"),
    (error: unknown) => {
      const { code, userMessage, message } = (error ?? {}) as {
        code?: unknown;
        userMessage?: unknown;
        message?: unknown;
      };
      if (code === "cloud_sign_in_cancelled") return end(CLOUD_SIGN_IN_ANSWERS.withdrawn);
      // The sign-in the button ran failed (cmux#63349): the card again, saying why (acpmux's code), with Try again.
      const failed =
        code === CLOUD_SETUP_FAILED ? (typeof userMessage === "string" ? userMessage : message) : undefined;
      const why = typeof failed === "string" ? failed.trim().slice(0, 64) : "";
      end(
        why
          ? { ...notReady, details: { ...details, error: translate("cloudSetup.signInFailed", { code: why }) } }
          : notReady,
      );
    },
  );
  const withdraw = () => {
    if (over) void call("cloud.signInCancel", {}).catch(() => undefined);
    else end(CLOUD_SIGN_IN_ANSWERS.withdrawn, true);
  };
  return { ended, withdraw };
}

/// Set up Cloud's button: `pick` is in `slot` only while `retry` runs. The resend it starts reads the
/// pick then and there (App.tsx `beginCloudSend`); a retry that sent nothing (one already out or
/// resumed, an edited prompt, no start to resend) leaves no pick for a later plain Sign in to take.
export function retryWithSetUpPick<Pick>(
  slot: { current: Pick | undefined },
  pick: Pick,
  retry: () => Promise<boolean>,
): Promise<boolean> {
  slot.current = pick;
  try {
    return retry();
  } finally {
    slot.current = undefined;
  }
}
