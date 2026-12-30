// A prompt whose connection went before acpmux took it (acpmux restart, reset socket, transport closing).
// The host's prompt journal (Swift `AgentPanePromptJournal`) resends it once on the pane's next connection
// with the same promptId; acpmux runs a promptId at most once. So the sender waits for that connection
// and the prompt to show there, and says "Not sent" only when it never does.
// Leo, 2026-10-21: "why does it say it's not responding?"

import type { ComposerAttachment } from "./attachments";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/// How long a sender waits for the pane's next connection: until it comes. An acpmux restart for an app
/// update can outlast any fixed wait, and the journal resends on that connection whenever it arrives, so
/// giving up first reported "Not sent" for a prompt that then ran (Leo, 2026-11-24: after an update, chats
/// said "Not sent: no answer from cmux" and wanted a Retry by hand).
export const LOST_PROMPT_CONNECT_MS = Number.POSITIVE_INFINITY;
/// How long the next connection waits with no word of the resent prompt: a quiet window reopened by each
/// `PromptResendNotice` from the host's outbox, never a deadline on a progressing send (Leo, 2026-11-24:
/// "10s timeout for messages being sendsble is a shame. if it's making good progress, it shiukd be allowed to keep going?").
export const LOST_PROMPT_SHOW_MS = 30_000;

/// What the host's prompt outbox (Swift `AgentPanePromptRelay`, `_cmux/prompt_resend`) says of a resent
/// prompt: `sent` on the wire, `accepted` by acpmux, `retrying` (acpmux busy or restarted; goes again in
/// `retryInMs`), `refused` for good.
export type PromptResendNotice = {
  sessionId: string;
  promptId: string;
  state: "sent" | "accepted" | "retrying" | "refused";
  attempt: number;
  retryInMs?: number;
  code?: string;
  reason?: string;
  message?: string;
};

export function promptResendNotice(params: unknown): PromptResendNotice | undefined {
  const p = params as Record<string, unknown> | null;
  if (!p || typeof p.sessionId !== "string" || typeof p.promptId !== "string") return undefined;
  const state = p.state;
  if (state !== "sent" && state !== "accepted" && state !== "retrying" && state !== "refused") return undefined;
  const text = (value: unknown) => (typeof value === "string" && value ? value : undefined);
  const retryInMs =
    typeof p.retryInMs === "number" && Number.isFinite(p.retryInMs) ? Math.max(0, p.retryInMs) : undefined;
  const code = text(p.code);
  const reason = text(p.reason);
  const message = text(p.message);
  return {
    sessionId: p.sessionId,
    promptId: p.promptId,
    state,
    attempt: typeof p.attempt === "number" ? p.attempt : 0,
    ...(retryInMs !== undefined ? { retryInMs } : {}),
    ...(code ? { code } : {}),
    ...(reason ? { reason } : {}),
    ...(message ? { message } : {}),
  };
}

/// acpmux's refusal of a resent prompt as the error its "Not sent" row shows.
export function resendRefusalError(notice: PromptResendNotice): Error & { code?: string; reason?: string } {
  // l10n-allow: the wire error's last-resort text; the notice carries its own
  return Object.assign(new Error(notice.message ?? "acpmux refused this message."), {
    ...(notice.code ? { code: notice.code } : {}),
    ...(notice.reason ? { reason: notice.reason } : {}),
  });
}

/// What `AcpmuxDirectClient.send` adds to the error of a prompt lost with its connection.
export type LostPrompt = { sessionId: string; promptId: string };

/// The connection went while the request waited (`rejectPending`), not the request's own time.
export function isLostConnection(error: unknown): boolean {
  return (error as { interrupted?: unknown } | null)?.interrupted === true;
}

export function lostPrompt(error: unknown): LostPrompt | undefined {
  const lost = (error as { lostPrompt?: Partial<LostPrompt> } | null)?.lostPrompt;
  return typeof lost?.sessionId === "string" && typeof lost.promptId === "string"
    ? { sessionId: lost.sessionId, promptId: lost.promptId }
    : undefined;
}

