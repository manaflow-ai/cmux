"use client";

import { useCallback, useEffect, useLayoutEffect, useRef, type ComponentType, type ReactNode } from "react";
import {
  Columns2,
  Globe,
  Layers,
  MessagesSquare,
  Search,
  SquarePlus,
} from "./icons";

type Glyph = ComponentType<{ size?: number; strokeWidth?: number; className?: string }>;

export type DemoBackgroundId =
  | "none"
  | "desktop"
  | "monet-sunrise"
  | "dahl-clouds"
  | "starry-night"
  | "bierstadt-rockies";

export type PaletteSubpage = "root" | "background";

export type BackgroundPreset = {
  id: DemoBackgroundId;
  title: string;
  section: "Background" | "Art";
  thumb?: string;
  /** CSS background image when the wallpaper follows the page theme. */
  backgroundImage?: string;
};

export const DEMO_BACKGROUNDS: BackgroundPreset[] = [
  // The page's own wallpaper (--next-wall in next-landing.css).
  {
    id: "desktop",
    title: "Desktop Wallpaper",
    section: "Background",
    backgroundImage: "var(--next-wall)",
  },
  { id: "none", title: "None", section: "Background" },
  {
    id: "monet-sunrise",
    title: "Impression, Sunrise · Claude Monet",
    section: "Art",
    thumb: "/next/live/monet-impression-sunrise.avif",
  },
  {
    id: "dahl-clouds",
    title: "Cloud Study · Johan Christian Dahl",
    section: "Art",
    thumb: "/next/live/dahl-cloud-study.avif",
  },
  {
    id: "starry-night",
    title: "The Starry Night · Vincent van Gogh",
    section: "Art",
    thumb: "/next/live/starry-night.webp",
  },
  {
    id: "bierstadt-rockies",
    title: "A Storm in the Rocky Mountains · Albert Bierstadt",
    section: "Art",
    thumb: "/next/live/bierstadt-storm-rockies.avif",
  },
];

// Every background paints its own layer inside the window, so the window
// never shows the page (and the faded edges of its painting) through it.
export const ART_OVERLAY_LAYERS = DEMO_BACKGROUNDS.flatMap((b) => {
  const backgroundImage = b.backgroundImage ?? (b.thumb && `url(${b.thumb})`);
  return backgroundImage ? [{ id: b.id, backgroundImage }] : [];
});

// `strokeWidth` is in the 24-unit box of the Lucide glyphs beside it, so it draws as thin as they do.
function PhotoFrameIcon({ size = 16, strokeWidth = 1.6, className }: { size?: number; strokeWidth?: number; className?: string }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={(strokeWidth * 16) / 24}
      strokeLinecap="round"
      strokeLinejoin="round"
      className={className}
      aria-hidden="true"
    >
      <rect x="2" y="3" width="12" height="10" rx="2" />
      <circle cx="5.7" cy="6.4" r="1" fill="currentColor" stroke="none" />
      <path d="m14 10.6-3.2-3.2-4.6 4.6" />
    </svg>
  );
}

function DesktopWallpaperIcon() {
  return (
    <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.45" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <rect x="2" y="3.2" width="12" height="9.6" rx="1.8" />
      <path d="M2 6h12" />
    </svg>
  );
}

function NoneIcon() {
  return (
    <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.45" strokeLinecap="round" aria-hidden="true">
      <circle cx="8" cy="8" r="5.5" />
      <path d="m4.2 4.2 7.6 7.6" />
    </svg>
  );
}

export type PaletteCommand = {
  id: string;
  title: string;
  section: "Suggested" | "Actions";
  icon: Glyph;
  keys?: string[];
};

const PALETTE_COMMANDS: PaletteCommand[] = [
  { id: "newTab", title: "New Tab", section: "Suggested", icon: SquarePlus, keys: ["⌘", "T"] },
  { id: "splitRight", title: "Split Right", section: "Suggested", icon: Columns2, keys: ["⌘", "D"] },
  { id: "splitDown", title: "Split Down", section: "Suggested", icon: Columns2, keys: ["⇧", "⌘", "D"] },
  { id: "newBrowserTab", title: "New Browser Tab", section: "Suggested", icon: Globe, keys: ["⇧", "⌘", "L"] },
  { id: "newAgentChat", title: "New Agent Chat", section: "Suggested", icon: MessagesSquare, keys: ["⌘", "I"] },
  { id: "newWorkspace", title: "New Workspace", section: "Suggested", icon: Layers, keys: ["⌘", "N"] },
  { id: "openChief", title: "Open Chief", section: "Actions", icon: MessagesSquare },
  { id: "setBackground", title: "Set Background", section: "Actions", icon: PhotoFrameIcon },
  { id: "resetPanes", title: "Reset Pane Layout", section: "Actions", icon: Layers },
];

