import {
  useCallback,
  useEffect,
  useRef,
  useState,
  type RefObject,
  memo,
  useId,
  useLayoutEffect,
  type CSSProperties,
} from "react";
import { flushSync } from "react-dom";
import { Button } from "../../../ui/Button";
import { focusRoute } from "../../../ui/focusRoute";
import { Popover, type UiAnchor } from "../../../ui/Popover";
import { VirtualList } from "../../../ui/VirtualList";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { postNative } from "../native";
import { NativeError } from "../nativeError";
import { useT, type Translate } from "../i18n";
import {
  applyGitHubCloudSetupChoice,
  persistGitHubCloudSetupChoice,
  readCloudGitHubAuthMode,
  readLocalGitHubAccount,
  shouldShowGitHubCloudSetup,
  type GitHubCloudSetupChoice,
  type GitHubCloudSetupState,
} from "../githubCloudSetup";
import { type AttachedCloudRepo } from "./cloudRepositoryPickerModel";
import { knownRepos } from "./lastKnownRepos";

export type CloudRepo = {
  fullName: string;
  private?: boolean;
  source?: "local" | "recent" | "installation";
};

type ListReply = {
  repos?: CloudRepo[];
  connect?: { install_url?: string };
  github_auth_mode?: unknown;
  use_my_github_login?: unknown;
  local_account?: unknown;
  app_connected?: unknown;
};
type AddReply = { state?: string; repo?: string; folder?: string; head?: string };
type LocalReply = {
  repos?: CloudRepo[];
  recent?: CloudRepo[];
  complete?: boolean;
  connect?: { install_url?: string };
};

function setupFromListReply(
  reply: ListReply | undefined,
  repos: readonly CloudRepo[],
): GitHubCloudSetupState | undefined {
  const mode = readCloudGitHubAuthMode(reply?.github_auth_mode);
  if (!mode) return undefined;
  const appConnected = reply?.app_connected === true || repos.some((repo) => repo.source === "installation");
  const localAccount = readLocalGitHubAccount(reply?.local_account);
  return {
    githubAuthMode: mode,
    useMyGitHubLogin: reply?.use_my_github_login === true,
    appConnected,
    ...(localAccount ? { localAccount } : {}),
  };
}

async function syncRepoCatalog(_session: string): Promise<string | undefined> {
  try {
    const local = await postNative<LocalReply>("cloud.repo.local", {});
    const installUrl = local?.connect?.install_url;
    await postNative("cloud.repo.sync", {
      repos: local?.repos ?? [],
      recent: local?.recent ?? [],
      complete: local?.complete === true,
      ...(installUrl ? { install_url: installUrl } : {}),
    });
    return installUrl;
  } catch {
    // Older hosts do not expose the local catalog. The machine's persisted catalog remains usable.
    return undefined;
  }
}

function reposOf(value: unknown): CloudRepo[] {
  const rows = (value as ListReply | undefined)?.repos;
  return Array.isArray(rows)
    ? rows.filter((row): row is CloudRepo => Boolean(row) && typeof row.fullName === "string")
    : [];
}

function sourceLabel(source: CloudRepo["source"], t: Translate): string {
  return source === "local"
    ? t("cloudRepository.source.local")
    : source === "recent"
      ? t("cloudRepository.source.recent")
      : source === "installation"
        ? t("cloudRepository.source.github")
        : "";
}

function githubInstallUrl(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  try {
    const url = new URL(value);
    return url.protocol === "https:" && url.hostname === "github.com" ? url.toString() : undefined;
  } catch {
    return undefined;
  }
}

function errorCode(error: unknown): string | undefined {
  if (error instanceof NativeError && error.code) return error.code;
  const code = (error as { code?: unknown } | null | undefined)?.code;
  return typeof code === "string" ? code : undefined;
}

/// A row's height before it is measured: the 28 px option and the 4 px gap under it
/// (sessionInfo.css). A long name wraps to a second line, as it did when every row was drawn, and
/// the list measures each drawn row (VirtualList `measureRows`).
const ROW_HEIGHT = 32;
const rowHeight = () => ROW_HEIGHT;

