import { cloudStartBegun, cloudStartEnded, type CloudStartProgress } from "./cloudStartProgress";
import { cloudV2RefusalAnswer, isCloudV2Chat, type CloudV2Meta, type CloudV2Refusal } from "./cloudV2";
import { cloudLimit, type CloudLimit } from "./cloudLimit";
import { cloudSetupName } from "./cloudSetup";
import { translate } from "./i18n";
import { isAgentHome } from "./sessionList";

/// A Cloud v2 start refused after Cloud let it in. The plan gates answer before any machine (cloudV2.ts
/// `cloudV2Admission`), but some rules can only be read once the machine is up: no model login reaches it
/// (`cloud_setup_required`), a limit reached while it was placed. The bridge says such a refusal on the chat with its
/// code (`_meta["cmux.cloud"].refusal`), while the start card still shows the start. The card then ends exactly as
/// one refused at the gates does (cloudStartProgress.ts `cloudStartEnded`): Set up Cloud, the plans, the size, with
/// the prompt kept. A thread that says no refusal changes nothing, nor does a card that already ended.
///
/// `begin`: the card of a start whose card already went (the chat's first rows drew, then the machine said no): the
/// caller gives it for a chat's first prompt only, so that refusal gets its card too. Before, it had words alone.
export function cloudV2StartRefused(
  current: CloudStartProgress | undefined,
  meta: CloudV2Meta,
  begin?: () => CloudStartProgress | undefined,
): CloudStartProgress | undefined {
  if (!meta.refusal) return current;
  // The machine is up and the chat goes on in it: its page, with the line, not a card over it.
  if (cloudV2SignInLost(meta.refusal)) return current?.state === "starting" ? undefined : current;
  const from = current ?? begin?.();
  if (!from || from.state !== "starting") return current;
  // No longer a chat waiting for its first page: a start that ended, with its reason.
  const { opened: _opened, stalled: _stalled, ...start } = from;
  return cloudStartEnded(
    cloudV2RefusedFacts(start, meta.refusal.details),
    start.key,
    cloudV2RefusalAnswer(meta.refusal),
  );
}

/// The card's folder and failed step as the refusal says them. A v2 chat with no folder of this Mac (none picked, or
/// a repository cloned on the machine) is opened here in a folder of cmux's own (`agent-home/<uuid>`): the card
/// named that id as the chat's folder, and so drew a clone step for a chat that clones nothing. A repository that
/// did not clone (`details.reason` `repo_clone_failed`, `details.repo`) is the step that failed, and the folder the
/// card names; a late card began at the machine step and marked that one red.
function cloudV2RefusedFacts(start: CloudStartProgress, details: unknown): CloudStartProgress {
  let next = start;
  if (isAgentHome(start.cwd)) {
    const { folder: _folder, cwd: _cwd, ...rest } = start;
    next = { ...rest, home: true };
  }
  const { reason, repo } = (details && typeof details === "object" ? details : {}) as Record<string, unknown>;
  if (reason !== "repo_clone_failed") return next;
  const { home: _home, ...rest } = next;
  const repository = typeof repo === "string" ? repo.trim().slice(0, 160) : "";
  const name = repository
    .replace(/\/+$/, "")
    .replace(/\.git$/, "")
    .split(/[/:]/)
    .pop();
  return {
    ...rest,
    step: "folder",
    hasRepository: true,
    ...(repository ? { repository } : {}),
    ...(name ? { folder: name } : {}),
  };
}

/// A turn that ended because Cloud no longer held the person's model login, where this computer still has it (the
/// bridge's refusals.ts `heldRefusal`): the chat and its machine go on, and the next prompt brings the login along, so
/// Continue. Without `held` there is none here to send, and the refusal is Set up Cloud's.
export type CloudV2SignIn = "claude" | "codex";

export function cloudV2SignInLost(refusal: CloudV2Refusal | undefined): CloudV2SignIn | undefined {
  if (refusal?.code !== "cloud_setup_required" || refusal.details?.held !== true) return undefined;
  return refusal.details.family === "codex" ? "codex" : "claude";
}

/// Whether the chat's text ends with the refusal's words already: the line then says only what to do next.
function refusalSaid(rows: readonly unknown[] | undefined, message: string | undefined): boolean {
  if (!rows || !message) return false;
  for (let at = rows.length - 1; at >= 0 && at >= rows.length - 4; at -= 1) {
    const text = (rows[at] as { text?: unknown } | undefined)?.text;
    if (typeof text === "string" && text) return text.trimEnd().endsWith(message);
  }
  return false;
}

