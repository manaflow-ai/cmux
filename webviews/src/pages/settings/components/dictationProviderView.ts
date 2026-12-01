// The dictation card's plain helpers (DictationProviderCard.tsx draws them): its anchor row, the
// status line's words and which shape a state draws. A sibling .ts so the card file exports only
// components (Fast Refresh).
import type { DictationError, DictationState } from "../ops";
import { t } from "../strings";

export const DICTATION_SOURCE_KEY = "agentPane.dictationSource";
export const DICTATION_ENGINE_KEY = "agentPane.dictationEngine";
export const DICTATION_ENGINE_URL_KEY = "agentPane.dictationEngineURL";
export const DICTATION_ENGINE_MODEL_KEY = "agentPane.dictationEngineModel";

/** The dictation rows the card draws under, in their order on the card. */
const DICTATION_ROWS = [
  DICTATION_SOURCE_KEY,
  DICTATION_ENGINE_KEY,
  DICTATION_ENGINE_URL_KEY,
  DICTATION_ENGINE_MODEL_KEY,
];

/** The row the card draws under: the last dictation row among `rows` (a card's rows and its More
 * Options rows together), so the card follows the engine's rows wherever the page puts them. */
export function dictationCardAnchor(rows: readonly { key: string }[]): string | null {
  let anchor: string | null = null;
  let rank = -1;
  for (const row of rows) {
    const at = DICTATION_ROWS.indexOf(row.key);
    if (at > rank) {
      rank = at;
      anchor = row.key;
    }
  }
  return anchor;
}

/** What the status line under the card says. */
export type DictationStatus =
  | { kind: "idle" }
  | { kind: "checking" }
  | { kind: "connected" }
  | { kind: "failed"; error: DictationError }
  | { kind: "refused"; message: string };

/** `url`'s host (with its port), the part a person recognises; the URL as it is when it does not parse. */
export function dictationHost(url: string): string {
  try {
    return new URL(url).host || url;
  } catch {
    return url;
  }
}

/** A check's failure in plain words, each saying what to do. */
export function dictationErrorText(error: DictationError, state: DictationState): string {
  const host = dictationHost(state.url);
  switch (error.code) {
    case "key_missing":
      return t("settingsPage.dictationEngine.error.keyMissing");
    case "key_invalid":
      return t("settingsPage.dictationEngine.error.keyInvalid");
    case "offline":
      return t("settingsPage.dictationEngine.error.offline", host);
    case "timeout":
      return t("settingsPage.dictationEngine.error.timeout", host);
    case "rate_limited":
      return t("settingsPage.dictationEngine.error.rateLimited");
    case "bad_endpoint":
      return t("settingsPage.dictationEngine.error.badEndpoint");
    case "rejected":
      return error.detail.trim()
        ? t("settingsPage.dictationEngine.error.rejected", error.detail.trim())
        : t("settingsPage.dictationEngine.error.rejectedNoDetail");
    case "provider_error":
      return t("settingsPage.dictationEngine.error.providerError");
    case "bad_response":
      return t("settingsPage.dictationEngine.error.badResponse");
    case "not_configured":
      return t("settingsPage.dictationEngine.error.notConfigured");
    default:
      return t("settingsPage.dictationEngine.error.other");
  }
}

/** Which of the card's shapes `state` draws. */
export type DictationView = "onDevice" | "keyless" | "needsUrl" | "keyForm" | "keySaved";

export function dictationView(state: DictationState): DictationView {
  if (state.wire === "builtin" || state.engine === "onDevice") return "onDevice";
  if (state.key === "none") return "keyless";
  if (!state.keyAccount) return "needsUrl";
  return state.hasKey ? "keySaved" : "keyForm";
}