/// One repository: its name and a quiet source (or "Attaching") label. Memoized on plain values
/// and the list's stable row style and measure ref, so a scroll, a focus move or a keystroke in the search field
/// does not draw the rows already in view again.
const CloudRepositoryOption = memo(function CloudRepositoryOption({
  fullName,
  detail,
  disabled,
  index,
  setSize,
  style,
  measure,
  onAttach,
  onFocusIndex,
  onTabFrom,
  onMeasureWidth,
}: {
  fullName: string;
  detail: string;
  disabled: boolean;
  index: number;
  setSize: number;
  style: CSSProperties;
  measure?: (element: Element | null) => void;
  onAttach: (fullName: string) => void;
  onFocusIndex: (index: number | undefined) => void;
  /// Tab or Shift+Tab from this row to the next one, which may not be drawn yet.
  onTabFrom: (index: number, setSize: number, back: boolean) => boolean;
  /// Measures and reports the row's natural width (its name and label unclipped) when it mounts or its text changes.
  onMeasureWidth: (button: HTMLElement) => void;
}) {
  const option = useRef<HTMLButtonElement>(null);
  useLayoutEffect(() => {
    const button = option.current;
    if (button) onMeasureWidth(button);
  }, [fullName, detail, onMeasureWidth]);
  return (
    <div
      ref={measure}
      data-index={index}
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a row of the windowed list.
      role="listitem"
      className="acpmux-cloud-repository-row"
      style={style}
      aria-posinset={index + 1}
      aria-setsize={setSize}
    >
      <button
        ref={option}
        type="button"
        className="acpmux-cloud-repository-option"
        data-action="repository-option"
        disabled={disabled}
        onClick={() => onAttach(fullName)}
        onFocus={() => onFocusIndex(index)}
        onBlur={() => onFocusIndex(undefined)}
        onKeyDown={(event) => {
          if (
            event.defaultPrevented ||
            event.nativeEvent.isComposing ||
            event.keyCode === 229 ||
            event.key !== "Tab" ||
            event.altKey ||
            event.ctrlKey ||
            event.metaKey
          )
            return;
          if (onTabFrom(index, setSize, event.shiftKey)) event.preventDefault();
        }}
      >
        <span className="acpmux-cloud-repository-name">{fullName}</span>
        <span className="acpmux-cloud-repository-source">{detail}</span>
      </button>
    </div>
  );
});

/// An option's width with its name on one line: its name's and label's text as wide as their fonts
/// draw it, the gap between them and the option's padding (the width the option asked for when every
/// row was drawn). The text is measured, not the laid-out spans: a long name is wrapped there.
type OptionStyleMetrics = {
  gap: number;
  padX: number;
  nameFont: string | undefined;
  labelFont: string | undefined;
};

let textMeasure: CanvasRenderingContext2D | null | undefined;
function measureTextWithFont(
  element: Element | null,
  font: string | undefined,
): { width: number; font: string | undefined } {
  if (!element?.textContent) return { width: 0, font };
  textMeasure ??= document.createElement("canvas").getContext("2d");
  if (!textMeasure) return { width: element.scrollWidth, font };
  const resolvedFont = font ?? getComputedStyle(element).font;
  textMeasure.font = resolvedFont;
  return { width: textMeasure.measureText(element.textContent).width, font: resolvedFont };
}

function naturalWidth(button: HTMLElement, cache: RefObject<OptionStyleMetrics | null>): number {
  let metrics = cache.current;
  if (!metrics) {
    const style = getComputedStyle(button);
    metrics = {
      gap: parseFloat(style.columnGap) || 0,
      padX: (parseFloat(style.paddingLeft) || 0) + (parseFloat(style.paddingRight) || 0),
      nameFont: undefined,
      labelFont: undefined,
    };
    cache.current = metrics;
  }
  const name = button.firstElementChild;
  const label = button.lastElementChild;
  const measuredName = measureTextWithFont(name, metrics.nameFont);
  metrics.nameFont = measuredName.font;
  let labelWidth = 0;
  if (label && label !== name && label.textContent) {
    const measuredLabel = measureTextWithFont(label, metrics.labelFont);
    metrics.labelFont = measuredLabel.font;
    labelWidth = measuredLabel.width + metrics.gap;
  }
  return Math.ceil(measuredName.width + labelWidth + metrics.padX);
}

