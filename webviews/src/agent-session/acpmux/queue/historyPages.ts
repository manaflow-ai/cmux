// The wiring of History's Waiting on you and Costs tabs (newtab/HistoryScreen.tsx) in the pane
// (App.tsx): reads through the pane's own acpmux connection (direct.ts), answers through Needs
// you's path (needsYou/useNeedsYou.ts `answerAnotherChat`), and a chat shown the way History's own
// rows and the New Tab page's open one: in this tab, in place of the page (App.tsx `selectSession`,
// `chat.select`). Needs you's `chat.asks.open` opens nothing from a New Tab page.
import { copyTextResult } from "../conversation/clipboard";
import type { WatchedAsk } from "../needsYou/model";
import { answerAnotherChat } from "../needsYou/useNeedsYou";
import type { LedgerSaveOutcome, LedgerScreen } from "../ledger/LedgerScreen";
import type { LedgerExportKind } from "../ledger/ledgerModel";
import type { TeamAuditScreen } from "../teamAudit/TeamAuditScreen";
import type { DirectoryMethod, TeamDirectoryScreen } from "../teamDirectory/TeamDirectoryScreen";
import type { QueueScreen } from "./QueueScreen";
import { auditEntries, needsYouItem, QUEUE_LIMIT, verdictParams, type QueueItem } from "./queueModel";
import type { AcpmuxSessionEntry } from "../sessionList";
import type { ComponentProps } from "react";

type CallNative = <T>(method: string, params?: Record<string, unknown>) => Promise<T>;

/// The pane's connection calls these pages use (AcpmuxDirectClient).
export type HistoryPagesClient = {
  ledger(params: Record<string, unknown>): Promise<unknown>;
  teamAudit(params: Record<string, unknown>): Promise<unknown>;
  teamDirectory(method: DirectoryMethod, params: Record<string, unknown>): Promise<unknown>;
  reviewQueue(params?: Record<string, unknown>): Promise<unknown>;
  reviewVerdict(params: Record<string, unknown>): Promise<unknown>;
  audit(params?: Record<string, unknown>): Promise<unknown>;
};

/// At most this many audit pages are read for one export.
export const AUDIT_PAGES = 50;
const AUDIT_PAGE = 1000;
const EMPTY_SESSIONS: readonly AcpmuxSessionEntry[] = [];
const EMPTY_URLS: readonly string[] = [];
const NOOP = () => undefined;
const formatField = (v: string | undefined) => (v === undefined ? "-" : `s${v.length}:${v}`);

/// What the queue's read depends on, as one key the pane's snapshot gives for free: this Mac's
/// pending asks (by permission id), and for every listed chat, this Mac's and other machines',
/// what it waits on (its ask count, `waitingOn`, its status dot), its status (acpmux lists a chat's
/// pull request only while the chat is idle), its title and name (a row names its chat), and every
/// pull request field a row shows: number,
/// title, state, review ready, checks and each URL. It changes when an ask or a pull request the
/// queue lists comes, goes or moves, on any machine the snapshot lists, so the tab reads again then
/// and never on a timer. One pass over the snapshot; a chat with none of these adds nothing.
export function queueKey(
  asks: readonly WatchedAsk[],
  sessions: readonly AcpmuxSessionEntry[] = EMPTY_SESSIONS,
): string {
  const parts: string[] = [];
  for (let i = 0; i < asks.length; i += 1) parts.push(asks[i]!.permission.permissionId);
  for (let i = 0; i < sessions.length; i += 1) {
    const session = sessions[i]!;
    const pending = session.pendingPermissions ?? 0;
    const input = session.indicator === "input";
    const waiting = session.waitingOn?.on ?? "";
    const pr = session.pullRequest;
    const urls = session.pullRequestUrls ?? EMPTY_URLS;
    if (!pending && !input && !waiting && session.status !== "waiting" && !pr && urls.length === 0) continue;
    const prKey = pr
      ? `${pr.number}|${formatField(pr.title)}|${formatField(pr.state)}|${pr.reviewReady ? 1 : 0}|${formatField(pr.checks ?? "")}`
      : "-";
    let urlKey = `${urls.length}[`;
    for (let j = 0; j < urls.length; j += 1) urlKey += `${urls[j]!.length}:${urls[j]!},`;
    parts.push(
      `${formatField(session.sessionId)}|${pending}|${input ? 1 : 0}|${formatField(waiting)}|${formatField(session.status ?? "")}|${formatField(session.title ?? "")}|${formatField(session.name ?? "")}|${prKey.length}:${prKey}|${urlKey}`,
    );
  }
  return parts.join(",");
}

/// The listed chat a queue item names: this Mac's by its id, another machine's by that machine's
/// name and the id its own daemon gave it (the snapshot lists it as `HOST/ID` or with `peer`).
export function itemSession(item: QueueItem, sessions: readonly AcpmuxSessionEntry[]): string | undefined {
  if (!item.sessionId) return undefined;
  if (!item.host) return item.sessionId;
  const qualified = `${item.host}/${item.sessionId}`;
  for (let i = 0; i < sessions.length; i += 1) {
    const session = sessions[i]!;
    if (
      session.sessionId === qualified ||
      ((session.peer === item.host || session.host === item.host) && session.sessionId === item.sessionId)
    ) {
      return session.sessionId;
    }
  }
  return qualified;
}

