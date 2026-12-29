// The pages the chat's running background commands serve (PreviewChip.tsx), by the call that
// started each, and how one opens.
import { createContext } from "react";
import type { ProcessPreview, SessionInfoProcess } from "../session-info/processes";

export type PreviewChips = {
  /// Each running process's page, by the tool call that started it.
  byTool: ReadonlyMap<string, ProcessPreview>;
  /// The newest running process's page: the running turn's line names it.
  latest?: ProcessPreview;
  open(preview: ProcessPreview): void;
};

export const PreviewChipsContext = createContext<PreviewChips | undefined>(undefined);

const NONE: ReadonlyMap<string, ProcessPreview> = new Map();

/// The running processes' pages, newest last; one pass over the chat's processes.
export function previewsOf(processes: readonly SessionInfoProcess[]): {
  byTool: ReadonlyMap<string, ProcessPreview>;
  latest?: ProcessPreview;
} {
  let byTool: Map<string, ProcessPreview> | undefined;
  let latestPreview: ProcessPreview | undefined;
  let latestStartedAt = Number.NEGATIVE_INFINITY;
  for (let i = 0; i < processes.length; i += 1) {
    const process = processes[i]!;
    if (process.state !== "running" || !process.preview) continue;
    if (process.toolCallId) {
      if (!byTool) byTool = new Map();
      byTool.set(process.toolCallId, process.preview);
    }
    if (latestPreview === undefined || process.startedAt >= latestStartedAt) {
      latestPreview = process.preview;
      latestStartedAt = process.startedAt;
    }
  }
  if (latestPreview !== undefined) return { byTool: byTool ?? NONE, latest: latestPreview };
  return { byTool: byTool ?? NONE };
}

function stripTrailingSlash(pathname: string): string {
  if (pathname === "" || pathname === "/") return "";
  return pathname.charCodeAt(pathname.length - 1) === 47 ? pathname.slice(0, -1) : pathname;
}

const FAST_PREVIEW_URL_RE =
  /^https?:\/\/((?:localhost|(?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*)(?::([1-9]\d{0,4}))?)(\/[A-Za-z0-9\-_~/:]*)?(?:[?#].*)?$/;

/// What the chip reads: `localhost:5173`, with the path when it is not the root (`localhost:3000/admin`).
export function previewAddress(url: string): string {
  const fast = FAST_PREVIEW_URL_RE.exec(url);
  if (fast) {
    const portStr = fast[2];
    const port = portStr ? Number(portStr) : 0;
    if (port <= 65535 && port !== 80 && port !== 443) {
      const path = stripTrailingSlash(fast[3] ?? "");
      return `${fast[1]!}${path}`;
    }
  }
  try {
    const parsed = new URL(url);
    return `${parsed.host}${stripTrailingSlash(parsed.pathname)}`;
  } catch {
    return url;
  }
}
