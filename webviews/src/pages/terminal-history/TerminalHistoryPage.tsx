import { lazy, memo, Suspense, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { isPromptMarkdown } from "../../agent-session/acpmux/conversation/promptMarkdown";
import { afterPaint } from "../../protocol/intents/schedule";
import { KeyHint } from "../../ui/KeyHint";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import type { Strings } from "../shared/i18n";
import { RawRecord } from "./RawRecord";
import type { TerminalHistoryStore } from "./store";
import { hitTurn, type TranscriptHit, type TranscriptTurn } from "./types";

// Show the transcript text before loading the chat's Markdown and code-rendering dependencies.
const FormattedMessage = lazy(async () => {
  await new Promise<void>((resolve) => afterPaint(resolve));
  return import("./FormattedMessage");
});

export type TerminalHistoryPageProps = {
  store: TerminalHistoryStore;
  strings: Strings;
  fixture?: { title?: string; turns?: TranscriptTurn[]; before?: number | null; query?: string };
};

export function TerminalHistoryPage({ store, strings, fixture }: TerminalHistoryPageProps) {
  const snapshot = useSyncExternalStore(store.subscribe, store.getSnapshot);
  const viewport = useRef<HTMLDivElement>(null);
  const placeLatest = useRef(true);
  const mountedRef = useRef(true);
  const loadingOlderRef = useRef(false);
  const replacingPageRef = useRef(false);
  const loadOlderGenRef = useRef(0);
  const jumpGenRef = useRef(0);
  const cancelScrollCheckFrame = useRef<(() => void) | null>(null);
  const cancelLoadOlderFrame = useRef<(() => void) | null>(null);
  const cancelJumpFrame = useRef<(() => void) | null>(null);
  const pendingLoadOlderRun = useRef<(() => void) | null>(null);
  const pendingJumpRun = useRef<(() => void) | null>(null);
  const clearSlot = (slot: { current: (() => void) | null }, deferred?: { current: (() => void) | null }) => {
    slot.current?.();
    slot.current = null;
    if (deferred) deferred.current = null;
  };
  const [selected, select] = useState<TranscriptHit>();
  const turns = fixture?.turns ?? snapshot.turns;
  const title = fixture?.title || snapshot.title || strings.t("terminalHistory.tab");
  const query = fixture?.query ?? snapshot.query;
  const hitKeys = useMemo(() => {
    const keys = new Set<string>();
    for (let i = 0; i < snapshot.hits.length; i += 1)
      keys.add(`${snapshot.hits[i]!.pageEnd}:${hitTurn(snapshot.hits[i]!)}`);
    return keys;
  }, [snapshot.hits]);

  const scheduleFrame = (
    el: HTMLElement | null,
    slot: { current: (() => void) | null },
    deferred: { current: (() => void) | null },
    run: () => void,
  ) => {
    slot.current?.();
    slot.current = null;
    deferred.current = run;
    const doc = el?.ownerDocument;
    if (isPageHidden(doc)) return;
    const win = doc?.defaultView;
    const raf = win?.requestAnimationFrame ?? globalThis.requestAnimationFrame;
    const caf = win?.cancelAnimationFrame ?? globalThis.cancelAnimationFrame;
    if (raf) {
      const id = raf(() => {
        slot.current = null;
        deferred.current = null;
        run();
      });
      slot.current = () => caf?.(id);
    } else {
      deferred.current = null;
      run();
    }
  };

  useLayoutEffect(() => {
    if (fixture || !placeLatest.current || snapshot.loading || !turns.length || !viewport.current) return;
    placeLatest.current = false;
    viewport.current.scrollTop = viewport.current.scrollHeight;
  }, [fixture, snapshot.loading, turns]);
  useLayoutEffect(() => {
    mountedRef.current = true;
    const doc = viewport.current?.ownerDocument ?? (typeof document === "undefined" ? undefined : document);
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        clearSlot(cancelScrollCheckFrame);
        clearSlot(cancelLoadOlderFrame);
        clearSlot(cancelJumpFrame);
        return;
      }
      const older = pendingLoadOlderRun.current;
      if (older) {
        pendingLoadOlderRun.current = null;
        older();
      }
      const jumpRun = pendingJumpRun.current;
      if (jumpRun) {
        pendingJumpRun.current = null;
        jumpRun();
      }
    }, doc);
    return () => {
      mountedRef.current = false;
      stopVisibility();
      loadingOlderRef.current = false;
      replacingPageRef.current = false;
      loadOlderGenRef.current += 1;
      jumpGenRef.current += 1;
      clearSlot(cancelScrollCheckFrame);
      clearSlot(cancelLoadOlderFrame, pendingLoadOlderRun);
      clearSlot(cancelJumpFrame, pendingJumpRun);
    };
  }, []);

  const loadOlder = async () => {
    const el = viewport.current;
    const prior = store.getSnapshot();
    if (
      !el ||
      loadingOlderRef.current ||
      replacingPageRef.current ||
      prior.loading ||
      prior.loadingOlder ||
      prior.before === null
    )
      return;
    loadingOlderRef.current = true;
    const gen = ++loadOlderGenRef.current;
    clearSlot(cancelLoadOlderFrame, pendingLoadOlderRun);
    const top = el.getBoundingClientRect().top;
    const articles = el.querySelectorAll<HTMLElement>("article");
    let anchor: HTMLElement | undefined;
    let oldTop: number | undefined;
    for (let i = 0; i < articles.length; i += 1) {
      const row = articles[i]!;
      const rect = row.getBoundingClientRect();
      if (rect.bottom >= top) {
        anchor = row;
        oldTop = rect.top;
        break;
      }
    }
    try {
      await store.loadOlder();
    } catch {
      return;
    } finally {
      if (loadOlderGenRef.current === gen) loadingOlderRef.current = false;
    }
    if (!mountedRef.current || loadOlderGenRef.current !== gen) return;
    if (!anchor || oldTop === undefined || store.getSnapshot().before === prior.before) return;
    scheduleFrame(el, cancelLoadOlderFrame, pendingLoadOlderRun, () => {
      if (!mountedRef.current || loadOlderGenRef.current !== gen) return;
      if (anchor.isConnected) el.scrollTop += anchor.getBoundingClientRect().top - oldTop;
    });
  };
  const jump = async (hit: TranscriptHit) => {
    const gen = ++jumpGenRef.current;
    replacingPageRef.current = true;
    loadOlderGenRef.current += 1;
    loadingOlderRef.current = false;
    clearSlot(cancelLoadOlderFrame, pendingLoadOlderRun);
    clearSlot(cancelJumpFrame, pendingJumpRun);
    let ok = false;
    try {
      ok = Boolean(await store.jumpToHit(hit));
    } catch {
      return;
    } finally {
      if (jumpGenRef.current === gen) replacingPageRef.current = false;
    }
    if (!ok || !mountedRef.current || jumpGenRef.current !== gen) return;
    select(hit);
    scheduleFrame(viewport.current, cancelJumpFrame, pendingJumpRun, () => {
      if (!mountedRef.current || jumpGenRef.current !== gen) return;
      viewport.current
        ?.querySelector(`[data-turn-key="${hit.pageEnd}:${hitTurn(hit)}"]`)
        ?.scrollIntoView({ block: "center" });
    });
  };
  return (
    <main className="terminal-history-page">
      <div>
        <header className="terminal-history-header">
          <h1>{title}</h1>
          <label className="terminal-history-search">
            <input
              type="search"
              value={query}
              aria-label={strings.t("find.placeholder")}
              placeholder={strings.t("find.placeholder")}
              onChange={(event) => {
                jumpGenRef.current += 1;
                replacingPageRef.current = false;
                clearSlot(cancelJumpFrame, pendingJumpRun);
                select(undefined);
                void store.find(event.target.value);
              }}
            />
            <KeyHint keys="⌘F" className="terminal-history-search-key" aria-hidden="true" />
          </label>
        </header>
        {query && !fixture && (
          <nav className="terminal-history-results" aria-label={strings.t("find.placeholder")}>
            {snapshot.hits.map((hit, i) => (
              <button type="button" key={`${hit.pageEnd}-${hitTurn(hit)}-${i}`} onClick={() => void jump(hit)}>
                {hit.snippet}
              </button>
            ))}
            {snapshot.searching && <output>{strings.t("files.searching")}</output>}
            {!snapshot.searching && snapshot.searchComplete && !snapshot.hits.length && (
              <output>{strings.t("find.noResults")}</output>
            )}
            {!snapshot.searching && !snapshot.searchComplete && (
              <button type="button" onClick={() => void store.continueFind()}>
                {strings.t("find.next")}
              </button>
            )}
          </nav>
        )}
        {snapshot.error && !fixture && (
          <p className="terminal-history-error" role="alert">
            {snapshot.error}
          </p>
        )}
      </div>
      <div
        ref={viewport}
        className="terminal-history-scroll"
        onScroll={() => {
          if (fixture || snapshot.before === null || snapshot.loadingOlder || cancelScrollCheckFrame.current) return;
          const el = viewport.current;
          if (!el || isPageHidden(el.ownerDocument)) return;
          const win = el.ownerDocument.defaultView;
          if (win?.requestAnimationFrame) {
            const id = win.requestAnimationFrame(() => {
              cancelScrollCheckFrame.current = null;
              if (el.isConnected && el.scrollTop < 420) void loadOlder();
            });
            cancelScrollCheckFrame.current = () => win.cancelAnimationFrame?.(id);
          } else if (el.scrollTop < 420) {
            void loadOlder();
          }
        }}
      >
        {snapshot.before !== null && !fixture && (
          <button
            type="button"
            className="terminal-history-older"
            disabled={snapshot.loadingOlder}
            onClick={() => void loadOlder()}
          >
            {strings.t(snapshot.loadingOlder ? "transcript.loadingOlder" : "inbox.earlier")}
          </button>
        )}
        {snapshot.loading && !fixture && (
          <output className="terminal-history-status">{strings.t("transcript.loading")}</output>
        )}
        {!snapshot.loading && !turns.length && (
          <p className="terminal-history-status">{strings.t("subagents.empty.title")}</p>
        )}
        {turns.map((turn, i) => {
          const key = turn.pageEnd !== undefined ? `${turn.pageEnd}:${turn.turnIndex}` : String(i);
          return (
            <Turn
              key={key}
              identity={key}
              turn={turn}
              store={store}
              strings={strings}
              highlighted={hitKeys.has(key)}
              rawOffset={
                selected?.role === "raw" && selected.rawStart === turn.raw?.start ? selected.rawOffset : undefined
              }
            />
          );
        })}
        {snapshot.hasNewer && !fixture && (
          <button
            type="button"
            className="terminal-history-older"
            onClick={() => {
              jumpGenRef.current += 1;
              replacingPageRef.current = false;
              clearSlot(cancelJumpFrame, pendingJumpRun);
              loadOlderGenRef.current += 1;
              loadingOlderRef.current = false;
              clearSlot(cancelLoadOlderFrame, pendingLoadOlderRun);
              placeLatest.current = true;
              void store.returnToLatest();
            }}
          >
            {strings.t("transcript.jumpLatest")}
          </button>
        )}
      </div>
    </main>
  );
}