export function historyPages({
  client,
  callNative,
  selectSession,
  asks,
  sessions = EMPTY_SESSIONS,
  copy = copyTextResult,
}: {
  client: () => HistoryPagesClient | undefined;
  callNative: CallNative;
  /// Shows chat `sessionId` of this Mac's acpmux in this tab (App.tsx `selectSession`).
  selectSession: (sessionId: string) => void;
  asks: readonly WatchedAsk[];
  /// The chats the pane lists, this Mac's and other machines' (the snapshot's `sessions`).
  sessions?: readonly AcpmuxSessionEntry[];
  /// Copies text, false when neither clipboard path took it (conversation/clipboard.ts).
  copy?: (text: string) => Promise<boolean>;
}): {
  queue: ComponentProps<typeof QueueScreen>;
  ledger: ComponentProps<typeof LedgerScreen>;
  team: ComponentProps<typeof TeamAuditScreen>;
  directory: ComponentProps<typeof TeamDirectoryScreen>;
} {
  const connected = () => {
    const current = client();
    // l10n-allow: a rejection reason for the wire log only; the row shows its own localized failure text
    if (!current) throw Object.assign(new Error("not connected"), { code: "native.not_connected" });
    return current;
  };
  const open = (item: QueueItem) => {
    // Another machine's chat opens as the sidebar and the home's lists open it: its listed row.
    const session = itemSession(item, sessions);
    if (session) selectSession(session);
  };
  // The host's save panel, as a side panel document's Save (`pane.saveFile`); a host that
  // cannot save it (one that predates the kind, or a failed write) copies it instead.
  const save = async (text: string, suggestedName: string, kind: LedgerExportKind): Promise<LedgerSaveOutcome> => {
    try {
      const saved = await callNative<boolean>("pane.saveFile", { text, suggestedName, kind });
      return saved === true ? "saved" : "cancelled";
    } catch {
      // l10n-allow: a rejection reason for the wire log only; the page shows its own localized failure text
      if (!(await copy(text))) throw new Error("clipboard refused");
      return "copied";
    }
  };
  return {
    queue: {
      refreshKey: queueKey(asks, sessions),
      load: async () => connected().reviewQueue({ limit: QUEUE_LIMIT }),
      answer: (item, choice) =>
        answerAnotherChat(callNative, needsYouItem(item), choice, {
          peer: Boolean(item.host),
          open: () => open(item),
        }),
      verdict: async (item, verdict, comment) => {
        // Another machine's pull request is reviewed there (its row offers no verdict): refused, so
        // the row stays rather than hiding while acpmux still lists it.
        // l10n-allow: a rejection reason for the wire log only; the row shows its own localized failure text
        if (item.host) throw new Error("answered on its machine");
        const params = verdictParams(item, verdict, comment);
        if (!params) throw new Error("unanswerable");
        const reply = await connected().reviewVerdict(params);
        // An acpmux that predates the comment (or a chat that did not take it) records the verdict
        // without the words reaching the chat: they go to the clipboard and the chat opens, so
        // the person pastes what should change rather than writing it again. When the clipboard
        // refuses too, the page stays: its notice holds the only copy of the words.
        const words = typeof params.comment === "string" ? params.comment : undefined;
        if (words && (reply as { commentDelivered?: unknown } | null)?.commentDelivered !== true) {
          const copied = await copy(words);
          if (copied) open(item);
          return { ...(reply as object | null), commentCopied: copied };
        }
        return reply;
      },
      open,
      exportAudit: async () => {
        const entries = await auditEntries(
          (params) => connected().audit({ limit: AUDIT_PAGE, ...params }),
          AUDIT_PAGES,
        );
        // copyText resolves even when both clipboard paths fail: say so instead of "copied".
        // l10n-allow: a rejection reason for the wire log only; the row shows its own localized failure text
        if (!(await copy(`${JSON.stringify(entries, null, 2)}\n`))) throw new Error("clipboard refused");
        return entries.length;
      },
      openReview: () => void callNative("action.run", { id: "agentReview.show" }).catch(NOOP),
    },
    ledger: {
      load: async (params) => connected().ledger(params),
      openSession: selectSession,
      copy,
      save,
    },
    // History shows it only while the `team-audit` experiment is on (newtab/HistoryScreen.tsx).
    // Export's JSON saves through the same panel as Costs' Save. `loadUsage` stays unset until acpmux
    // serves the platform's usage export (teamAudit/usageExport.ts `USAGE_EXPORT_METHOD`, a stub).
    team: { load: async (params) => connected().teamAudit(params), save },
    // People (RFD 0170): the team navigator, Send to and a session's links, each answered by acpmux's
    // `_acpmux/team/*` reads; History shows it only while the `team-directory` experiment is on.
    directory: {
      load: async (method, params) => connected().teamDirectory(method, params),
      openSession: selectSession,
      copy,
    },
  };
}
