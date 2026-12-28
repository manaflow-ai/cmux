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
  let latest: { preview: ProcessPreview; startedAt: number } | undefined;
  for (const process of processes) {
    if (process.state !== "running" || !process.preview) continue;
    if (process.toolCallId) (byTool ??= new Map()).set(process.toolCallId, process.preview);
    if (!latest || process.startedAt >= latest.startedAt)
      latest = { preview: process.preview, startedAt: process.startedAt };
  }
  return { byTool: byTool ?? NONE, ...(latest ? { latest: latest.preview } : {}) };
}

const TRAILING_SLASH_RE = /\/$/;
const FAST_PREVIEW_URL_RE =
  /^https?:\/\/((?:localhost|(?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*)(?::([1-9]\d{0,4}))?)(\/[A-Za-z0-9\-_~/:]*)?(?:[?#].*)?$/;

/// What the chip reads: `localhost:5173`, with the path when it is not the root (`localhost:3000/admin`).
export function previewAddress(url: string): string {
  const fast = FAST_PREVIEW_URL_RE.exec(url);
  if (fast) {
    const portStr = fast[2];
    const port = portStr ? Number(portStr) : 0;
    if (port <= 65535 && port !== 80 && port !== 443) {
      const rawPath = fast[3] ?? "";
      const path = rawPath === "" || rawPath === "/" ? "" : rawPath.replace(TRAILING_SLASH_RE, "");
      return `${fast[1]!}${path}`;
    }
  }
  try {
    const parsed = new URL(url);
    const path = parsed.pathname === "/" ? "" : parsed.pathname.replace(TRAILING_SLASH_RE, "");
    return `${parsed.host}${path}`;
  } catch {
    return url;
  }
}
