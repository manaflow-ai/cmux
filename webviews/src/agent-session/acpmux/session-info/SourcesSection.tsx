import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useT } from "../i18n";
import { useSessionScopedState } from "../useSessionScopedState";

import { Icon } from "../icons/Icon";
import { rowIconSize } from "../icons/iconSize";

import type { SummarySource } from "../summary/sessionSummary";
import { extraFolderName } from "../extraFolders";
import { Menu, MenuButton, MenuItem, MenuPopup } from "../../../ui/Menu";
import { openPullRequestDiff, pullRequestDiffUrl } from "./pullRequestDiff";
import { heightAbove, useFoldMotion } from "./foldMotion";
import { revealControls } from "../../../ui/revealCover";
import { SOURCES_SHOWN, sourceLabels, sourcePath } from "./sourcesSectionModel";
import { pageOpensLink } from "./sessionInfoLinks";
import { SessionInfoFold } from "./SessionInfoSection";
import { WindowedRows } from "./WindowedRows";

type RowProps = {
  source: SummarySource;
  onOpenBeside?: (url: string) => void;
  onOpenImage?: (src: string, alt: string) => void;
  /// A pasted image's bytes by its id, when its prompt did not carry them.
  readImage?: (id: string) => Promise<string | undefined>;
  onOpenFile?: (path: string) => unknown;
  cwd?: string;
  onRemoveFolder?: (folder: string) => Promise<unknown> | unknown;
};

export function SourcesSection({
  sources,
  folders = [],
  expanded,
  onExpandedChange,
  ...navigation
}: Omit<RowProps, "source"> & {
  sources: readonly SummarySource[];
  /// The folders the chat sees beside its own (acpmux `additionalDirectories`), listed first. Leo,
  /// 2026-11-03: "being able to have chatgpt (and in this case, any harnesses) see whatever
  /// folders/files would be cool".
  folders?: readonly string[];
  expanded: boolean;
  onExpandedChange: (expanded: boolean) => void;
}) {
  const t = useT();
  // A fold that would hold back one row shows it instead (OutputsSection `OUTPUTS_SHOWN`).
  const folds = sources.length - SOURCES_SHOWN >= 2;
  // Show more grows the list in place and Show less closes it over the rows that go (foldMotion.ts).
  const fold = useFoldMotion<HTMLUListElement>(expanded, (list) =>
    heightAbove(list, list.children[folders.length + SOURCES_SHOWN]),
  );
  const { ref: foldRef } = fold;
  const shown = folds && !fold.drawn ? sources.slice(0, SOURCES_SHOWN) : sources;
  const labels = sourceLabels(t, sources);
  return (
    <>
      <ul ref={foldRef} className="acpmux-session-info-list" data-section="sources">
        {folders.map((folder) => (
          <FolderRow key={`folder:${folder}`} folder={folder} onRemove={navigation.onRemoveFolder} />
        ))}
        <WindowedRows
          items={shown}
          render={(source, index) => (
            <SourceRow
              key={source.image ? `image:${source.image.id}` : `${source.kind}:${source.url ?? source.label}`}
              source={source}
              label={labels[index]!}
              {...navigation}
            />
          )}
        />
      </ul>
      {folds && (
        <SessionInfoFold
          className="acpmux-session-info-sources-fold"
          open={expanded}
          onToggle={() => fold.toggle(!expanded, onExpandedChange)}
        >
          {expanded
            ? t("sessionInfo.outputs.showLess")
            : t("sessionInfo.list.showMore", { n: sources.length - SOURCES_SHOWN })}
        </SessionInfoFold>
      )}
    </>
  );
}

const FAILURE_CLEAR_MS = 4_000;

