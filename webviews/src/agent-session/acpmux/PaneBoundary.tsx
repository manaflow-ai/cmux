// The pane's last error boundary (main.tsx). A message that fails to draw has its own boundary
// (conversation/MessageBoundary.tsx); this one keeps any other render error from leaving a dead
// pane. Drawing again is the only answer, so it is no one's decision: the pane asks its host to
// reload the document on its own (`onRetry`), on the shared backoff (autoRetry.ts), with no button
// (Leo, 2026-11-22: "vacuous decisions like that should be just done"). A transient bundle failure
// recovers by itself; one that lasts says only "Still loading the agent pane…". The backoff is kept
// across the reloads (sessionStorage), so a pane that fails on every load reloads at most every
// 30 s, not once a second.
//
// What it caught goes to the page's console in the error's own words, with the component that threw
// (the app keeps console errors in its journal, `cmux errors`): the pane alone says only that it is
// still loading, and a boundary that logs nothing leaves no reason to fix (Leo, 2026-11-22: "it gave
// me the agent pane could not be drawn after i opedn up background tasks"; handbook
// failure-drops-its-reason).
import { Component, type ErrorInfo, type ReactNode } from "react";
import { AUTO_RETRY_FIRST_MS, AUTO_RETRY_MAX_MS, type AutoRetryOptions, useAutoRetry } from "./autoRetry";
import { useT } from "./i18n";
import { paneFailureLine } from "./paneFailureLine";
import { LASTING_MS } from "../../ui/lasting";
import { writeStorageIfChanged } from "../../ui/runtimeCache";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { clearSnapshot } from "./snapshotCache";

type Props = {
  children?: ReactNode;
  onRetry?: () => void;
  /// Told at once when the boundary catches, before its retry's wait: the host keeps the chat's last frame over
  /// the page until the reloaded document paints (`pane.renderFailed`, AgentPaneView.pageRenderFailed), so the
  /// empty page this boundary leaves never shows (Leo, 2026-11-22: "the agent pane just blanked out entirely yet
  /// again").
  onFailed?: () => void;
  /// The backoff's options; tests pass a short one. The first wait comes from the reloads so far.
  autoRetry?: AutoRetryOptions;
};
type State = { failed: boolean };

/// The reloads of this stretch of failures, kept across them: how many, and when the first failed.
const RELOADS_KEY = "acpmux.paneReloads";
/// A pane that drew for this long without failing ends the stretch: the next failure starts at 1 s.
const STABLE_MS = 30_000;

type Reloads = { count: number; since: number };

function readReloads(): Reloads | undefined {
  try {
    const raw = window.sessionStorage?.getItem(RELOADS_KEY);
    const parsed = raw ? (JSON.parse(raw) as Partial<Reloads>) : undefined;
    return typeof parsed?.count === "number" && typeof parsed.since === "number"
      ? { count: parsed.count, since: parsed.since }
      : undefined;
  } catch {
    return undefined;
  }
}

function writeReloads(reloads: Reloads | undefined): void {
  try {
    writeStorageIfChanged(window.sessionStorage, RELOADS_KEY, reloads ? JSON.stringify(reloads) : null);
  } catch {
    // No storage (a private page): each load starts the backoff at its first wait.
  }
}

/// The throw that took the pane down, for `debug.agent_pane readiness` (`pane_failure`): a bench or
/// capture that finds the pane failed names the error instead of timing out on a debug hook that the
/// failed pane never installed (hq#15602).
export type PaneFailure = { message: string; stack?: string; componentStack?: string };
declare global {
  interface Window {
    __cmuxPaneFailure?: PaneFailure;
  }
}

export class PaneBoundary extends Component<Props, State> {
  state: State = { failed: false };
  private stopStable: (() => void) | undefined;

  static getDerivedStateFromError(): State {
    return { failed: true };
  }

  componentDidMount() {
    const start = Date.now();
    const dueAt = start + STABLE_MS;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe: (() => void) | undefined;
    let active = true;
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const stop = () => {
      active = false;
      clear();
      unsubscribe?.();
      unsubscribe = undefined;
      this.stopStable = undefined;
    };
    const finish = () => {
      timer = undefined;
      if (!active) return;
      stop();
      if (!this.state.failed) writeReloads(undefined);
    };
    const arm = (at: number) => {
      if (!active || timer !== undefined) return;
      const left = dueAt - at;
      if (left <= 0) {
        finish();
        return;
      }
      // timeout: 30s pane stability window before clearing reload backoff; hibernates while hidden.
      timer = setTimeout(finish, left);
    };
    this.stopStable = stop;
    if (!isPageHidden()) arm(start);
    if (active) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (!active) return;
        if (hidden) clear();
        else arm(Date.now());
      });
    }
  }

  componentWillUnmount() {
    this.stopStable?.();
  }

  componentDidCatch(error: unknown, info: ErrorInfo) {
    this.stopStable?.();
    const failure: NonNullable<Window["__cmuxPaneFailure"]> = {
      message: error instanceof Error ? `${error.name}: ${error.message}` : String(error),
    };
    if (error instanceof Error && error.stack) failure.stack = error.stack;
    if (info.componentStack) failure.componentStack = info.componentStack;
    window.__cmuxPaneFailure = failure;
    console.error(paneFailureLine(error, info.componentStack ?? undefined), error, info.componentStack ?? "");
    // The reload copy of the snapshot would paint the rows that threw again on Retry's reload and
    // fail the same way: the reloaded pane starts empty and draws from its live client. Saves stop for
    // the rest of this page (`saveSnapshot`), so neither a pending one nor `pagehide` puts it back.
    clearSnapshot();
    try {
      this.props.onFailed?.();
    } catch {
      // A host that cannot be told leaves the page as it was: the retry below still reloads it.
    }
  }

  render() {
    const retry = () => {
      const was = readReloads();
      writeReloads({ count: (was?.count ?? 0) + 1, since: was?.since ?? Date.now() });
      this.setState({ failed: false });
      this.props.onRetry?.();
    };
    return this.state.failed ? <PaneFailed onRetry={retry} options={this.props.autoRetry} /> : this.props.children;
  }
}

/// Nothing at first (the page's own background); the quiet line once the failures have lasted.
function PaneFailed({ onRetry, options }: { onRetry: () => void; options?: AutoRetryOptions }) {
  const t = useT();
  const reloads = readReloads();
  const firstMs = Math.min(
    (options?.firstMs ?? AUTO_RETRY_FIRST_MS) * 2 ** (reloads?.count ?? 0),
    options?.maxMs ?? AUTO_RETRY_MAX_MS,
  );
  const { stillTrying } = useAutoRetry(true, onRetry, { ...options, firstMs });
  const lasted = stillTrying || (reloads !== undefined && Date.now() - reloads.since >= LASTING_MS);
  return (
    <output className="acpmux-pane-failed" data-pane-failed="">
      {lasted && <p>{t("pane.stillLoading")}</p>}
    </output>
  );
}