export function CloudRepositoryPicker({
  session,
  anchor,
  point,
  open,
  onOpenChange,
  onAttached,
  request = postNative,
  githubSetup,
  onGitHubSetupChoice,
}: {
  session: string;
  anchor: RefObject<HTMLElement | null>;
  /// A native Session Info row's box, in the same page coordinates as a web anchor.
  point?: UiAnchor;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onAttached: (repo: AttachedCloudRepo) => void;
  request?: <T = unknown>(method: string, params?: Record<string, unknown>) => Promise<T>;
  /// Optional first-time Cloud GitHub setup state override (tests and galleries).
  githubSetup?: GitHubCloudSetupState;
  /// Optional callback notified when the user picks an option on the first-time Cloud GitHub setup card.
  onGitHubSetupChoice?: (choice: GitHubCloudSetupChoice) => void;
}) {
  const t = useT();
  const [query, setQuery] = useState("");
  const [repos, setRepos] = useState<CloudRepo[]>([]);
  const [reposKey, setReposKey] = useState<string>();
  /// The row holding focus stays mounted when it scrolls out of view (VirtualList's active row).
  const [focusedIndex, setFocusedIndex] = useState<number>();
  const listId = useId();
  /// The list's width: the widest row drawn since the popover opened (the popover's CSS clamps it
  /// between its least and greatest width). Only the drawn rows are measured, never every name, and
  /// it only grows while the popover stays open, so a scroll never makes the popover narrower.
  const [rowWidth, setRowWidth] = useState(0);
  const [widthOpen, setWidthOpen] = useState(open);
  if (widthOpen !== open) {
    setWidthOpen(open);
    setRowWidth(0);
  }
  const optionMetrics = useRef<OptionStyleMetrics | null>(null);
  const pendingWidthMeasure = useRef(false);
  useEffect(() => {
    if (!open) {
      optionMetrics.current = null;
      pendingWidthMeasure.current = false;
      return;
    }
    const doc = anchor.current?.ownerDocument ?? document;
    const flushPendingWidth = () => {
      if (!pendingWidthMeasure.current || isPageHidden(doc)) return;
      pendingWidthMeasure.current = false;
      const listEl = doc.getElementById(listId);
      if (!listEl) return;
      let nextWidest = 0;
      for (const btn of listEl.querySelectorAll<HTMLElement>("button")) {
        const w = naturalWidth(btn, optionMetrics);
        if (w > nextWidest) nextWidest = w;
      }
      if (nextWidest > 0) setRowWidth((widest) => Math.max(widest, nextWidest));
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden) flushPendingWidth();
    }, doc);
    flushPendingWidth();
    return stopVisibility;
  }, [anchor, listId, open]);
  const measureRowWidth = useCallback((button: HTMLElement) => {
    if (isPageHidden(button.ownerDocument)) {
      pendingWidthMeasure.current = true;
      return;
    }
    const width = naturalWidth(button, optionMetrics);
    setRowWidth((widest) => Math.max(widest, width));
  }, []);
  /// Tab walks every repository as it did when all were drawn: the next row is made the list's
  /// active row (drawn and scrolled to) before it takes focus, so a held Tab does not run past the
  /// drawn rows. From the first or last row the browser moves focus out of the list.
  const tabFrom = (index: number, setSize: number, back: boolean) => {
    const next = index + (back ? -1 : 1);
    if (next < 0 || next >= setSize) return false;
    flushSync(() => setFocusedIndex(next));
    const row = document.getElementById(listId)?.querySelector<HTMLElement>(`[aria-posinset="${next + 1}"] button`);
    return focusRoute(row, "person", "Tab to the next repository");
  };
  const [connectUrl, setConnectUrl] = useState<string>();
  const [replySetup, setReplySetup] = useState<GitHubCloudSetupState | undefined>(githubSetup);
  const [prevPropSetup, setPrevPropSetup] = useState<GitHubCloudSetupState | undefined>(githubSetup);
  if (githubSetup !== prevPropSetup) {
    setPrevPropSetup(githubSetup);
    setReplySetup(githubSetup);
  }
  const [reloadNonce, setReloadNonce] = useState(0);
  const [loading, setLoading] = useState(false);
  const [attaching, setAttaching] = useState<string>();
  const [prevAttachScope, setPrevAttachScope] = useState<{ open: boolean; session: string }>({ open, session });
  if (prevAttachScope.open !== open || prevAttachScope.session !== session) {
    setPrevAttachScope({ open, session });
    if (attaching !== undefined) setAttaching(undefined);
  }
  const [error, setError] = useState<string>();
  const generation = useRef(0);
  const mounted = useRef(true);
  const attachGeneration = useRef(0);
  const attachingRef = useRef(false);
  /// The search field takes focus when the popover opens (the Popover moves it, not autoFocus).
  const search = useRef<HTMLInputElement>(null);

  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      attachGeneration.current += 1;
      attachingRef.current = false;
    };
  }, []);

  useLayoutEffect(() => {
    attachGeneration.current += 1;
    attachingRef.current = false;
  }, [open, session]);

  const currentQueryKey = `${session}\u0000${query.trim()}`;

  useEffect(() => {
    if (!open) return;
    const id = ++generation.current;
    const key = currentQueryKey;
    const lastRepos = knownRepos(request);
    const known = lastRepos.get(key);
    if (known) {
      setRepos(known.repos);
      setReposKey(key);
      setConnectUrl(known.connectUrl);
      setError(undefined);
      // An earlier query's read may still be out: the known list shows, not its "Searching" line.
      setLoading(false);
    }
    const timer = window.setTimeout(
      () => {
        if (!known) setLoading(true);
        setError(undefined);
        void (request === postNative ? syncRepoCatalog(session) : Promise.resolve(undefined))
          .then((syncedInstallUrl) =>
            request<ListReply>("cloud.repo.list", query.trim() ? { query: query.trim() } : {}).then((reply) => ({
              reply,
              syncedInstallUrl,
            })),
          )
          .then(({ reply, syncedInstallUrl }) => {
            if (id !== generation.current) return;
            const repos = reposOf(reply);
            const connectUrl = githubInstallUrl(reply?.connect?.install_url) ?? githubInstallUrl(syncedInstallUrl);
            lastRepos.set(key, { repos, ...(connectUrl ? { connectUrl } : {}) });
            setRepos(repos);
            setReposKey(key);
            setConnectUrl(connectUrl);
            const detected = setupFromListReply(reply, repos);
            if (detected)
              setReplySetup((current) =>
                current?.githubAuthMode && current.githubAuthMode !== "unset" ? current : detected,
              );
          })
          .catch(() => {
            // A last-known list stays; the read is tried again on the next open.
            if (id === generation.current && !known) setError(t("cloudRepository.loadFailed"));
          })
          .finally(() => {
            if (id === generation.current) setLoading(false);
          });
      },
      query.trim() ? 120 : 0,
    );
    return () => window.clearTimeout(timer);
  }, [currentQueryKey, open, query, reloadNonce, request, session, t]);

  const showOnboarding = replySetup !== undefined && shouldShowGitHubCloudSetup(replySetup);
  const chooseSetup = (choice: GitHubCloudSetupChoice) => {
    setError(undefined);
    if (replySetup) setReplySetup(applyGitHubCloudSetupChoice(replySetup, choice));
    onGitHubSetupChoice?.(choice);
    void persistGitHubCloudSetupChoice((method, params) => request(method, params), choice)
      .then(() => {
        if (choice === "app") return request("github.connect", {}).catch(() => undefined);
        if (choice === "local") setReloadNonce((n) => n + 1);
        return undefined;
      })
      .catch(() => {
        setError(t("cloudRepository.loadFailed"));
      });
  };

  const attach = (fullName: string) => {
    if (attachingRef.current || attaching) return;
    attachingRef.current = true;
    const id = ++attachGeneration.current;
    const isCurrent = () => mounted.current && attachGeneration.current === id;
    setAttaching(fullName);
    setError(undefined);
    const startSync = request === postNative ? () => syncRepoCatalog(session) : () => Promise.resolve(undefined);
    let synced: Promise<unknown>;
    try {
      synced = Promise.resolve(startSync());
    } catch (reason) {
      synced = Promise.reject(reason);
    }
    void synced
      .then(() => request<AddReply>("cloud.repo.add", { repo: fullName }))
      .then((reply) => {
        if (!isCurrent()) return;
        if (reply?.state === "done" && !(reply as { code?: unknown }).code && reply.repo) {
          onAttached({ repo: reply.repo, folder: reply.folder, head: reply.head });
          onOpenChange(false);
          setQuery("");
        } else {
          const code = (reply as { code?: unknown }).code;
          setConnectUrl(githubInstallUrl((reply as { install_url?: unknown }).install_url));
          setError(typeof code === "string" ? code : t("cloudRepository.attachFailed"));
        }
      })
      .catch((reason: unknown) => {
        if (!isCurrent()) return;
        const code = errorCode(reason);
        setError(
          code === "repo.needs_github" ? t("cloudRepository.connectToAttach") : t("cloudRepository.attachFailed"),
        );
      })
      .finally(() => {
        if (attachGeneration.current === id) attachingRef.current = false;
        if (!isCurrent()) return;
        setAttaching(undefined);
      });
  };

  return (
    <Popover
      open={open}
      onOpenChange={onOpenChange}
      anchor={point ?? (anchor.current as UiAnchor)}
      label={t("cloudRepository.add")}
      className="acpmux-cloud-repository-popover"
      // "results": opens on "Searching" and the repositories (the answer to the typed query, read
      // after a pause) arrive with no input to the popup (ui/popupSettle.ts).
      popupSettle="results"
      initialFocus={search}
    >
      <div
        className="acpmux-cloud-repository-picker"
        style={rowWidth > 0 ? ({ "--acpmux-cloud-repository-width": `${rowWidth}px` } as CSSProperties) : undefined}
      >
        <input
          ref={search}
          className="acpmux-cloud-repository-search"
          value={query}
          placeholder={t("cloudRepository.search")}
          aria-label={t("cloudRepository.search")}
          onChange={(event) => setQuery(event.currentTarget.value)}
          onKeyDown={(event) => {
            if (
              event.nativeEvent.isComposing ||
              event.keyCode === 229 ||
              event.metaKey ||
              event.ctrlKey ||
              event.altKey
            ) {
              if (event.key === "Escape") event.stopPropagation();
              return;
            }
            if (event.key === "Escape") {
              event.preventDefault();
              event.stopPropagation();
              onOpenChange(false);
            } else if (event.key === "Enter" && !loading && reposKey === currentQueryKey) {
              const first = repos[0];
              if (first) {
                event.preventDefault();
                attach(first.fullName);
              }
            }
          }}
        />
        {loading && <div className="acpmux-cloud-repository-progress">{t("cloudRepository.searching")}</div>}
        {!loading && repos.length > 0 && (
          <VirtualList
            // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- the windowed list renders its rows as divs.
            role="list"
            id={listId}
            className="acpmux-cloud-repository-list"
            fade
            count={repos.length}
            estimateSize={rowHeight}
            measureRows
            activeIndex={focusedIndex}
            renderRow={(index, style, measure) => {
              const repo = repos[index]!;
              return (
                <CloudRepositoryOption
                  key={repo.fullName}
                  fullName={repo.fullName}
                  detail={attaching === repo.fullName ? t("cloudRepository.attaching") : sourceLabel(repo.source, t)}
                  disabled={Boolean(attaching)}
                  index={index}
                  setSize={repos.length}
                  style={style}
                  measure={measure}
                  onAttach={attach}
                  onFocusIndex={setFocusedIndex}
                  onTabFrom={tabFrom}
                  onMeasureWidth={measureRowWidth}
                />
              );
            }}
          />
        )}
        {!loading && repos.length === 0 && !error && (
          <div className="acpmux-cloud-repository-empty">{t("cloudRepository.empty")}</div>
        )}
        {error && (
          <div className="acpmux-cloud-repository-error" role="alert">
            {error}
          </div>
        )}
        {showOnboarding ? (
          <div className="acpmux-cloud-repository-actions" data-github-cloud-actions="">
            <Button
              bare
              type="button"
              className="acpmux-cloud-repository-connect"
              data-action="connect-github"
              data-choice="app"
              onClick={() => chooseSetup("app")}
            >
              {t("cloudRepository.connect")}
            </Button>
            <Button
              bare
              type="button"
              className="acpmux-cloud-repository-connect"
              data-action="use-local-github"
              data-choice="local"
              onClick={() => chooseSetup("local")}
            >
              {t("githubCloudSetup.local.title")}
            </Button>
          </div>
        ) : (
          connectUrl && (
            // The folder menu's own Connect GitHub (`github.connect`): the install comes back to cmux, which finishes
            // it and lists the repositories, instead of a web link that ends on the console (#46018).
            <button
              type="button"
              className="acpmux-cloud-repository-connect"
              data-action="connect-github"
              onClick={() => void request("github.connect", {}).catch(() => undefined)}
            >
              {t("cloudRepository.connect")}
            </button>
          )
        )}
      </div>
    </Popover>
  );
}
