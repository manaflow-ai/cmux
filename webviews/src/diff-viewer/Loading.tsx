// Owns the diff viewer's loading placeholders: the file list and diff skeletons and the
// loading layer.
import { Spinner } from "../agent-session/acpmux/conversation/Spinner";
import type { DiffViewerLabelResolver } from "../labels";
import type { DiffViewerStatus } from "../status";

const BADGE_WIDE = { width: "34px" } as const;
const BADGE_NARROW = { width: "24px" } as const;
const FILE_SKELETON_ROWS = [
  { key: "82%-0", bar: { width: "82%" }, badge: BADGE_WIDE },
  { key: "64%-1", bar: { width: "64%" }, badge: BADGE_NARROW },
  { key: "76%-2", bar: { width: "76%" }, badge: BADGE_WIDE },
  { key: "58%-3", bar: { width: "58%" }, badge: BADGE_NARROW },
  { key: "70%-4", bar: { width: "70%" }, badge: BADGE_WIDE },
  { key: "46%-5", bar: { width: "46%" }, badge: BADGE_NARROW },
] as const;
const DIFF_SKELETON_ROWS = [
  { key: "58%-0", bar: { width: "58%" } },
  { key: "88%-1", bar: { width: "88%" } },
  { key: "72%-2", bar: { width: "72%" } },
  { key: "94%-3", bar: { width: "94%" } },
  { key: "64%-4", bar: { width: "64%" } },
  { key: "82%-5", bar: { width: "82%" } },
  { key: "52%-6", bar: { width: "52%" } },
  { key: "78%-7", bar: { width: "78%" } },
] as const;

export function LoadingFileList() {
  return (
    <div className="diff-loading-placeholder" aria-hidden="true">
      {FILE_SKELETON_ROWS.map((row) => (
        <div
          key={row.key}
          className="grid h-6 grid-cols-[16px_minmax(0,1fr)_44px] items-center gap-2 rounded-[5px] px-[7px]"
        >
          <span className="size-4 rounded-[5px] border border-[color-mix(in_lab,var(--cmux-diff-fg)_18%,transparent)]" />
          <span className="h-[11px] rounded bg-[var(--cmux-diff-muted-bg)]" style={row.bar} />
          <span
            className="h-[11px] justify-self-end rounded bg-[var(--cmux-diff-muted-bg)] opacity-70"
            style={row.badge}
          />
        </div>
      ))}
    </div>
  );
}

function LoadingDiffSkeleton() {
  return (
    <div
      className="diff-loading-placeholder mx-3.5 mt-3.5 border-t border-[var(--cmux-diff-border)] pt-3"
      aria-hidden="true"
    >
      <div className="mb-3 grid h-9 grid-cols-[72px_minmax(0,1fr)_96px] items-center gap-3 rounded-md bg-[color-mix(in_lab,var(--cmux-diff-fg)_5%,transparent)] px-3">
        <span className="h-3 rounded bg-[var(--cmux-diff-muted-bg)]" />
        <span className="h-3 w-2/5 rounded bg-[var(--cmux-diff-muted-bg)]" />
        <span className="h-3 rounded bg-[var(--cmux-diff-muted-bg)] opacity-70" />
      </div>
      <div className="space-y-[13px] px-3 py-1">
        {DIFF_SKELETON_ROWS.map((row) => (
          <div key={row.key} className="grid grid-cols-[42px_minmax(0,1fr)] items-center gap-4">
            <span className="h-px bg-[color-mix(in_lab,var(--cmux-diff-fg)_10%,transparent)]" />
            <span className="h-3 rounded bg-[var(--cmux-diff-muted-bg)]" style={row.bar} />
          </div>
        ))}
      </div>
    </div>
  );
}

export function LoadingLayer({ label, status }: { label: DiffViewerLabelResolver; status: DiffViewerStatus }) {
  const active = status.loading || status.pending;
  if (!active && !status.statusOnly && !status.error) {
    return null;
  }
  const loadingDiffLabel = label("loadingDiff");
  // The first frame of a diff still streaming is its final layout: the skeleton alone, with no floating
  // "Loading diff…" or "Parsing diff…" card over it (a screen reader still hears it). A message of its own (an error, an
  // empty state, the host's status) still shows.
  const quiet =
    active &&
    !status.error &&
    !status.statusOnly &&
    (!status.message || status.message === loadingDiffLabel || status.message === label("parsingDiff"));
  return (
    <div id="loading-layer" aria-live="polite">
      <div
        id="status"
        className={quiet ? "visually-hidden" : undefined}
        data-error={status.error ? "true" : "false"}
        data-pending={status.pending ? "true" : "false"}
      >
        {active ? <Spinner loading size={14} className="status-spinner" /> : null}
        <span id="status-text">{status.message || loadingDiffLabel}</span>
      </div>
      {active ? <LoadingDiffSkeleton /> : null}
    </div>
  );
}