const HINTS = [
  ["@", "Tabs"],
  ["#", "Workspaces"],
  [">", "Commands"],
  [",", "Settings"],
  ["?", "Scopes"],
] as const;

export function paletteRows(query: string): PaletteCommand[] {
  const q = query.trim().toLowerCase();
  if (!q) return PALETTE_COMMANDS;
  const hits = PALETTE_COMMANDS.filter((c) => c.title.toLowerCase().includes(q));
  hits.sort(
    (a, b) =>
      Number(!a.title.toLowerCase().startsWith(q)) - Number(!b.title.toLowerCase().startsWith(q)),
  );
  return hits;
}

function backgroundRows(query: string): BackgroundPreset[] {
  const q = query.trim().toLowerCase();
  if (!q) return DEMO_BACKGROUNDS;
  return DEMO_BACKGROUNDS.filter((bg) => bg.title.toLowerCase().includes(q));
}

function Title({ text, query }: { text: string; query: string }) {
  const q = query.trim().toLowerCase();
  const at = q ? text.toLowerCase().indexOf(q) : -1;
  if (at < 0) return <span className="cp-title">{text}</span>;
  return (
    <span className="cp-title matched">
      {text.slice(0, at)}
      <b>{text.slice(at, at + q.length)}</b>
      {text.slice(at + q.length)}
    </span>
  );
}

function Keys({ keys }: { keys: string[] }) {
  return (
    <span className="cp-keys">
      {keys.map((k, i) => (
        <span key={`${k}-${i}`} className={`cp-key${[...k].length > 1 ? " word" : ""}`}>
          {k}
        </span>
      ))}
    </span>
  );
}

/**
 * The result list (PaletteListView in ScrollEdgeFadeView): its rows fade out at an edge only while more of them are
 * hidden past it, as the app's list does; at rest the top is sharp.
 */
function FadeList({ label, depKey, children }: { label: string; depKey: string; children: ReactNode }) {
  const ref = useRef<HTMLDivElement>(null);
  const measure = useCallback(() => {
    const el = ref.current;
    if (!el) return;
    el.toggleAttribute("data-fade-top", el.scrollTop > 0.5);
    el.toggleAttribute("data-fade-bottom", el.scrollTop + el.clientHeight < el.scrollHeight - 0.5);
  }, []);
  useLayoutEffect(measure, [measure, depKey]);
  return (
    <div ref={ref} className="cp-list" role="listbox" aria-label={label} onScroll={measure}>
      {children}
    </div>
  );
}

function BackgroundList({
  rows,
  query,
  activeIdx,
  activeBackground,
  onHoverRow,
  onSelect,
}: {
  rows: BackgroundPreset[];
  query: string;
  activeIdx: number;
  activeBackground: DemoBackgroundId;
  onHoverRow: (i: number, id: DemoBackgroundId) => void;
  onSelect: (id: DemoBackgroundId) => void;
}) {
  const sections = query.trim()
    ? [{ title: "Background", rows }]
    : [
        { title: "Background", rows: rows.filter((r) => r.section === "Background") },
        { title: "Art", rows: rows.filter((r) => r.section === "Art") },
      ];

  let idxCounter = 0;

  return (
    <FadeList label="Choose background" depKey={`bg:${query}:${rows.length}`}>
      {sections.map((section, si) => (
        <div key={section.title} className={`cp-section${si === 0 ? " first" : ""}`}>
          <div className="cp-header">{section.title}</div>
          {section.rows.map((row) => {
            const idx = idxCounter++;
            const on = activeIdx === idx;
            const checked = row.id === activeBackground;
            return (
              <button
                key={row.id}
                type="button"
                role="option"
                aria-selected={on}
                data-tour={`cp-bg-${row.id}`}
                className={`cp-row${on ? " on" : ""}`}
                onMouseEnter={() => onHoverRow(idx, row.id)}
                onClick={() => onSelect(row.id)}
              >
                {row.thumb ? (
                  <img src={row.thumb} alt="" width={22} height={22} className="cp-bg-thumb" />
                ) : (
                  <span className="cp-tile">
                    {row.id === "desktop" ? <DesktopWallpaperIcon /> : <NoneIcon />}
                  </span>
                )}
                <Title text={row.title} query={query} />
                {checked && <span className="cp-kind">{"\u2713"}</span>}
              </button>
            );
          })}
        </div>
      ))}
      {rows.length === 0 && <div className="cp-empty">No backgrounds match “{query}”</div>}
    </FadeList>
  );
}

