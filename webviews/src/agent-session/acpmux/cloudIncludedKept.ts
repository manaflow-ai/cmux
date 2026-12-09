// The last answer about the plan's included models that any page of the app heard, kept in the page's storage:
// a new page draws from it at once (cloudV2Inference.ts `keepAcrossPages`), and a page already open takes a newer
// one as it is written (its `storage` listener). Settings writes here too when it changes the data tier, so a chat
// that is open follows the change. Only this key and its write: nothing here reads a tier or decides one.
export const CLOUD_INCLUDED_KEPT_KEY = "cmux.acpmux.cloudIncluded.last";

/// When it was written. An answer kept longer than CLOUD_INCLUDED_KEPT_MS is no guess worth drawing (a model
/// renamed since, a mode changed on another machine): the page asks instead.
const AT_KEY = `${CLOUD_INCLUDED_KEPT_KEY}.at`;
export const CLOUD_INCLUDED_KEPT_MS = 30 * 60_000;

/// The kept answer's JSON while it is fresh enough to draw from, else null.
export function keptCloudIncluded(now = Date.now()): string | null {
  try {
    const at = Number(localStorage.getItem(AT_KEY));
    if (!Number.isFinite(at) || at <= 0 || now - at > CLOUD_INCLUDED_KEPT_MS) return null;
    return localStorage.getItem(CLOUD_INCLUDED_KEPT_KEY);
  } catch {
    return null;
  }
}

export function keepCloudIncluded(tiers: unknown) {
  try {
    if (tiers) {
      localStorage.setItem(AT_KEY, String(Date.now()));
      localStorage.setItem(CLOUD_INCLUDED_KEPT_KEY, JSON.stringify(tiers));
    } else {
      localStorage.removeItem(CLOUD_INCLUDED_KEPT_KEY);
      localStorage.removeItem(AT_KEY);
    }
  } catch {
    // No storage here: the next page asks, as before.
  }
}
