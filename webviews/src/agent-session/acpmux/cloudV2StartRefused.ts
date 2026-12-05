import { cloudStartEnded, type CloudStartProgress } from "./cloudStartProgress";
import { cloudV2RefusalAnswer, isCloudV2Chat, type CloudV2Meta } from "./cloudV2";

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
  const from = current ?? begin?.();
  if (!from || from.state !== "starting") return current;
  // No longer a chat waiting for its first page: a start that ended, with its reason.
  const { opened: _opened, stalled: _stalled, ...start } = from;
  return cloudStartEnded(start, start.key, cloudV2RefusalAnswer(meta.refusal));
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
  return summary?.cloudV2?.refusal?.code === start.code;
}

/// A refusal on a later turn of a v2 chat (the model login expired mid-chat, a limit reached since): no start card
/// (the chat stays), a line above the composer instead. `setUp`: the refusal is one Set up Cloud answers.
export type CloudV2TurnRefusal = { key: string; message: string; setUp: boolean };

export function cloudV2TurnRefusal(
  sessionId: string | undefined,
  summary: { harness?: string; cloudV2?: CloudV2Meta } | undefined,
  prompts: number,
  working: boolean | undefined,
): CloudV2TurnRefusal | undefined {
  const refusal = isCloudV2Chat(summary) ? summary?.cloudV2?.refusal : undefined;
  if (!sessionId || !refusal || prompts < 2 || working) return undefined;
  return {
    key: `${sessionId}:${prompts}:${refusal.code}`,
    message: refusal.message ?? refusal.code,
    setUp: refusal.code === "cloud_setup_required",
  };
}
