// Lazily mounts the real cmux MarkdownEditor (Milkdown + ProseMirror) with the Linear Flush-Left +
// H1 outline rail (270ms fitted spring trajectory from md-outline-rail-lab Variant 1) and Cmd+S save.
import { memo, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type RefObject } from "react";
import { flushSync } from "react-dom";
import type { MarkdownEditor, EditorLabel } from "../markdown/editor";
import type { HeadingTarget } from "../markdown/links";
import { outlineHeadingKeys } from "../markdown/outline";
import "../markdown/styles.css";
import { Button } from "../../ui/Button";
import type { ActiveFileState } from "./store";
import { motionMode } from "../../ui/motion/motionMode";
import { useScrollEdges } from "../../ui/scrollEdges";
import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

export interface ReadingPrefs {
  font: "sans" | "serif" | "mono";
  size: 14 | 15 | 17;
  width: "58ch" | "68ch" | "84ch";
}

type OutlineOpen = "hover" | "pinned" | null;

const DEFAULT_LABELS: Record<EditorLabel, string> = {
  frontmatter: "Frontmatter",
  html: "HTML",
  definition: "Definition",
  source: "Source",
  plainText: "Plain text",
  document: "Markdown document",
  remoteImageBlocked: "Remote image hidden",
  remoteImageLoad: "Load image",
  comment: "Comment",
  deleteComment: "Delete comment",
};

const DASH_WIDTHS = [12, 8, 5] as const;
const RAIL_PAD_Y = 8;
const RAIL_PITCH = 14;
const MAX_DASHES = 46;

let markdownModule: Promise<typeof import("../markdown/editor")> | null = null;
function loadMarkdown() {
  if (!markdownModule) {
    markdownModule = import("../markdown/editor").catch((error) => {
      markdownModule = null;
      throw error;
    });
  }
  return markdownModule;
}

