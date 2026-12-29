import type { AcpmuxRow } from "../model";
import { childRows, type ChildEntry } from "../subagents/childRows";
import type { WorkflowDetailRequest } from "./foldWorkflows";

/// Transport identity inside the existing subagent pane reveal. UI keys stay node/index keys.
const PREFIX = "workflow:";
export const workflowPaneId = (request: WorkflowDetailRequest) =>
  PREFIX + JSON.stringify([request.sessionId, request.runId, request.agentId]);
export function workflowPaneRequest(id: string | undefined): WorkflowDetailRequest | undefined {
  if (!id?.startsWith(PREFIX)) return undefined;
  try {
    const parts: unknown = JSON.parse(id.slice(PREFIX.length));
    if (!Array.isArray(parts) || parts.length !== 3) return undefined;
    const sessionId = parts[0];
    const runId = parts[1];
    const agentId = parts[2];
    if (
      typeof sessionId !== "string" ||
      !sessionId ||
      typeof runId !== "string" ||
      !runId ||
      typeof agentId !== "string" ||
      !agentId
    )
      return undefined;
    return { sessionId, runId, agentId };
  } catch {
    return undefined;
  }
}

export type SubagentTranscriptRequest = { sessionId: string; agentId: string; runId?: string };
export type TranscriptRead = (
  request: SubagentTranscriptRequest & { before?: number; after?: number },
) => Promise<unknown>;
type Page = {
  start: number;
  end: number;
  lines: number;
  updates: unknown[];
  truncated: boolean;
  offset: number;
};
function isNonNegativeInt(n: unknown): n is number {
  return typeof n === "number" && Number.isSafeInteger(n) && n >= 0;
}

function pageOf(value: unknown): Page {
  const page = value as Page | null;
  if (
    !page ||
    !Array.isArray(page.updates) ||
    !isNonNegativeInt(page.start) ||
    !isNonNegativeInt(page.end) ||
    !isNonNegativeInt(page.lines) ||
    page.start > page.end ||
    page.end > page.lines
  )
    // l10n-allow: internal transcript protocol invariant; never shown to users.
    throw new Error("Invalid transcript page");
  return { ...page, offset: 0 };
}

/// One opened transcript only. Refresh replaces the last page (including an incomplete last
/// JSONL line) and follows forward cursors if progress outran a page. Older history is pulled
/// by the transcript's existing Load older control. No timer or parent-token subscription.
export class WorkflowTranscript {
  private pages: Page[] = [];
  private stopped = false;
  private pending = false;
  private flight?: Promise<void>;
  private version = 0;
  rows: AcpmuxRow[] = [];
  loading = false;
  failed = false;
  get canLoadOlder() {
    return !this.failed && !this.loading && !this.truncated && (this.pages[0]?.start ?? 0) > 0;
  }
  get historyFrom() {
    return this.pages[0]?.start;
  }
  get truncated() {
    return this.pages.some((page) => page.truncated);
  }
  private readonly paneId: string;
  constructor(
    readonly request: SubagentTranscriptRequest,
    private readonly read: TranscriptRead,
    private readonly changed: () => void,
    paneId?: string,
  ) {
    this.paneId =
      paneId ??
      (request.runId
        ? workflowPaneId({ sessionId: request.sessionId, runId: request.runId, agentId: request.agentId })
        : request.agentId);
  }
  dispose() {
    this.stopped = true;
    this.pending = false;
  }
  refresh(): Promise<void> {
    if (this.stopped) return Promise.resolve();
    if (this.flight) {
      this.pending = true;
      return this.flight;
    }
    return this.run(false);
  }
  loadOlder(): Promise<void> {
    if (this.stopped || !this.canLoadOlder) return Promise.resolve();
    if (this.flight) return this.flight;
    return this.run(true);
  }
  private run(older: boolean): Promise<void> {
    this.loading = true;
    this.changed();
    this.flight = this.pull(older)
      .then(
        () => {
          this.failed = false;
        },
        () => {
          this.failed = true;
        },
      )
      .finally(() => {
        this.flight = undefined;
        if (this.stopped) return;
        this.loading = false;
        this.changed();
        if (this.pending) {
          this.pending = false;
          void this.refresh();
        }
      });
    return this.flight;
  }
  private async pull(older: boolean) {
    const last = this.pages.at(-1);
    const cursor = older ? { before: this.pages[0]!.start } : last && !last.truncated ? { after: last.start } : {};
    let page = pageOf(await this.read({ ...this.request, ...cursor }));
    if (this.stopped) return;
    if (older && page.truncated) {
      // Relative cursors changed origin when the bounded file window moved. Without a
      // daemon origin token, only a fresh tail is safe to show; never stitch the windows.
      page = pageOf(await this.read(this.request));
      if (this.stopped) return;
      this.pages = [page];
    } else if (older) {
      // l10n-allow: internal transcript cursor invariant; never shown to users.
      if (page.end !== this.pages[0]!.start || page.start >= page.end) throw new Error("Transcript cursor changed");
      page.offset = this.pages[0]!.offset - page.updates.length;
      this.pages = [page, ...this.pages];
    } else {
      // A truncated/replaced file changes cursor origin: discard old pages, never join two files.
      const reset = last && (last.truncated || page.start !== last.start || page.lines < last.lines || page.truncated);
      if (reset && "after" in cursor) page = pageOf(await this.read(this.request));
      if (this.stopped) return;
      const next = reset || !last ? [] : this.pages.slice(0, -1);
      page.offset = reset || !last ? 0 : last.offset;
      next.push(page);
      const through = page.lines;
      while (page.end < through) {
        const previous = page;
        page = pageOf(await this.read({ ...this.request, after: previous.end }));
        if (this.stopped) return;
        if (page.truncated) {
          // The bounded daemon window moved while catching up. The page can share the
          // previous numeric cursor while belonging to a different file origin, so
          // discard the partial join and read a fresh tail before publishing it.
          page = pageOf(await this.read(this.request));
          if (this.stopped) return;
          next.splice(0, next.length, page);
          break;
        }
        if (page.start !== previous.end || page.end <= previous.end)
          // l10n-allow: internal transcript cursor invariant; never shown to users.
          throw new Error("Transcript cursor did not advance");
        page.offset = previous.offset + previous.updates.length;
        next.push(page);
      }
      this.pages = next;
    }
    this.version += 1;
    const entries: ChildEntry[] = [];
    for (let p = 0; p < this.pages.length; p += 1) {
      const chunk = this.pages[p]!;
      const updates = chunk.updates;
      for (let index = 0; index < updates.length; index += 1) {
        entries.push({ event: { seq: chunk.offset + index, at: 0 }, update: updates[index] });
      }
    }
    const built = childRows(this.paneId, entries, new Map(), this.version);
    const rows: AcpmuxRow[] = [];
    for (let i = 0; i < built.length; i += 1) {
      const row = built[i]!;
      rows.push(row.version === this.version ? row : { ...row, version: this.version });
    }
    this.rows = rows;
  }
}
