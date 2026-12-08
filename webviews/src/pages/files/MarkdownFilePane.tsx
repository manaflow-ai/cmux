// Lazily mounts the real cmux MarkdownEditor (Milkdown + ProseMirror) with the Linear Flush-Left +
// H1 outline rail (270ms fitted spring trajectory from md-outline-rail-lab Variant 1) and Cmd+S save.
import { memo, useCallback, useEffect, useRef, useState, type RefObject } from "react";
import type { MarkdownEditor, EditorLabel } from "../markdown/editor";
import type { HeadingTarget } from "../markdown/links";
import "../markdown/styles.css";
import type { ActiveFileState } from "./store";
import { useFilesStrings } from "./filesStrings";

export interface ReadingPrefs {
  font: "sans" | "serif" | "mono";
  size: 14 | 15 | 17;
  width: "58ch" | "68ch" | "84ch";
}

type OutlineOpen = "hover" | "pinned" | null;

/** The editor's labels: the markdown page's own keys (gen-strings.mjs adds them to this page's table). */
const LABEL_KEYS: Record<EditorLabel, string> = {
  frontmatter: "block.frontmatter",
  html: "block.html",
  definition: "block.definition",
  source: "block.source",
  plainText: "code.plainText",
  document: "page.title",
  remoteImageBlocked: "remoteImage.blocked",
  remoteImageLoad: "remoteImage.load",
  comment: "comment.marker",
  deleteComment: "comment.delete",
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

const MarkdownOutlineRail = memo(function MarkdownOutlineRail({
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
  const strings = useFilesStrings();
  const railRef = useRef<HTMLButtonElement | null>(null);
  const listRef = useRef<HTMLOListElement | null>(null);
  const [open, setOpen] = useState<OutlineOpen>(null);
  const [geometry, setGeometry] = useState({ railTop: 34, maxRailH: 520, bodyH: 640 });
  const [railFade, setRailFade] = useState({ top: false, bottom: false });
  const [listFade, setListFade] = useState({ top: false, bottom: false });

  useEffect(() => {
    if (!open) return;
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") setOpen(null);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [open]);

  useEffect(() => {
    const measure = () => {
      const body = bodyRef.current;
      const doc = hostRef.current;
      if (!body) return;
      const bRect = body.getBoundingClientRect();
      const h = Math.round(bRect.height);
      const nextMax = Math.min(MAX_DASHES * RAIL_PITCH + RAIL_PAD_Y * 2, Math.max(120, h - 32));
      const firstHeading = doc?.querySelector("h1, h2, h3, h4, h5, h6") as HTMLElement | null;
      let h1OpticalY = 42;
      if (firstHeading && scrollRef.current) {
        const hRect = firstHeading.getBoundingClientRect();
        h1OpticalY = Math.round(hRect.top - bRect.top + scrollRef.current.scrollTop + hRect.height / 2);
      }
      const rawRailH = Math.max(1, headings.length) * RAIL_PITCH - (RAIL_PITCH - 1) + RAIL_PAD_Y * 2;
      const railH = Math.min(rawRailH, nextMax);
      const railTop = Math.min(Math.max(16, h1OpticalY - RAIL_PAD_Y), Math.max(16, h - railH - 16));
      setGeometry({ railTop, maxRailH: nextMax, bodyH: h });
    };
    const raf = requestAnimationFrame(measure);
    window.addEventListener("resize", measure);
    return () => {
      cancelAnimationFrame(raf);
      window.removeEventListener("resize", measure);
    };
  }, [headings.length, measureKey, bodyRef, scrollRef, hostRef]);

  useEffect(() => {
    const rail = railRef.current;
    if (!rail) return;
    const activeDash = rail.children[activeHeading] as HTMLElement | undefined;
    if (activeDash && rail.scrollHeight > rail.clientHeight) {
      rail.scrollTop = Math.max(0, activeDash.offsetTop - (rail.clientHeight - activeDash.offsetHeight) / 2);
    }
    setRailFade({
      top: rail.scrollTop > 1,
      bottom: rail.scrollTop + rail.clientHeight < rail.scrollHeight - 1,
    });
  }, [activeHeading, headings.length, geometry.maxRailH]);

  useEffect(() => {
    if (!open) return;
    const list = listRef.current;
    if (!list) return;
    const activeItem = list.children[activeHeading] as HTMLElement | undefined;
    if (activeItem && list.scrollHeight > list.clientHeight) {
      list.scrollTop = Math.max(0, activeItem.offsetTop - (list.clientHeight - activeItem.offsetHeight) / 2);
    }
    setListFade({
      top: list.scrollTop > 1,
      bottom: list.scrollTop + list.clientHeight < list.scrollHeight - 1,
    });
  }, [open, activeHeading]);

  const minLevel = Math.min(...headings.map((h) => h.level));
  const firstDashY = geometry.railTop + RAIL_PAD_Y;
  const panelTop = Math.max(8, firstDashY - 19);
  const panelMaxH = Math.max(120, Math.min(geometry.maxRailH, geometry.bodyH - panelTop - 16));

  return (
    <div className="fv-outline-host" data-pinned={open === "pinned" ? "true" : undefined}>
      <nav
        className="fv-outline"
        aria-label={strings.t("files.outline.label")}
        data-open={open ?? undefined}
        onPointerLeave={() => setOpen((cur) => (cur === "hover" ? null : cur))}
      >
        <button
          ref={railRef}
          type="button"
          className="fv-outline-rail"
          aria-label={strings.t("files.outline.show")}
          aria-expanded={open !== null}
          data-fade-top={railFade.top ? "true" : undefined}
          data-fade-bottom={railFade.bottom ? "true" : undefined}
          style={{ top: `${geometry.railTop}px`, maxHeight: `${geometry.maxRailH}px` }}
          onPointerEnter={() => setOpen((cur) => cur ?? "hover")}
          onClick={() => setOpen((cur) => (cur === "pinned" ? null : "pinned"))}
        >
          {headings.map((heading) => {
            const depth = Math.min(2, Math.max(0, heading.level - minLevel));
            const width = DASH_WIDTHS[depth] ?? 5;
            const isActive = headings[activeHeading] === heading;
            return (
              <span
                key={`${heading.pos}:${heading.slug}`}
                className="fv-outline-dash"
                data-active={isActive ? "true" : undefined}
                style={{ width: `${width}px` }}
              />
            );
          })}
        </button>

        <div
          className="fv-outline-panel"
          aria-hidden={open === null}
          style={{ top: `${panelTop}px`, maxHeight: `${panelMaxH}px` }}
        >
          <ol
            ref={listRef}
            className="fv-outline-list"
            data-fade-top={listFade.top ? "true" : undefined}
            data-fade-bottom={listFade.bottom ? "true" : undefined}
            onScroll={(event) => {
              const el = event.currentTarget;
              setListFade({
                top: el.scrollTop > 1,
                bottom: el.scrollTop + el.clientHeight < el.scrollHeight - 1,
              });
            }}
          >
            {headings.map((heading, idx) => {
              const depth = Math.min(2, Math.max(0, heading.level - minLevel));
              return (
                <li key={`${heading.pos}:${heading.slug}`}>
                  <button
                    type="button"
                    className="fv-outline-item"
                    data-depth={depth}
                    aria-current={idx === activeHeading ? "location" : undefined}
                    onClick={() => {
                      onJump(idx);
                      if (open === "hover") setOpen(null);
                    }}
                  >
                    {heading.text}
                  </button>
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
  const strings = useFilesStrings();
  // The editor asks for a label long after it mounts: it reads the current table.
  const stringsRef = useRef(strings);
  useEffect(() => {
    stringsRef.current = strings;
  }, [strings]);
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
            label: (key) => stringsRef.current.t(LABEL_KEYS[key]),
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

  useEffect(() => {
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
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "s") {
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
    let frame = 0;
    const onScroll = () => {
      if (frame) return;
      frame = requestAnimationFrame(() => {
        frame = 0;
        const bodyTop = bodyRef.current?.getBoundingClientRect().top ?? 0;
        const nodes = hostRef.current?.querySelectorAll("h1, h2, h3, h4, h5, h6");
        if (!nodes?.length) return;
        let current = 0;
        nodes.forEach((node, idx) => {
          if (node.getBoundingClientRect().top - bodyTop <= 110) current = idx;
        });
        setActiveHeading(current);
      });
    };
    scrollEl.addEventListener("scroll", onScroll, { passive: true });
    return () => {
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
      scrollEl.scrollTo({ top: Math.max(0, scrollEl.scrollTop + delta - 24), behavior: "smooth" });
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