/// Whether the failed card `start` draws in place of the chat shown: the chat is the Cloud v2 chat its start
/// opened, and the bridge still says that refusal on it (it stands until the chat's next prompt). A v2 start opens
/// its chat before Cloud answers, so the refused start's page has a session and rows; the card drew only over a
/// chat with neither, and the refusal was the bridge's words in the transcript with no way on.
export function cloudV2RefusalCarded(
  start: CloudStartProgress | undefined,
  summary: { harness?: string; cloudV2?: CloudV2Meta } | undefined,
): boolean {
  if (start?.state !== "failed" || !start.code || !isCloudV2Chat(summary)) return false;
  // The card of a refusal that came late stays while the bridge says any refusal: once a model is connected it is a
  // plain Retry (`cloudV2RefusedConnected`), no longer the code the bridge said.
  if (start.key.startsWith(CLOUD_V2_REFUSED_KEY)) return summary?.cloudV2?.refusal !== undefined;
  return summary?.cloudV2?.refusal?.code === start.code;
}

/// A refusal on a later turn of a v2 chat (the model login expired mid-chat, a limit reached since): no start card
/// (the chat stays), a line above the composer instead. `setUp`: the refusal is one Set up Cloud answers.
/// `limit`: the refusal is a plan limit (cloudLimit.ts): the line draws the same ways past it as the start card.
/// `consent`: the turn waits for the shared-data agreement: the line's Review opens the consent sheet.
/// `lost`: the model login was gone under the turn: the line offers Continue. `said`: the chat's text says so already.
export type CloudV2TurnRefusal = {
  key: string;
  message: string;
  setUp: boolean;
  consent?: true;
  limit?: CloudLimit;
  lost?: { login: CloudV2SignIn; said: boolean };
};

export function cloudV2TurnRefusal(
  sessionId: string | undefined,
  summary: { harness?: string; cloudV2?: CloudV2Meta } | undefined,
  prompts: number,
  working: boolean | undefined,
  rows?: readonly unknown[],
): CloudV2TurnRefusal | undefined {
  const refusal = isCloudV2Chat(summary) ? summary?.cloudV2?.refusal : undefined;
  const login = cloudV2SignInLost(refusal);
  if (!sessionId || !refusal || prompts < (login ? 1 : 2) || working) return undefined;
  const limit = cloudLimit(refusal.code, refusal.details);
  return {
    key: `${sessionId}:${prompts}:${refusal.code}`,
    message: refusal.message ?? refusal.code,
    setUp: refusal.code === "cloud_setup_required" && !login,
    ...(login ? { lost: { login, said: refusalSaid(rows, refusal.message) } } : {}),
    ...(refusal.code === "cloud_inference_consent_needed" ? { consent: true as const } : {}),
    ...(limit ? { limit } : {}),
  };
}

/// The key of a card made for a refusal that came after the start's own card went (App.tsx gives it to `begin`).
/// No start is held for such a card: the chat is open, has the prompt, and ended with its machine (Cloud deletes the
/// machine of a start it refused), so a prompt sent to it again is answered "machine was deleted". Its buttons act
/// with the card's own prompt: Connect opens Settings > Cloud, Retry opens a new Cloud chat with the prompt, Run on
/// This Mac sends it to a chat here.
export const CLOUD_V2_REFUSED_KEY = "v2-refused-";

export function cloudV2RefusedKey(sessionId: string | null | undefined): string {
  return `${CLOUD_V2_REFUSED_KEY}${sessionId ?? ""}`;
}

export function cloudV2RefusedCard(start: CloudStartProgress | undefined): start is CloudStartProgress {
  return start?.state === "failed" && start.key.startsWith(CLOUD_V2_REFUSED_KEY);
}

/// The harness on this computer that runs a refused v2 chat's agent (`family`: `claude`, `codex`): the one named as
/// the family when the catalog has it, else the family's first that is not the bridge.
export function cloudV2LocalHarness(
  summary: { harness?: string; family?: string } | undefined,
  catalog: readonly { id: string; family?: string }[],
): string | undefined {
  const family = isCloudV2Chat(summary) ? summary?.family : undefined;
  if (!family) return undefined;
  const local = catalog.filter(
    (entry) => !isCloudV2Chat({ harness: entry.id }) && (entry.family ?? entry.id) === family,
  );
  return (local.find((entry) => entry.id === family) ?? local[0])?.id;
}