function Message({ text, at }: { text: string; at?: number }) {
  const literal = <p>{text}</p>;
  return isPromptMarkdown(text) ? (
    <Suspense fallback={literal}>
      <FormattedMessage text={text} at={at} />
    </Suspense>
  ) : (
    literal
  );
}

const Turn = memo(function Turn({
  identity,
  turn,
  store,
  strings,
  highlighted,
  rawOffset,
}: {
  identity: string;
  turn: TranscriptTurn;
  store: TerminalHistoryStore;
  strings: Strings;
  highlighted: boolean;
  rawOffset?: number;
}) {
  return (
    <article
      className={`terminal-history-turn${highlighted ? " is-highlighted" : ""}`}
      data-turn-key={identity}
      data-page-end={turn.pageEnd}
      data-source-turn={turn.turnIndex}
    >
      {turn.raw ? (
        <RawRecord store={store} strings={strings} section={turn.raw} matchOffset={rawOffset} />
      ) : (
        <>
          {(turn.prompt || turn.promptMore !== undefined) && (
            <section className="terminal-history-message terminal-history-message-user">
              <h2>{strings.t("transcript.you")}</h2>
              <Message text={turn.prompt} at={turn.promptAt} />
              {turn.promptMore !== undefined && (
                <button
                  type="button"
                  className="terminal-history-more"
                  onClick={() => void store.loadMore(turn, "user")}
                >
                  {strings.t("message.more")}
                </button>
              )}
            </section>
          )}
          {!!turn.tools.length && (
            <details className="terminal-history-tools">
              <summary>
                {turn.tools.length} {strings.t("ledger.total.tools")}
              </summary>
              <ul>
                {turn.tools.map((tool, i) => (
                  <li key={i}>{tool.title}</li>
                ))}
              </ul>
            </details>
          )}
          {(turn.answer || turn.answerMore !== undefined) && (
            <section className="terminal-history-message terminal-history-message-assistant">
              <h2>{strings.t("transcript.agent")}</h2>
              <Message text={turn.answer} at={turn.answerAt} />
              {turn.answerMore !== undefined && (
                <button
                  type="button"
                  className="terminal-history-more"
                  onClick={() => void store.loadMore(turn, "assistant")}
                >
                  {strings.t("message.more")}
                </button>
              )}
            </section>
          )}
        </>
      )}
    </article>
  );
});