export const MarkdownOutlineRail = memo(function MarkdownOutlineRail({
  headings,
  activeHeading,
  bodyRef,
  scrollRef,
  hostRef,
  measureKey,
  onJump,
}: {
  headings: readonly HeadingTarget[];
  activeHeading: number;
  bodyRef: RefObject<HTMLDivElement | null>;
  scrollRef: RefObject<HTMLDivElement | null>;
  hostRef: RefObject<HTMLDivElement | null>;
  measureKey: string;
  onJump(index: number): void;
}) {
  const railRef = useRef<HTMLButtonElement | null>(null);
  const listRef = useRef<HTMLOListElement | null>(null);
  const [open, setOpen] = useState<OutlineOpen>(null);
  const [geometry, setGeometry] = useState({ railTop: 34, maxRailH: 520, bodyH: 640 });
  const [railFade, setRailFade] = useState({ top: false, bottom: false });
  // The open outline's fades are marked on the list itself (data-fade-top/-bottom), read once a frame
  // as it scrolls, resizes or changes (ui/scrollEdges.ts): no React state, so scrolling the list never
  // renders the outline again (a fade object set on each scroll event rendered it every frame).
  const listEdges = useScrollEdges();
  const listNode = useCallback(
    (node: HTMLOListElement | null) => {
      listRef.current = node;
      listEdges(node);
    },
    [listEdges],
  );

  useEffect(() => {
    if (!open) return;
    const onKey = (event: KeyboardEvent) => {
      if (
        event.defaultPrevented ||
        event.isComposing ||
        event.keyCode === 229 ||
        event.metaKey ||
        event.ctrlKey ||
        event.altKey ||
        event.shiftKey ||
        event.key !== "Escape"
      )
        return;
      event.preventDefault();
      setOpen(null);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [open]);

  useLayoutEffect(() => {
    const body = bodyRef.current;
    if (!body) return;
    const doc = body.ownerDocument;
    let pending = false;
    const readGeometry = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return null;
      }
      const currentBody = bodyRef.current;
      const host = hostRef.current;
      if (!currentBody) return null;
      const bRect = currentBody.getBoundingClientRect();
      const h = Math.round(bRect.height);
      if (h <= 0) return null;
      const nextMax = Math.min(MAX_DASHES * RAIL_PITCH + RAIL_PAD_Y * 2, Math.max(120, h - 32));
      const firstHeading = host?.querySelector("h1, h2, h3, h4, h5, h6") as HTMLElement | null;
      let h1OpticalY = 42;
      if (firstHeading && scrollRef.current) {
        const hRect = firstHeading.getBoundingClientRect();
        h1OpticalY = Math.round(hRect.top - bRect.top + scrollRef.current.scrollTop + hRect.height / 2);
      }
      const rawRailH = Math.max(1, headings.length) * RAIL_PITCH - (RAIL_PITCH - 1) + RAIL_PAD_Y * 2;
      const railH = Math.min(rawRailH, nextMax);
      const railTop = Math.min(Math.max(16, h1OpticalY - RAIL_PAD_Y), Math.max(16, h - railH - 16));
      return { railTop, maxRailH: nextMax, bodyH: h };
    };
    const applyGeometry = (next: { railTop: number; maxRailH: number; bodyH: number }) => {
      setGeometry((prev) =>
        prev.railTop === next.railTop && prev.maxRailH === next.maxRailH && prev.bodyH === next.bodyH ? prev : next,
      );
    };
    const initial = readGeometry();
    if (initial) applyGeometry(initial);
    // Phase 1 reads layout; Phase 2 commits synchronously via flushSync before paint.
    const onResize = (): (() => void) | undefined => {
      const next = readGeometry();
      if (!next) return;
      return () => {
        flushSync(() => applyGeometry(next));
      };
    };
    const onWindowResize = () => {
      const next = readGeometry();
      if (next) flushSync(() => applyGeometry(next));
    };
    const stopResize = observeElementResize(body, onResize);
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        pending = false;
        const next = readGeometry();
        if (next) flushSync(() => applyGeometry(next));
      }
    }, doc);
    const fallbackResize = typeof ResizeObserver === "undefined";
    if (fallbackResize) window.addEventListener("resize", onWindowResize, { passive: true });
    return () => {
      stopVisibility();
      stopResize();
      if (fallbackResize) window.removeEventListener("resize", onWindowResize);
    };
  }, [headings.length, measureKey, bodyRef, scrollRef, hostRef]);

  useLayoutEffect(() => {
    const rail = railRef.current;
    if (!rail || rail.clientHeight <= 0) return;
    const activeDash = rail.children[activeHeading] as HTMLElement | undefined;
    if (activeDash && rail.scrollHeight > rail.clientHeight) {
      rail.scrollTop = Math.max(0, activeDash.offsetTop - (rail.clientHeight - activeDash.offsetHeight) / 2);
    }
    const top = rail.scrollTop > 1;
    const bottom = rail.scrollTop + rail.clientHeight < rail.scrollHeight - 1;
    setRailFade((prev) => (prev.top === top && prev.bottom === bottom ? prev : { top, bottom }));
  }, [activeHeading, headings.length, geometry.maxRailH]);

  useLayoutEffect(() => {
    if (!open) return;
    const list = listRef.current;
    if (!list || list.clientHeight <= 0) return;
    const activeItem = list.children[activeHeading] as HTMLElement | undefined;
    if (activeItem && list.scrollHeight > list.clientHeight) {
      list.scrollTop = Math.max(0, activeItem.offsetTop - (list.clientHeight - activeItem.offsetHeight) / 2);
    }
  }, [open, activeHeading]);

  const keys = useMemo(() => outlineHeadingKeys(headings), [headings]);
  const minLevel = useMemo(() => {
    let min = Number.POSITIVE_INFINITY;
    for (let i = 0; i < headings.length; i++) {
      const level = headings[i]!.level;
      if (level < min) min = level;
    }
    return Number.isFinite(min) ? min : 1;
  }, [headings]);
  const firstDashY = geometry.railTop + RAIL_PAD_Y;
  const panelTop = Math.max(8, firstDashY - 19);
  const panelMaxH = Math.max(120, Math.min(geometry.maxRailH, geometry.bodyH - panelTop - 16));

  return (
    <div className="fv-outline-host" data-pinned={open === "pinned" ? "true" : undefined}>
      <nav
        className="fv-outline"
        aria-label="Document outline"
        data-open={open ?? undefined}
        onPointerLeave={() => setOpen((cur) => (cur === "hover" ? null : cur))}
      >
        <Button
          bare
          ref={railRef}
          className="fv-outline-rail"
          aria-label="Show outline"
          aria-expanded={open !== null}
          data-fade-top={railFade.top ? "true" : undefined}
          data-fade-bottom={railFade.bottom ? "true" : undefined}
          style={{ top: `${geometry.railTop}px`, maxHeight: `${geometry.maxRailH}px` }}
          onPointerEnter={() => setOpen((cur) => cur ?? "hover")}
          onClick={() => setOpen((cur) => (cur === "pinned" ? null : "pinned"))}
        >
          {headings.map((heading, idx) => {
            const depth = Math.min(2, Math.max(0, heading.level - minLevel));
            const width = DASH_WIDTHS[depth] ?? 5;
            const isActive = headings[activeHeading] === heading;
            return (
              <span
                key={keys[idx]}
                className="fv-outline-dash"
                data-active={isActive ? "true" : undefined}
                style={{ width: `${width}px` }}
              />
            );
          })}
        </Button>

        <div
          className="fv-outline-panel"
          aria-hidden={open === null}
          style={{ top: `${panelTop}px`, maxHeight: `${panelMaxH}px` }}
        >
          <ol ref={listNode} className="fv-outline-list">
            {headings.map((heading, idx) => {
              const depth = Math.min(2, Math.max(0, heading.level - minLevel));
              return (
                <li key={keys[idx]}>
                  <Button
                    bare
                    className="fv-outline-item"
                    data-depth={depth}
                    aria-current={idx === activeHeading ? "location" : undefined}
                    onClick={() => {
                      onJump(idx);
                      if (open === "hover") setOpen(null);
                    }}
                  >
                    {heading.text}
                  </Button>
                </li>
              );
            })}
          </ol>
        </div>
      </nav>
    </div>
  );
});