/// The pane's connected clients in turn: `next` settles with the first client connecting after `previous`,
/// or undefined after `timeoutMs`. Without a finite `timeoutMs` it waits for the connection indefinitely.
export function clientWaiter<Client>() {
  let current: Client | undefined;
  const waiting = new Set<(client: Client) => void>();
  return {
    connected(client: Client): void {
      current = client;
      for (const resolve of waiting) resolve(client);
    },
    next(previous: Client, timeoutMs: number = Number.POSITIVE_INFINITY): Promise<Client | undefined> {
      if (current !== undefined && current !== previous) return Promise.resolve(current);
      return new Promise((resolve) => {
        let finished = false;
        let timer: ReturnType<typeof setTimeout> | undefined;
        let unsubscribe = () => {};
        const done = (client: Client | undefined) => {
          if (finished) return;
          finished = true;
          if (timer !== undefined) {
            clearTimeout(timer);
            timer = undefined;
          }
          unsubscribe();
          waiting.delete(done);
          resolve(client);
        };
        waiting.add(done);
        // No timer for an endless wait: a timer given `Infinity` fires at once.
        if (Number.isFinite(timeoutMs)) {
          const start = Date.now();
          const arm = (now = Date.now()) => {
            if (finished || timer !== undefined || isPageHidden()) return;
            const remaining = Math.max(0, timeoutMs - Math.max(0, now - start));
            if (remaining === 0) {
              done(undefined);
              return;
            }
            // timeout: bound clientWaiter.next wait to finite timeoutMs (hibernates while hidden)
            timer = setTimeout(() => {
              timer = undefined;
              if (!finished && !isPageHidden()) done(undefined);
            }, remaining);
          };
          arm(start);
          if (!finished) {
            unsubscribe = onPageVisibilityChange((hidden) => {
              if (hidden) {
                if (timer !== undefined) {
                  clearTimeout(timer);
                  timer = undefined;
                }
                return;
              }
              arm();
            });
          }
        }
      });
    },
  };
}

/// A connection the sender may wait on for the host's resend (`AcpmuxDirectClient`).
export type ResendWaiter = {
  readonly isClosed: boolean;
  awaitResent(sessionId: string, promptId: string, timeoutMs: number): Promise<boolean>;
  /// The chat the pane shows on this connection (`AcpmuxDirectClient.selectedSession`).
  readonly selectedSession?: string;
  /// Whether the host's store keeps the prompt for its chat (`AcpmuxDirectClient.keepsUnsentPrompt`).
  keepsUnsentPrompt?(promptId: string): boolean;
};

/// The pane left the lost prompt's chat while it waited, and the host's store keeps the prompt
/// there (unsentPrompts.ts): the host's outbox still sends it, and the chat, shown again, drops the
/// stored copy once acpmux has it, or draws it as not sent with Retry if acpmux never took it. Its
/// sender gives it back nowhere. Before, the wait said "not resent" on the switch and the prompt
/// went into its chat's draft while the outbox delivered it, and this pane, on another chat, never
/// heard the record that would take it out: the next Send there ran it twice (Leo, 2026-11-25:
/// "wait that message got split up and queued").
function leftForStore(next: ResendWaiter, from: ResendWaiter, lost: LostPrompt): boolean {
  return !next.isClosed && next.selectedSession !== lost.sessionId && from.keepsUnsentPrompt?.(lost.promptId) === true;
}

/// Tags a lost prompt's error as kept in its chat by the host's store (`leftForStore`); senders read it as
/// kept (pane/sendHost.ts `keptInChat`), never to give back.
function keepInStore(error: unknown): void {
  if (error && typeof error === "object") Object.assign(error, { keptUnsent: true });
}

/// Whether `error`'s prompt stays in its chat's store (`keepInStore`).
export function keptUnsent(error: unknown): boolean {
  return (error as { keptUnsent?: unknown } | null)?.keptUnsent === true;
}

/// Waits for the host to resend `lost` on a connection after `from`: returns that connection, or undefined
/// if none comes within `connectMs` or the prompt does not show within `showMs`. A connection that drops
/// first hands the wait to the next.
export async function waitForResend<Client extends ResendWaiter>(
  clients: { next(previous: Client, timeoutMs: number): Promise<Client | undefined> },
  from: Client,
  lost: LostPrompt,
  connectMs: number,
  showMs: number,
): Promise<Client | "away" | undefined> {
  let previous = from;
  for (;;) {
    const next = await clients.next(previous, connectMs);
    if (!next) return undefined;
    if (await next.awaitResent(lost.sessionId, lost.promptId, showMs)) return next;
    if (leftForStore(next, from, lost)) return "away";
    if (!next.isClosed) return undefined;
    previous = next;
  }
}

/// Whether the prompt lost with connection `from` showed on a later connection, resent by the host. False
/// at once for other failures, and when it never showed, so its sender says "Not sent" and gives it back
/// only then. Also false when the pane left its chat and the host's store keeps it (`keptUnsent`).
export async function resentAfterLoss<Client extends ResendWaiter>(
  error: unknown,
  clients: { next(previous: Client, timeoutMs: number): Promise<Client | undefined> },
  from: Client | undefined,
  connectMs = LOST_PROMPT_CONNECT_MS,
  showMs = LOST_PROMPT_SHOW_MS,
): Promise<boolean> {
  const lost = lostPrompt(error);
  if (!lost || !from) return false;
  const went = await waitForResend(clients, from, lost, connectMs, showMs);
  if (went === "away") keepInStore(error);
  return went !== undefined && went !== "away";
}