/// The late card once the model it asked for is connected: the refused chat cannot start again (its machine is
/// gone), so the card offers Retry, which opens a new Cloud chat with the prompt on the person's click, and Run on
/// This Mac. Its words say what changed ("Claude is connected. Retry…"), never the plain failed start's "The Cloud
/// machine didn't start": nothing failed, the chat only waits for the click. Any other card is returned as it is.
export function cloudV2RefusedConnected(start: CloudStartProgress | undefined): CloudStartProgress | undefined {
  if (!cloudV2RefusedCard(start) || !start.cloudSetup) return start;
  const begun = cloudStartBegun(start.key, start.task, undefined);
  return cloudStartEnded(begun, start.key, {
    ok: false,
    code: "cloud_start_failed",
    message: translate("cloudStart.connectedRetry", { name: cloudSetupName(start.cloudSetup.family) }),
    details: { retryable: true },
  });
}

/// A Set up Cloud card over a Cloud v2 chat whose model got connected without the card's own Connect click (in
/// Settings, with the CLI): the wait is over. The refused chat's machine is gone, so whichever card it was becomes
/// the late card's Retry (`cloudV2RefusedConnected`): a new Cloud chat with the prompt, on the person's click.
export function cloudV2SetupConnected(
  start: CloudStartProgress | undefined,
  sessionId: string | null | undefined,
): CloudStartProgress | undefined {
  if (start?.state !== "failed" || !start.cloudSetup) return start;
  const late = start.key.startsWith(CLOUD_V2_REFUSED_KEY);
  return cloudV2RefusedConnected(late ? start : { ...start, key: cloudV2RefusedKey(sessionId) });
}

/// The family whose connection the Set up Cloud card over the shown Cloud v2 chat waits for, or undefined: no such
/// card, or the chat shown is not a v2 chat (the first Cloud's card has the host's own wait).
export function cloudV2SetupAwaited(
  start: CloudStartProgress | undefined,
  summary: { harness?: string; cloudV2?: CloudV2Meta } | undefined,
): string | undefined {
  if (start?.state !== "failed" || !start.cloudSetup || !isCloudV2Chat(summary)) return undefined;
  return start.cloudSetup.family;
}

/// The backend's refusal of a model call that runs in shared-data mode before the person agreed to it
/// (cloud-ts protocol ext/model-route.ts). The start's card asks with the consent sheet instead of saying a failure.
export const CLOUD_INFERENCE_CONSENT_NEEDED = "cloud_inference_consent_needed";

/// A failed start whose way on is the consent sheet.
export function cloudV2ConsentCard(start: CloudStartProgress | undefined): start is CloudStartProgress {
  return start?.state === "failed" && start.code === CLOUD_INFERENCE_CONSENT_NEEDED;
}

/// The consent card once the person agreed: nothing failed and nothing is left to set up, so it offers Retry (a new
/// Cloud chat with the kept prompt, as `cloudV2RefusedConnected`'s) under words that say what changed. The app
/// sends the prompt again itself from the Agree press; this is the card that stays when that press could not.
export function cloudV2ConsentAgreed(
  start: CloudStartProgress | undefined,
  sessionId: string | null | undefined,
): CloudStartProgress | undefined {
  if (!cloudV2ConsentCard(start)) return start;
  const key = start.key.startsWith(CLOUD_V2_REFUSED_KEY) ? start.key : cloudV2RefusedKey(sessionId);
  return cloudStartEnded(cloudStartBegun(key, start.task, undefined), key, {
    ok: false,
    code: "cloud_start_failed",
    message: translate("cloudIncluded.agreedRetry"),
    details: { retryable: true },
  });
}

/// The consent card after "Not now": the plain Set up Cloud card for `family` (the person's own model login is the
/// other way to run this chat), with the prompt kept. Its key is the late card's, so it stays over the refused chat
/// while the bridge still says a refusal (`cloudV2RefusalCarded`).
export function cloudV2ConsentDeclined(
  start: CloudStartProgress | undefined,
  sessionId: string | null | undefined,
  family = "claude",
): CloudStartProgress | undefined {
  if (!cloudV2ConsentCard(start)) return start;
  const key = start.key.startsWith(CLOUD_V2_REFUSED_KEY) ? start.key : cloudV2RefusedKey(sessionId);
  return cloudStartEnded(cloudStartBegun(key, start.task, undefined), key, {
    ok: false,
    code: "cloud_setup_required",
    details: { family },
  });
}