type InteractiveProps = {
  query: string;
  sel: number;
  subpage: PaletteSubpage;
  activeBackground: DemoBackgroundId;
  locked?: boolean;
  onChangeQuery: (q: string) => void;
  onChangeSel: (i: number) => void;
  onPreviewBackground: (id: DemoBackgroundId | null) => void;
  onBackToRoot: () => void;
  onRunCommand: (id: string) => void;
  onSelectBackground: (id: DemoBackgroundId) => void;
  onClose: () => void;
};

/**
 * Interactive cmux NEXT command palette (⌘⇧P / ⌘K) with native "Set Background" picker sub-view:
 * - Click outside the card OR press Escape anywhere to close (restoring any live preview)
 * - Hovering or arrowing through "Set Background" live-previews each wallpaper before confirming
 */
export function InteractiveCommandPalette({
  query,
  sel,
  subpage,
  activeBackground,
  locked = false,
  onChangeQuery,
  onChangeSel,
  onPreviewBackground,
  onBackToRoot,
  onRunCommand,
  onSelectBackground,
  onClose,
}: InteractiveProps) {
  const inputRef = useRef<HTMLInputElement>(null);
  const cardRef = useRef<HTMLDivElement>(null);
  const keyHandlerRef = useRef<(e: KeyboardEvent) => void>(() => {});
  const closeRef = useRef(onClose);
  const isBg = subpage === "background";
  const cmdRows = paletteRows(query);
  const bgRows = backgroundRows(query);
  const count = isBg ? bgRows.length : cmdRows.length;
  const activeIdx = count ? Math.min(sel, count - 1) : 0;

  useEffect(() => {
    if (!locked) inputRef.current?.focus({ preventScroll: true });
  }, [locked, subpage]);

  const moveSelection = (nextIdx: number) => {
    onChangeSel(nextIdx);
    if (isBg && bgRows[nextIdx]) {
      onPreviewBackground(bgRows[nextIdx].id);
    }
  };

  const executeActive = () => {
    if (isBg) {
      if (bgRows[activeIdx]) onSelectBackground(bgRows[activeIdx].id);
      return;
    }
    const target = cmdRows[activeIdx];
    if (!target) return;
    onRunCommand(target.id);
    if (target.id !== "setBackground") onClose();
  };

  useEffect(() => {
    closeRef.current = onClose;
    keyHandlerRef.current = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        onClose();
      } else if (e.key === "Backspace" && isBg && !query) {
        e.preventDefault();
        onBackToRoot();
      } else if (e.key === "ArrowDown" && count) {
        e.preventDefault();
        moveSelection((activeIdx + 1) % count);
      } else if (e.key === "ArrowUp" && count) {
        e.preventDefault();
        moveSelection((activeIdx - 1 + count) % count);
      } else if (e.key === "Enter" && count) {
        e.preventDefault();
        executeActive();
      }
    };
  });

  useEffect(() => {
    if (locked) return;
    const onWinKey = (e: KeyboardEvent) => keyHandlerRef.current(e);
    const onDocDown = (e: PointerEvent) => {
      const target = e.target as Node | null;
      if (cardRef.current && target && !cardRef.current.contains(target)) {
        closeRef.current();
      }
    };
    window.addEventListener("keydown", onWinKey);
    document.addEventListener("pointerdown", onDocDown);
    return () => {
      window.removeEventListener("keydown", onWinKey);
      document.removeEventListener("pointerdown", onDocDown);
    };
  }, [locked]);

  const sections = query.trim()
    ? [{ title: "Commands", rows: cmdRows }]
    : [
        { title: "Suggested", rows: cmdRows.filter((r) => r.section === "Suggested") },
        { title: "Actions", rows: cmdRows.filter((r) => r.section === "Actions") },
      ];

  let rowIdx = 0;

  return (
    <div
      className={`cm-palette-backdrop${isBg ? " is-bg-picker" : ""}`}
      role="dialog"
      aria-modal="true"
      aria-label={isBg ? "Set Background" : "Command palette"}
      onMouseDown={onClose}
    >
      <div
        ref={cardRef}
        className="cp open"
        onMouseDown={(e) => e.stopPropagation()}
        onClick={(e) => e.stopPropagation()}
      >
        <div className="cp-field">
          {isBg ? (
            <button type="button" className="cp-sub-pill" onClick={onBackToRoot}>
              <PhotoFrameIcon />
              <span>Set Background</span>
            </button>
          ) : (
            <Search className="cp-mag" size={24} strokeWidth={1.6} />
          )}
          <input
            ref={inputRef}
            type="text"
            value={query}
            onChange={(e) => {
              onChangeQuery(e.target.value);
              onChangeSel(0);
            }}
            placeholder={isBg ? "Choose Background…" : "Search for commands…"}
            className="cp-real-input"
            aria-label={isBg ? "Choose background" : "Search for commands"}
          />
          <button
            type="button"
            className="cp-esc-btn"
            onClick={onClose}
            aria-label="Close command palette"
          >
            esc
          </button>
        </div>

        {isBg ? (
          <BackgroundList
            rows={bgRows}
            query={query}
            activeIdx={activeIdx}
            activeBackground={activeBackground}
            onHoverRow={(i, id) => {
              onChangeSel(i);
              onPreviewBackground(id);
            }}
            onSelect={onSelectBackground}
          />
        ) : (
          <FadeList label="Commands" depKey={`cmd:${query}:${cmdRows.length}`}>
            {sections.map((section, si) => (
              <div key={section.title} className={`cp-section${si === 0 ? " first" : ""}`}>
                <div className="cp-header">{section.title}</div>
                {section.rows.map((row) => {
                  const idx = rowIdx++;
                  const Icon = row.icon;
                  const on = activeIdx === idx;
                  return (
                    <button
                      key={row.id}
                      type="button"
                      role="option"
                      aria-selected={on}
                      data-tour={`cp-row-${row.id}`}
                      className={`cp-row${on ? " on" : ""}`}
                      onMouseEnter={() => onChangeSel(idx)}
                      onClick={() => {
                        onRunCommand(row.id);
                        if (row.id !== "setBackground") onClose();
                      }}
                    >
                      <span className="cp-tile">
                        <Icon size={16} strokeWidth={1.6} />
                      </span>
                      <Title text={row.title} query={query} />
                      {row.keys ? (
                        <Keys keys={row.keys} />
                      ) : (
                        <span className="cp-kind">Command</span>
                      )}
                    </button>
                  );
                })}
              </div>
            ))}
            {cmdRows.length === 0 && <div className="cp-empty">No commands match “{query}”</div>}
          </FadeList>
        )}

        <div className="cp-foot">
          {isBg ? (
            <span className="cp-page">
              <PhotoFrameIcon />
              Set Background
            </span>
          ) : !query ? (
            <span className="cp-hints">
              {HINTS.map(([prefix, title]) => (
                <span key={prefix}>
                  <i>{prefix}</i>
                  {title}
                </span>
              ))}
            </span>
          ) : (
            <span className="cp-page">
              <span className="cp-page-ic">⌘</span>
              Commands
            </span>
          )}
          <span className="cp-pill">
            <button type="button" className="cp-button primary" onClick={executeActive}>
              {isBg ? "Choose" : "Run Command"} <Keys keys={["↩"]} />
            </button>
            <button type="button" className="cp-button" onClick={onClose}>
              Close <Keys keys={["esc"]} />
            </button>
          </span>
        </div>
      </div>
    </div>
  );
}

/** Floating macOS keycap HUD shown briefly at bottom-center when a shortcut fires. */
export function KeyHud({ keys }: { keys: string[] | null }) {
  if (!keys) return null;
  return (
    <div className="cm-key-hud" aria-hidden="true">
      {keys.map((k, i) => (
        <span key={`${k}-${i}`} className="cm-key-hud-cap">
          {k}
        </span>
      ))}
    </div>
  );
}