/// A connection that draws a lost prompt as its own row meanwhile (`AcpmuxDirectClient`).
export type LostRowHolder = ResendWaiter & {
  awaitResent(
    sessionId: string,
    promptId: string,
    timeoutMs: number,
    draw?: { input: string; attachments: ComposerAttachment[] },
  ): Promise<boolean>;
  failLostPrompt(promptId: string, error: unknown): boolean;
};

/// Where a lost prompt ended up (`keepLostPrompt`): `shown` as sent on a later connection; `failed` row
/// with Retry; `away`, the pane left its chat whose store keeps it (`leftForStore`); `none`, no connection
/// could hold it, so its sender keeps it.
export type LostOutcome = "shown" | "failed" | "away" | "none";

/// A started chat's prompt lost with its connection before the pane heard acpmux take it (acpmux may have
/// it: Leo, 2026-11-11, every "Not sent yet" message had reached its chat). It stays in the chat as one
/// row: on the next connection it draws as its own in-flight row until acpmux's record lands, and only
/// if that never comes does it fail, with Retry under the same prompt id.
export async function keepLostPrompt<Client extends LostRowHolder>(
  error: unknown,
  clients: { next(previous: Client, timeoutMs: number): Promise<Client | undefined> },
  from: Client | undefined,
  draw: { input: string; attachments: ComposerAttachment[] },
  connectMs = LOST_PROMPT_CONNECT_MS,
  showMs = LOST_PROMPT_SHOW_MS,
): Promise<LostOutcome> {
  const lost = lostPrompt(error);
  if (!lost || !from) return "none";
  let previous = from;
  for (;;) {
    const next = await clients.next(previous, connectMs);
    if (!next) return "none";
    if (await next.awaitResent(lost.sessionId, lost.promptId, showMs, draw)) return "shown";
    if (leftForStore(next, from, lost)) {
      keepInStore(error);
      return "away";
    }
    if (!next.isClosed) return next.failLostPrompt(lost.promptId, error) ? "failed" : "none";
    previous = next;
  }
}

/// The prompts a connection lost, by chat. The host's journal may resend one even after its sender said
/// "Not sent", so the next send of the same text and attachments in the same chat reuses its promptId
/// (acpmux runs it at most once). Any other prompt gets its own id: reusing a lost id would be answered
/// as a duplicate and never run.
export function lostPromptSlot() {
  const keyOf = (sessionId: string, text: string, attachmentIds: readonly string[]) =>
    JSON.stringify([sessionId, text, attachmentIds]);
  const kept = new Map<string, { sessionId: string; promptId: string }>();
  /// Ids the host resent after all, even after the wait gave up: never kept again, since acpmux would
  /// answer a new prompt under one as a duplicate.
  const retired = new Set<string>();
  return {
    keep(sessionId: string, promptId: string, text: string, attachmentIds: readonly string[]): void {
      if (retired.has(promptId)) return;
      kept.set(keyOf(sessionId, text, attachmentIds), { sessionId, promptId });
    },
    /// The host resent `promptId` after all: a later identical prompt is new.
    forget(promptId: string): void {
      retired.add(promptId);
      for (const [key, entry] of kept) if (entry.promptId === promptId) kept.delete(key);
    },
    /// Forgets each kept prompt `shows` finds in its chat (history read before the pane heard of the
    /// connection), and names them.
    forgetShown(shows: (sessionId: string, promptId: string) => boolean): string[] {
      const shown: string[] = [];
      for (const entry of kept.values()) {
        if (shows(entry.sessionId, entry.promptId)) shown.push(entry.promptId);
      }
      for (const id of shown) this.forget(id);
      return shown;
    },
    /// The lost prompt's id when this send is that prompt. Each lost prompt goes again once; a send in the
    /// chat matching none ends them all, so a later "continue" is new. Other chats keep theirs. `take`, once
    /// the send has left (acpmux took it, or a row holds it), yields the id and `commit` changes the slot. A
    /// send failing before that leaves the slot as it was, so the next send still runs the lost prompt once.
    claim(
      sessionId: string,
      text: string,
      attachmentIds: readonly string[],
    ): { promptId: string | undefined; commit: () => void } {
      const promptId = kept.get(keyOf(sessionId, text, attachmentIds))?.promptId;
      let done = false;
      return {
        promptId,
        commit: () => {
          if (done) return;
          done = true;
          this.take(sessionId, text, attachmentIds);
        },
      };
    },
    take(sessionId: string, text: string, attachmentIds: readonly string[]): string | undefined {
      const key = keyOf(sessionId, text, attachmentIds);
      const taken = kept.get(key);
      if (taken !== undefined) {
        kept.delete(key);
        return taken.promptId;
      }
      for (const [other, entry] of kept) if (entry.sessionId === sessionId) kept.delete(other);
      return undefined;
    },
  };
}