export function MarkdownFilePane({
  file,
  reading,
  onChange,
  onSave,
}: {
  file: ActiveFileState;
  reading: ReadingPrefs;
  onChange(text: string): void;
  onSave(): void;
}) {
  const bodyRef = useRef<HTMLDivElement | null>(null);
  const scrollRef = useRef<HTMLDivElement | null>(null);
  const hostRef = useRef<HTMLDivElement | null>(null);
  const editorRef = useRef<MarkdownEditor | null>(null);
  const loadedKeyRef = useRef<string>("");
  const initialFileRef = useRef(file);
  const callbacksRef = useRef({ onChange, onSave });

  const [headings, setHeadings] = useState<readonly HeadingTarget[]>([]);
  const [activeHeading, setActiveHeading] = useState(0);

  useEffect(() => {
    callbacksRef.current = { onChange, onSave };
  }, [onChange, onSave]);

  useEffect(() => {
    initialFileRef.current = file;
  }, [file]);

  useEffect(() => {
    const el = hostRef.current;
    if (!el) return;
    let cancelled = false;

    void loadMarkdown()
      .then(async ({ MarkdownEditor }) => {
        if (cancelled || !hostRef.current) return;
        const initial = initialFileRef.current;
        const editor = new MarkdownEditor({
          root: hostRef.current,
          readOnly: initial.readOnly,
          host: {
            openLink: () => undefined,
            imageURL: () => "",
            label: (key) => DEFAULT_LABELS[key],
          },
          onUserEdit: () => {
            queueMicrotask(() => {
              if (!cancelled && editorRef.current === editor) {
                callbacksRef.current.onChange(editor.snapshot().text);
              }
            });
          },
          onOutline: (next) => {
            setHeadings(next);
            setActiveHeading((cur) => (cur >= next.length ? 0 : cur));
          },
        });
        await editor.create();
        if (cancelled) {
          await editor.destroy();
          return;
        }
        editorRef.current = editor;
        loadedKeyRef.current = `${initial.path}::${initial.loadSeq}`;
        editor.load(initial.text);
      })
      .catch(() => {
        // Transient chunk/init failure already cleared markdownModule for the next mount.
      });

    return () => {
      cancelled = true;
      const current = editorRef.current;
      editorRef.current = null;
      loadedKeyRef.current = "";
      if (current) void current.destroy();
    };
  }, []);

  useLayoutEffect(() => {
    const editor = editorRef.current;
    if (!editor || file.loading) return;
    const key = `${file.path}::${file.loadSeq}`;
    if (loadedKeyRef.current === key) return;
    loadedKeyRef.current = key;
    editor.setReadOnly(file.readOnly);
    editor.load(file.text);
    if (scrollRef.current) scrollRef.current.scrollTop = 0;
  }, [file.path, file.loadSeq, file.text, file.readOnly, file.loading]);

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (
        event.defaultPrevented ||
        event.isComposing ||
        event.keyCode === 229 ||
        event.altKey ||
        event.shiftKey ||
        event.metaKey === event.ctrlKey
      )
        return;
      if (event.key.toLowerCase() === "s") {
        event.preventDefault();
        callbacksRef.current.onSave();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, []);

  useEffect(() => {
    const scrollEl = scrollRef.current;
    if (!scrollEl || headings.length < 2) return;
    const doc = scrollEl.ownerDocument;
    let frame = 0;
    let pending = false;
    const measureHeading = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const bodyTop = bodyRef.current?.getBoundingClientRect().top ?? 0;
      const nodes = hostRef.current?.querySelectorAll("h1, h2, h3, h4, h5, h6");
      if (!nodes?.length) return;
      // Binary-search document-ordered headings in O(log N) layout reads instead of scanning all N.
      const threshold = bodyTop + 110;
      let lo = 0;
      let hi = nodes.length - 1;
      let current = 0;
      while (lo <= hi) {
        const mid = (lo + hi) >>> 1;
        if (nodes[mid]!.getBoundingClientRect().top <= threshold) {
          current = mid;
          lo = mid + 1;
        } else {
          hi = mid - 1;
        }
      }
      setActiveHeading(current);
    };
    const onScroll = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      if (frame) return;
      frame = requestAnimationFrame(() => {
        frame = 0;
        measureHeading();
      });
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (frame) {
          cancelAnimationFrame(frame);
          frame = 0;
          pending = true;
        }
        return;
      }
      if (pending) {
        pending = false;
        measureHeading();
      }
    }, doc);
    scrollEl.addEventListener("scroll", onScroll, { passive: true });
    return () => {
      stopVisibility();
      scrollEl.removeEventListener("scroll", onScroll);
      if (frame) cancelAnimationFrame(frame);
    };
  }, [headings.length]);

  const jumpToHeading = useCallback((index: number) => {
    setActiveHeading(index);
    const scrollEl = scrollRef.current;
    const nodes = hostRef.current?.querySelectorAll("h1, h2, h3, h4, h5, h6");
    const target = nodes?.[index] as HTMLElement | undefined;
    if (target && scrollEl) {
      const delta = target.getBoundingClientRect().top - scrollEl.getBoundingClientRect().top;
      // Reduce Motion or motion off: the jump lands at once.
      const behavior = motionMode(scrollEl.ownerDocument, scrollEl) === "full" ? "smooth" : "auto";
      scrollEl.scrollTo({ top: Math.max(0, scrollEl.scrollTop + delta - 24), behavior });
    }
  }, []);

  const fontVar =
    reading.font === "serif"
      ? '"New York", "Iowan Old Style", Georgia, serif'
      : reading.font === "mono"
        ? "var(--cmux-md-code-font-family)"
        : "var(--font-ui)";

  return (
    <div
      className="fv-md"
      style={
        {
          "--cmux-md-font-family": fontVar,
          "--cmux-md-font-size": `${reading.size}px`,
          "--cmux-md-content-width": reading.width,
        } as React.CSSProperties
      }
    >
      <div className="fv-md-body" ref={bodyRef}>
        {headings.length >= 2 ? (
          <MarkdownOutlineRail
            key={file.path}
            headings={headings}
            activeHeading={activeHeading}
            bodyRef={bodyRef}
            scrollRef={scrollRef}
            hostRef={hostRef}
            measureKey={`${file.path}:${reading.size}:${reading.width}`}
            onJump={jumpToHeading}
          />
        ) : null}
        <main className="fv-md-scroll" ref={scrollRef}>
          <div className="md-doc selectable" ref={hostRef} />
        </main>
      </div>
    </div>
  );
}