function useAutoClearFailure(failure: string | undefined, setFailure: (value: string | undefined) => void) {
  useEffect(() => {
    if (!failure) return;
    const start = Date.now();
    // timeout: clear transient source action failure after 4s (hibernates while hidden)
    const dueAt = start + FAILURE_CLEAR_MS;
    let done = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe = () => {};
    const finish = () => {
      if (done) return;
      done = true;
      timer = undefined;
      unsubscribe();
      setFailure(undefined);
    };
    const arm = (now = Date.now()) => {
      if (done || timer !== undefined || isPageHidden()) return;
      const remaining = Math.max(0, dueAt - now);
      if (remaining === 0) {
        finish();
        return;
      }
      // timeout: clear transient source action failure (hibernates while hidden)
      timer = setTimeout(() => {
        timer = undefined;
        if (done || isPageHidden()) return;
        finish();
      }, remaining);
    };
    arm(start);
    if (!done) {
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
    return () => {
      done = true;
      unsubscribe();
      if (timer !== undefined) clearTimeout(timer);
    };
  }, [failure, setFailure]);
}

function runAsyncAction<T>(action: () => Promise<T> | T): Promise<T> {
  try {
    return Promise.resolve(action());
  } catch (error) {
    return Promise.reject(error);
  }
}

function FolderRow({
  folder,
  onRemove,
}: {
  folder: string;
  onRemove?: (folder: string) => Promise<unknown> | unknown;
}) {
  const t = useT();
  const [failure, setFailure] = useState<string>();
  const mounted = useRef(true);
  const pending = useRef(false);
  const generation = useRef(0);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      generation.current += 1;
      pending.current = false;
    };
  }, []);
  useEffect(() => {
    generation.current += 1;
    pending.current = false;
    setFailure(undefined);
  }, [folder]);
  useAutoClearFailure(failure, setFailure);
  const name = extraFolderName(folder);
  return (
    // tooltip-allow: the row shows the folder's name; the tooltip is its full path
    <li className="acpmux-session-info-source ui-reveal-host" data-kind="folder" title={folder}>
      {failure ? (
        <span role="alert">{failure}</span>
      ) : (
        <span className="acpmux-session-info-source__link">
          <Icon name="folder" size={rowIconSize(12)} row />
          <span className="acpmux-session-info-source__label ui-reveal-text">{name}</span>
        </span>
      )}
      {onRemove && !failure && (
        <span className="acpmux-session-info-source__actions" ref={revealControls}>
          <button
            type="button"
            className="acpmux-session-info-icon-button acpmux-session-info-source__more"
            aria-label={t("composer.removeFolder", { name })}
            onClick={() => {
              if (pending.current) return;
              pending.current = true;
              const id = ++generation.current;
              setFailure(undefined);
              void runAsyncAction(() => onRemove(folder))
                .catch((error: unknown) => {
                  if (!mounted.current || generation.current !== id) return;
                  setFailure(error instanceof Error ? error.message : t("image.actionFailed"));
                })
                .finally(() => {
                  if (generation.current === id) pending.current = false;
                });
            }}
          >
            <Icon name="action.close" size={14} />
          </button>
        </span>
      )}
    </li>
  );
}

