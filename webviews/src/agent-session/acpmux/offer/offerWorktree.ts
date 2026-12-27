import { translate } from "../i18n";
import type { AcpmuxSessionOffer } from "../model";
import { newWorktree } from "../startFolderModel";

type Native = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

export const MAX_OFFER_WORKTREES = 128;

/// The worktree each offer got, by offer id: a Start that failed after the host made it (a trust
/// question, an agent that would not start) reuses it, so retries never leave more of them.
/// Released once the offer finishes starting, runs here, or is dismissed (`releaseOfferWorktree`).
const made = new Map<string, string>();

/// Releases the cached worktree path for an offer once it has been accepted or dismissed.
export function releaseOfferWorktree(offerId: string): void {
  made.delete(offerId);
}

export function offerWorktreeStats(): { entries: number } {
  return { entries: made.size };
}

export function resetOfferWorktreeForTest(): void {
  made.clear();
}

/// The folder an offer that asks for a worktree starts in (cx-807da): a new git worktree of the
/// offer's folder, made by the host as New Worktree makes one. A worktree the host would first ask
/// about (not a folder it lets chats use) starts nothing.
export async function offerWorktree(callNative: Native, offer: AcpmuxSessionOffer): Promise<string> {
  const known = made.get(offer.offerId);
  if (known) {
    made.delete(offer.offerId);
    made.set(offer.offerId, known);
    return known;
  }
  let folder: string | undefined;
  await newWorktree(callNative, offer.cwd, (picked) => {
    folder = picked;
  });
  if (!folder) throw new Error(translate("worktree.failed"));
  made.delete(offer.offerId);
  made.set(offer.offerId, folder);
  while (made.size > MAX_OFFER_WORKTREES) {
    const oldest = made.keys().next().value;
    if (oldest === undefined) break;
    made.delete(oldest);
  }
  return folder;
}
