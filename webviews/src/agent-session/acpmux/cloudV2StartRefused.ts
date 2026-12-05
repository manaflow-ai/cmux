import { cloudStartEnded, type CloudStartProgress } from "./cloudStartProgress";
import { cloudV2RefusalAnswer, type CloudV2Meta } from "./cloudV2";

/// A Cloud v2 start refused after Cloud let it in. The plan gates answer before any machine (cloudV2.ts
/// `cloudV2Admission`), but some rules can only be read once the machine is up: no model login reaches it
/// (`cloud_setup_required`), a limit reached while it was placed. The bridge says such a refusal on the chat with its
/// code (`_meta["cmux.cloud"].refusal`), while the start card still shows the start. The card then ends exactly as
/// one refused at the gates does (cloudStartProgress.ts `cloudStartEnded`): Set up Cloud, the plans, the size, with
/// the prompt kept. Any other state of the card, and a thread that says no refusal, change nothing.
export function cloudV2StartRefused(
  current: CloudStartProgress | undefined,
  meta: CloudV2Meta,
): CloudStartProgress | undefined {
  if (!current || !meta.refusal || current.state !== "starting") return current;
  // No longer a chat waiting for its first page: a start that ended, with its reason.
  const { opened: _opened, stalled: _stalled, ...start } = current;
  return cloudStartEnded(start, start.key, cloudV2RefusalAnswer(meta.refusal));
}