function SourceRow({
  source,
  label,
  onOpenBeside,
  onOpenImage,
  readImage,
  onOpenFile,
  cwd,
}: RowProps & { label: string }) {
  const t = useT();
  const path = source.kind === "file" ? sourcePath(source.label, cwd) : undefined;
  // The same chat and path can move off this Mac and back. The local action disappears
  // while away, even though the row label and session id stay the same.
  const sourceScopeKey = `${source.kind ?? ""}\0${source.url ?? ""}\0${source.label ?? ""}\0${source.image?.id ?? ""}\0${source.image?.src ?? ""}\0${onOpenFile ? (path ?? "") : ""}`;
  const [failure, setFailure] = useSessionScopedState<string | undefined>(sourceScopeKey, undefined);
  const mounted = useRef(true);
  const pending = useRef(false);
  const generation = useRef(0);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      generation.current += 1;
      pending.current = false;
    };
  }, []);
  useLayoutEffect(() => {
    generation.current += 1;
    pending.current = false;
  }, [sourceScopeKey]);
  useAutoClearFailure(failure, setFailure);
  const icon = {
    file: "file.text",
    mcp: "extension",
    pullRequest: "git.pullrequest",
    issue: "git.pullrequest",
    url: "link.web",
    image: "site.permission.images",
  } as const;
  const content = (
    <>
      <Icon name={icon[source.kind ?? "url"]} size={rowIconSize(12)} row />
      <span className="acpmux-session-info-source__label">{label || t("image.viewer")}</span>
    </>
  );
  const image = source.image;
  let target = content;
  if (image && onOpenImage && (image.src || readImage))
    target = (
      <button
        type="button"
        className="acpmux-session-info-source__link"
        onClick={() => {
          if (pending.current) return;
          pending.current = true;
          const id = ++generation.current;
          setFailure(undefined);
          void runAsyncAction(() => image.src ?? readImage?.(image.id))
            .then((src) => {
              if (!mounted.current || generation.current !== id) return;
              if (!src) throw new Error(t("image.unavailable"));
              onOpenImage(src, label || t("image.viewer"));
            })
            .catch((error: unknown) => {
              if (!mounted.current || generation.current !== id) return;
              setFailure(error instanceof Error ? error.message : t("image.actionFailed"));
            })
            .finally(() => {
              if (generation.current === id) pending.current = false;
            });
        }}
      >
        {content}
      </button>
    );
  else if (path && onOpenFile)
    target = (
      <button
        type="button"
        className="acpmux-session-info-source__link"
        onClick={() => {
          if (pending.current) return;
          pending.current = true;
          const id = ++generation.current;
          setFailure(undefined);
          void runAsyncAction(() => onOpenFile(path))
            .catch((error: unknown) => {
              if (!mounted.current || generation.current !== id) return;
              setFailure(error instanceof Error ? error.message : t("changes.openFailed"));
            })
            .finally(() => {
              if (generation.current === id) pending.current = false;
            });
        }}
      >
        {content}
      </button>
    );
  else if (source.kind !== "file" && source.url)
    target = (
      <a
        className="acpmux-session-info-source__link"
        href={source.url}
        onClick={(event) => {
          // A cmux app link keeps the anchor's own click, which the App opens (sessionInfoLinks.ts).
          if (
            !onOpenBeside ||
            !pageOpensLink(source.url) ||
            event.button !== 0 ||
            event.metaKey ||
            event.ctrlKey ||
            event.altKey ||
            event.shiftKey
          )
            return;
          event.preventDefault();
          onOpenBeside(source.url);
        }}
      >
        {content}
      </a>
    );
  // A pull request the chat named opens its diff from its ⋯ menu, as a Changes row does.
  const diffUrl = onOpenBeside && source.kind === "pullRequest" ? pullRequestDiffUrl(source.url) : undefined;
  // The ⋯ shows on hover only, so it lies over the label's end instead of taking room of its own
  // (ui/revealCover.ts measures it for the label's fade; sessionInfo.css).
  return (
    <li className="acpmux-session-info-source ui-reveal-host">
      {failure ? <span role="alert">{failure}</span> : target}
      {diffUrl && !failure && (
        <span className="acpmux-session-info-source__actions" ref={revealControls}>
          <Menu>
            <MenuButton
              className="acpmux-session-info-icon-button acpmux-session-info-source__more"
              label={t("sessionInfo.changes.more", { reference: source.label })}
              aria-haspopup="menu"
            >
              <Icon name="action.more" size={14} />
            </MenuButton>
            <MenuPopup
              className="acpmux-session-info-menu"
              label={t("sessionInfo.changes.actions", { reference: source.label })}
              align="end"
            >
              <MenuItem className="acpmux-session-info-menu__item" onSelect={() => openPullRequestDiff(diffUrl)}>
                {t("sessionInfo.changes.viewDiff")}
              </MenuItem>
            </MenuPopup>
          </Menu>
        </span>
      )}
    </li>
  );
}
