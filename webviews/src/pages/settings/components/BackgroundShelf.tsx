// Appearance > Background's lead widget: a single-row 6-across featured shelf (`None`, `Desktop`,
// the person's recent wallpapers or curated presets, `Daily Shuffle`) paired with a pixel-locked Auto Down/Up
// fused popover (`0px-split-lock` layout). Opening `View more` or any custom source locks
// `Show less` and `[Upload | Link | Folder]` 0.0 px over the closed shelf footer and aligns
// flush with the card's left and right edges.
import { type ReactNode, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { Button } from "../../../ui/Button";
import { focusRoute } from "../../../ui/focusRoute";
import { Input } from "../../../ui/Input";
import { Select, type SelectOption } from "../../../ui/Select";
import { Tooltip } from "../../../ui/Tooltip";
import { useSettingsState, useStore } from "../context";
import { Icon } from "../icons";
import { rowsByKey } from "../schema";
import { t, text } from "../strings";
import {
  readRecentWallpapers,
  rememberPick,
  SHELF_SLOTS,
  shelfMiddle,
  writeRecentWallpapers,
} from "../recentWallpapers";
import { BackdropLink } from "./BackdropLink";

const BACKGROUND_KEY = "appearance.background";
const BACKGROUND_OPACITY_KEY = "appearance.backgroundOpacity";
const DEFAULT_WALLPAPER_OPACITY = 0.8;
const LAST_WALLPAPER_OPACITY_STORAGE_KEY = "cmux.settings.lastWallpaperOpacity";
const DESKTOP_ID = "desktop";
const DAILY_ID = "daily";

function readLastWallpaperOpacity(): number | null {
  try {
    const raw = window.localStorage.getItem(LAST_WALLPAPER_OPACITY_STORAGE_KEY);
    if (raw === null) return null;
    const parsed = Number(raw);
    return Number.isFinite(parsed) && parsed > 0 && parsed < 1 ? parsed : null;
  } catch {
    return null;
  }
}

function writeLastWallpaperOpacity(opacity: number): void {
  if (!Number.isFinite(opacity) || opacity <= 0 || opacity >= 1) return;
  try {
    window.localStorage.setItem(LAST_WALLPAPER_OPACITY_STORAGE_KEY, String(opacity));
  } catch {
    // Ignore storage failures in restricted contexts.
  }
}
const INITIAL_GALLERY_COUNT = 40;
const GALLERY_STEP = 50;
const MIN_DOWN_SPACE = 270;
const POPOVER_CHROME_HEIGHT = 126;
const EMPTY_BACKDROPS: readonly {
  id: string;
  title: string;
  attribution: string;
  collection?: string;
  collection_title?: string;
  video?: boolean;
  live?: boolean;
  downloaded?: boolean;
}[] = [];

type PopoverTab = "gallery" | "live" | "upload" | "link" | "folder";
type PopoverDirection = "down" | "up";

type BackdropChoice = {
  id: string;
  title: string;
  attribution: string;
  collection: string;
  collectionTitle: string;
  video?: boolean;
  live?: boolean;
  downloaded?: boolean;
  special?: "none" | "desktop" | "daily";
};

function isLiveBackdrop(item: { video?: boolean; live?: boolean; collection?: string }): boolean {
  return Boolean(
    item.video ||
    item.live ||
    item.collection === "shaders" ||
    item.collection === "live" ||
    item.collection?.startsWith("live-pack:"),
  );
}

/** A page string with React nodes in its `%@` places (a name drawn in <strong>): one whole translated
 * sentence, whatever order the language puts its parts in. */
function tParts(key: string, ...parts: ReactNode[]): ReactNode[] {
  const marks = parts.map((_, index) => `\uE000${index}\uE001`);
  return t(key, ...marks)
    .split(/(\uE000\d+\uE001)/)
    .filter((piece) => piece !== "")
    .map((piece) => {
      const mark = /^\uE000(\d+)\uE001$/.exec(piece);
      return mark ? parts[Number(mark[1])] : piece;
    });
}

function normalizeCollectionTitle(collection: string, title?: string): string {
  const trimmed = (title ?? "").trim();
  if (collection === "museumIcons" || trimmed.toLowerCase() === "museum icons") {
    return t("settingsPage.background.museumArt");
  }
  return trimmed || t("settingsPage.background.artworks");
}

function shortShelfTitle(item: BackdropChoice): string {
  if (item.special === "desktop" || item.id === DESKTOP_ID) return t("settingsPage.background.desktopShort");
  if (item.special === "daily" || item.id === DAILY_ID) return t("settingsPage.background.shuffleShort");
  return item.title.split(" — ")[0] || item.title;
}

function thumbSrc(id: string): string {
  return `backdrop/${encodeURIComponent(encodeURIComponent(id))}`;
}

function ChevronDown({ className }: { className?: string }) {
  return (
    <svg
      className={className}
      width="12"
      height="12"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.65"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="m4.2 6.2 3.8 3.8 3.8-3.8" />
    </svg>
  );
}

function ThumbMedia({
  item,
  hasHostBackdrops,
  compact = false,
}: {
  item: BackdropChoice;
  hasHostBackdrops: boolean;
  compact?: boolean;
}) {
  const [failed, setFailed] = useState<string | null>(null);
  const iconSize = compact ? 12 : 18;

  if (item.special === "none" || item.id === "none") {
    return (
      <span className="bg-shelf-special bg-shelf-none" aria-hidden="true">
        <svg
          width={iconSize}
          height={iconSize}
          viewBox="0 0 16 16"
          fill="none"
          stroke="currentColor"
          strokeWidth={compact ? "1.6" : "1.35"}
          strokeLinecap="round"
        >
          <circle cx="8" cy="8" r="5.5" />
          <path d="m4.1 11.9 7.8-7.8" />
        </svg>
      </span>
    );
  }

  if (item.special === "daily" || item.id === DAILY_ID) {
    return (
      <span className="bg-shelf-special bg-shelf-daily" aria-hidden="true">
        <svg
          width={iconSize}
          height={iconSize}
          viewBox="0 0 16 16"
          fill="none"
          stroke="currentColor"
          strokeWidth={compact ? "1.6" : "1.4"}
          strokeLinecap="round"
          strokeLinejoin="round"
        >
          <path d="M13.5 5H10.6a3.2 3.2 0 0 0-2.56 1.28L6.96 9.72A3.2 3.2 0 0 1 4.4 11H2.2" />
          <path d="M13.5 11H10.6a3.2 3.2 0 0 1-2.56-1.28L6.96 6.28A3.2 3.2 0 0 0 4.4 5H2.2" />
          <path d="m12 3.4 1.8 1.6-1.8 1.6M12 9.4l1.8 1.6-1.8 1.6" />
        </svg>
      </span>
    );
  }

  const showFallback = !hasHostBackdrops || failed === item.id || (item.downloaded === false && item.video);
  if (showFallback) {
    if (item.id === DESKTOP_ID) {
      return <span className="bg-shelf-special bg-shelf-desktop" aria-hidden="true" />;
    }
    return <span className="bg-shelf-special bg-shelf-fallback" aria-hidden="true" />;
  }

  return (
    <img className="bg-shelf-img" alt="" loading="lazy" src={thumbSrc(item.id)} onError={() => setFailed(item.id)} />
  );
}

/** Measure an element's unscaled vertical offset from an ancestor (immune to CSS transform). */
function offsetTopWithin(el: HTMLElement, ancestor: HTMLElement): number {
  let top = 0;
  let cur: HTMLElement | null = el;
  while (cur && cur !== ancestor) {
    top += cur.offsetTop;
    cur = cur.offsetParent as HTMLElement | null;
  }
  return top + ancestor.clientTop;
}

export function BackgroundShelf({ focus = null }: { focus?: string | null }) {
  const store = useStore();
  const state = useSettingsState();
  const [open, setOpen] = useState(false);
  const [tab, setTab] = useState<PopoverTab>("gallery");
  const [collection, setCollection] = useState("all");
  const [query, setQuery] = useState("");
  const [visibleCount, setVisibleCount] = useState(INITIAL_GALLERY_COUNT);
  const [busyAction, setBusyAction] = useState(false);
  const [direction, setDirection] = useState<PopoverDirection>("down");
  const [scrollMaxH, setScrollMaxH] = useState(248);
  const [popoverBox, setPopoverBox] = useState<{
    left: number;
    width: number;
    top?: number;
    bottom?: number;
  } | null>(null);

  const wrapRef = useRef<HTMLDivElement | null>(null);
  const viewMoreRef = useRef<HTMLButtonElement | null>(null);
  const showLessRef = useRef<HTMLButtonElement | null>(null);
  const popoverRef = useRef<HTMLElement | null>(null);
  const scrollRef = useRef<HTMLDivElement | null>(null);
  const sentinelRef = useRef<HTMLDivElement | null>(null);
  const searchInputRef = useRef<HTMLInputElement | null>(null);

  const hostBackdrops = state.host?.backdrops ?? EMPTY_BACKDROPS;
  const hasHostBackdrops = hostBackdrops.length > 0;
  const bgRow = state.rows.get(BACKGROUND_KEY);
  const current = ((bgRow?.value ?? bgRow?.default) as string | undefined) ?? "none";
  const opacityRow = state.rows.get(BACKGROUND_OPACITY_KEY);
  const rawOpacity = opacityRow?.value ?? state.host?.derived?.[BACKGROUND_OPACITY_KEY] ?? opacityRow?.default;
  const currentOpacity = typeof rawOpacity === "number" && Number.isFinite(rawOpacity) ? rawOpacity : 1;
  const lastWallpaperOpacityRef = useRef<number | null>(readLastWallpaperOpacity());
  const disabled = !state.connected || !state.readable;

  useEffect(() => {
    if (current !== "none" && currentOpacity > 0 && currentOpacity < 1) {
      lastWallpaperOpacityRef.current = currentOpacity;
      writeLastWallpaperOpacity(currentOpacity);
    }
  }, [current, currentOpacity]);

  // Build normalized catalog from real host backdrops, falling back to schema choices in bare mock mode.
  const catalog = useMemo<BackdropChoice[]>(() => {
    if (hasHostBackdrops) {
      return hostBackdrops.map((b) => ({
        id: b.id,
        title: b.title,
        attribution: b.attribution,
        collection: b.id === DESKTOP_ID ? "system" : b.collection || "art",
        collectionTitle:
          b.id === DESKTOP_ID ? "System" : normalizeCollectionTitle(b.collection || "art", b.collection_title),
        video: b.video,
        live: b.live,
        downloaded: b.downloaded,
        special: b.id === DESKTOP_ID ? "desktop" : undefined,
      }));
    }
    const schemaChoices = rowsByKey.get(BACKGROUND_KEY)?.choices ?? [];
    return schemaChoices
      .filter((c) => c.value !== "none" && c.value !== DAILY_ID && c.value !== "appearance" && c.value !== "schedule")
      .map((c) => ({
        id: c.value,
        title: text(c.title) || c.value,
        attribution: "",
        collection: c.value === DESKTOP_ID ? "system" : "art",
        collectionTitle: c.value === DESKTOP_ID ? "System" : "Artworks",
        special: c.value === DESKTOP_ID ? "desktop" : undefined,
      }));
  }, [hostBackdrops, hasHostBackdrops]);

  const byId = useMemo(() => new Map(catalog.map((item) => [item.id, item])), [catalog]);

  // The tile a shelf id draws. The host catalog lists the person's own pictures too, so an id not
  // in it (a deleted file) has no tile.
  const choiceFor = useCallback((id: string): BackdropChoice | null => byId.get(id) ?? null, [byId]);

  // The presets the middle tiles show before any pick, in a fixed order: the first downloaded live
  // wallpaper, then curated works, then the catalog.
  const presetIds = useMemo<string[]>(() => {
    const ids: string[] = [];
    const push = (item: BackdropChoice | undefined) => {
      if (!item || ids.length >= SHELF_SLOTS || ids.includes(item.id)) return;
      if (item.id === "none" || item.id === DESKTOP_ID || item.id === DAILY_ID) return;
      ids.push(item.id);
    };
    push(catalog.find((b) => b.video && b.downloaded !== false));
    const preferredIds = [
      "dahl-dresden-moonlight",
      "van-gogh-starry-night",
      "starryNight",
      "friedrich-wanderer",
      "velde-small-ship-storm",
      "aero-aurora",
    ];
    for (const pid of preferredIds) push(byId.get(pid));
    for (const item of catalog) {
      if (ids.length >= SHELF_SLOTS) break;
      if (item.downloaded !== false) push(item);
    }
    return ids;
  }, [byId, catalog]);

  // Recent picks replace the presets as the person picks wallpapers (recentWallpapers.ts). The
  // stored list keeps ids with no tile yet (the catalog loads after the first paint).
  const [storedRecents, setStoredRecents] = useState<readonly string[]>(readRecentWallpapers);
  const canShow = useCallback((id: string) => choiceFor(id) !== null, [choiceFor]);
  const recents = useMemo(
    () => rememberPick(storedRecents, presetIds, current, canShow),
    [canShow, current, presetIds, storedRecents],
  );
  useEffect(() => {
    if (recents === storedRecents) return;
    setStoredRecents(recents);
    writeRecentWallpapers(recents);
  }, [recents, storedRecents]);
  const shelfIds = useMemo(() => shelfMiddle(recents.filter(canShow), presetIds), [canShow, recents, presetIds]);

  // Featured 6-tile shelf: None, Desktop, recent picks or presets, Daily Art Shuffle.
  const featured = useMemo<BackdropChoice[]>(() => {
    const noneTile: BackdropChoice = {
      id: "none",
      title: t("settingsPage.background.none"),
      attribution: t("settingsPage.background.noneHelp"),
      collection: "system",
      collectionTitle: t("settingsPage.background.system"),
      special: "none",
    };
    const desktopTile: BackdropChoice = byId.get(DESKTOP_ID) ?? {
      id: DESKTOP_ID,
      title: t("settingsPage.background.desktop"),
      attribution: t("settingsPage.background.desktopHelp"),
      collection: "system",
      collectionTitle: t("settingsPage.background.system"),
      special: "desktop",
    };
    const dailyTile: BackdropChoice = {
      id: DAILY_ID,
      title: t("settingsPage.background.daily"),
      attribution: t("settingsPage.background.dailyHelp"),
      collection: "system",
      collectionTitle: t("settingsPage.background.system"),
      special: "daily",
    };

    return [noneTile, desktopTile, ...shelfIds.map(choiceFor).filter((item) => item !== null), dailyTile];
  }, [byId, choiceFor, shelfIds]);

  const galleryPool = useMemo(
    () => catalog.filter((item) => item.id !== DESKTOP_ID && !isLiveBackdrop(item)),
    [catalog],
  );
  const livePool = useMemo(() => catalog.filter((item) => isLiveBackdrop(item)), [catalog]);
  const browseTotal = galleryPool.length + livePool.length;

  const collections = useMemo(() => {
    const seen = new Map<string, string>();
    for (const item of galleryPool) {
      if (!seen.has(item.collection)) seen.set(item.collection, item.collectionTitle);
    }
    return [...seen.entries()].map(([id, title]) => ({ id, title }));
  }, [galleryPool]);

  const collectionOptions = useMemo<SelectOption[]>(
    () => [
      { value: "all", label: t("settingsPage.background.allCollections") },
      ...collections.map((c) => ({ value: c.id, label: c.title })),
    ],
    [collections],
  );

  const filteredItems = useMemo(() => {
    const q = query.trim().toLowerCase();
    const base = tab === "live" ? livePool : galleryPool;
    return base.filter((item) => {
      if (tab === "gallery" && collection !== "all" && item.collection !== collection) return false;
      if (q) {
        const hay = `${item.title} ${item.attribution} ${item.collectionTitle}`.toLowerCase();
        if (!hay.includes(q)) return false;
      }
      return true;
    });
  }, [tab, livePool, galleryPool, collection, query]);

  const shownItems = typeof IntersectionObserver === "undefined" ? filteredItems : filteredItems.slice(0, visibleCount);
  const remainingCount = Math.max(0, filteredItems.length - shownItems.length);

  // Lazy load more tiles as the user scrolls inside the bounded popover grid.
  useEffect(() => {
    if (!open || (tab !== "gallery" && tab !== "live") || remainingCount === 0) return;
    if (typeof IntersectionObserver === "undefined") return;
    const node = sentinelRef.current;
    const root = scrollRef.current;
    if (!node) return;
    const observer = new IntersectionObserver(
      (entries) => {
        if (entries.some((entry) => entry.isIntersecting)) {
          setVisibleCount((count) => Math.min(filteredItems.length, count + GALLERY_STEP));
        }
      },
      { root, rootMargin: "320px 0px" },
    );
    observer.observe(node);
    return () => observer.disconnect();
  }, [open, tab, remainingCount, visibleCount, filteredItems.length]);

  const activeLabel =
    current === "none"
      ? t("settingsPage.background.none")
      : current === DAILY_ID
        ? t("settingsPage.background.daily")
        : current === DESKTOP_ID
          ? t("settingsPage.background.desktop")
          : (byId.get(current)?.title ??
            current
              .replace(/^(system|file|folder):/, "")
              .split("/")
              .at(-1) ??
            current);

  const closePopover = useCallback((restoreFocus = false) => {
    setOpen(false);
    setVisibleCount(INITIAL_GALLERY_COUNT);
    if (restoreFocus) {
      requestAnimationFrame(() =>
        focusRoute(viewMoreRef.current, "person", "background popover closed", { preventScroll: true }),
      );
    }
  }, []);

  const openPopoverOn = useCallback((nextTab: PopoverTab) => {
    setTab(nextTab);
    setVisibleCount(INITIAL_GALLERY_COUNT);
    setOpen(true);
    requestAnimationFrame(() => {
      const target =
        nextTab === "gallery" || nextTab === "live"
          ? (searchInputRef.current ?? showLessRef.current)
          : showLessRef.current;
      focusRoute(target, "person", "background popover opened", { preventScroll: true });
    });
  }, []);

  const directionRef = useRef<PopoverDirection>(direction);
  directionRef.current = direction;

  // Measure card & viewport bounds to resolve Auto Down/Up direction and lock 0.0 px to the footer.
  const measureAndLock = useCallback((resolveDir: "initial" | "track" | false) => {
    const wrap = wrapRef.current;
    const trig = viewMoreRef.current;
    const pop = popoverRef.current;
    const less = showLessRef.current;
    if (!wrap || !trig || !pop || !less) return;

    const card = (wrap.closest(".rows") as HTMLElement | null) ?? wrap;
    const scroller = wrap.closest(".content") as HTMLElement | null;
    const trigRect = trig.getBoundingClientRect();
    const cardRect = card.getBoundingClientRect();
    const bounds = scroller ? scroller.getBoundingClientRect() : { top: 0, bottom: window.innerHeight || 900 };

    let nextDir = directionRef.current;
    if (resolveDir) {
      const spaceBelow = bounds.bottom - trigRect.top - 16;
      const spaceAbove = trigRect.bottom - bounds.top - 16;
      if (resolveDir === "initial") {
        nextDir = spaceBelow >= MIN_DOWN_SPACE || spaceBelow >= spaceAbove ? "down" : "up";
      } else if (directionRef.current === "up") {
        nextDir = spaceBelow >= MIN_DOWN_SPACE || spaceBelow > spaceAbove + 24 ? "down" : "up";
      } else {
        nextDir = spaceBelow < MIN_DOWN_SPACE - 24 && spaceAbove > spaceBelow + 24 ? "up" : "down";
      }
      if (nextDir !== directionRef.current) {
        directionRef.current = nextDir;
        setDirection(nextDir);
        return;
      }
    }

    const available = nextDir === "down" ? bounds.bottom - trigRect.top - 14 : trigRect.bottom - bounds.top - 14;
    const nextMaxH = Math.max(146, Math.min(252, Math.floor(available - POPOVER_CHROME_HEIGHT)));
    setScrollMaxH((prev) => (prev === nextMaxH ? prev : nextMaxH));

    // Apply exact card width before measuring offsetTop so wrapped content never skews Y lock.
    if (cardRect.width > 0) {
      pop.style.width = `${cardRect.width}px`;
    }
    const lessTop = offsetTopWithin(less, pop);
    const lessHeight = less.offsetHeight || trigRect.height;

    // Anchor Down mode by CSS top and Up mode by CSS bottom so the lip stays locked 0.0 px
    // over the closed footer even if the body above it changes height across tabs.
    const nextBox =
      nextDir === "down"
        ? {
            left: cardRect.left,
            width: cardRect.width,
            top: trigRect.top - lessTop,
            bottom: undefined,
          }
        : {
            left: cardRect.left,
            width: cardRect.width,
            top: undefined,
            bottom:
              (window.innerHeight || 900) - (trigRect.bottom + Math.max(0, pop.offsetHeight - (lessTop + lessHeight))),
          };

    setPopoverBox((prev) => {
      if (
        prev &&
        Math.abs(prev.left - nextBox.left) < 0.05 &&
        Math.abs(prev.width - nextBox.width) < 0.05 &&
        (prev.top === undefined) === (nextBox.top === undefined) &&
        (prev.bottom === undefined) === (nextBox.bottom === undefined) &&
        (prev.top === undefined || Math.abs(prev.top - (nextBox.top ?? 0)) < 0.05) &&
        (prev.bottom === undefined || Math.abs(prev.bottom - (nextBox.bottom ?? 0)) < 0.05)
      ) {
        return prev;
      }
      return nextBox;
    });
  }, []);

  // Resolve direction on open, and re-lock Y whenever content height or direction changes (vital in Up mode).
  useLayoutEffect(() => {
    if (!open) return;
    measureAndLock("initial");
  }, [open, measureAndLock]);

  useLayoutEffect(() => {
    if (!open) return;
    measureAndLock(false);
  }, [open, direction, tab, collection, query, scrollMaxH, measureAndLock]);

  // Keep the popover locked and dynamically flip down/up as scroll or resize changes available space.
  useEffect(() => {
    if (!open) return;
    const scroller = wrapRef.current?.closest(".content") as HTMLElement | null;
    const onTrack = () => measureAndLock("track");
    scroller?.addEventListener("scroll", onTrack, { passive: true });
    window.addEventListener("resize", onTrack, { passive: true });
    return () => {
      scroller?.removeEventListener("scroll", onTrack);
      window.removeEventListener("resize", onTrack);
    };
  }, [open, measureAndLock]);

  // Dismiss on Escape (unless a nested Select menu is open) and outside pointerdown.
  useEffect(() => {
    if (!open) return;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape") return;
      if (document.querySelector(".ui-popup[data-open]")) return;
      event.preventDefault();
      event.stopPropagation();
      closePopover(true);
    };
    const onPointerDown = (event: PointerEvent) => {
      const target = event.target as HTMLElement | null;
      if (!target) return;
      if (popoverRef.current?.contains(target)) return;
      if (target.closest(".ui-popup, .ui-positioner")) return;
      if (viewMoreRef.current?.contains(target)) return;
      closePopover(false);
    };
    document.addEventListener("keydown", onKeyDown, true);
    document.addEventListener("pointerdown", onPointerDown, true);
    return () => {
      document.removeEventListener("keydown", onKeyDown, true);
      document.removeEventListener("pointerdown", onPointerDown, true);
    };
  }, [open, closePopover]);

  const restoreOpacityIfOpaque = useCallback(async () => {
    const snap = store.getSnapshot();
    const bg =
      ((snap.rows.get(BACKGROUND_KEY)?.value ?? snap.rows.get(BACKGROUND_KEY)?.default) as string | undefined) ??
      "none";
    if (bg === "none") return;
    const opRow = snap.rows.get(BACKGROUND_OPACITY_KEY);
    const opRaw = opRow?.value ?? snap.host?.derived?.[BACKGROUND_OPACITY_KEY] ?? opRow?.default;
    const op = typeof opRaw === "number" && Number.isFinite(opRaw) ? opRaw : 1;
    if (op < 0.999) return;
    const target = lastWallpaperOpacityRef.current ?? readLastWallpaperOpacity() ?? DEFAULT_WALLPAPER_OPACITY;
    await store.set(BACKGROUND_OPACITY_KEY, target);
  }, [store]);

  const choose = async (item: BackdropChoice) => {
    if (disabled) return;
    if (item.downloaded === false) {
      await store.openWallpaperSettings();
      return;
    }
    const snap = store.getSnapshot();
    const bg =
      ((snap.rows.get(BACKGROUND_KEY)?.value ?? snap.rows.get(BACKGROUND_KEY)?.default) as string | undefined) ??
      current;
    const opRow = snap.rows.get(BACKGROUND_OPACITY_KEY);
    const opRaw = opRow?.value ?? snap.host?.derived?.[BACKGROUND_OPACITY_KEY] ?? opRow?.default;
    const op = typeof opRaw === "number" && Number.isFinite(opRaw) ? opRaw : currentOpacity;
    if (item.id === "none") {
      if (bg !== "none" && op > 0 && op < 1) {
        lastWallpaperOpacityRef.current = op;
        writeLastWallpaperOpacity(op);
      }
      if (bg !== "none") await store.set(BACKGROUND_KEY, "none");
      if (op < 0.999) await store.set(BACKGROUND_OPACITY_KEY, 1);
      return;
    }
    const wasOpaque = op >= 0.999;
    await store.set(BACKGROUND_KEY, item.id);
    if (wasOpaque) {
      const target = lastWallpaperOpacityRef.current ?? readLastWallpaperOpacity() ?? DEFAULT_WALLPAPER_OPACITY;
      await store.set(BACKGROUND_OPACITY_KEY, target);
    } else {
      await restoreOpacityIfOpaque();
    }
  };

  const runAction = async (fn: () => Promise<unknown>) => {
    setBusyAction(true);
    try {
      await fn();
      await restoreOpacityIfOpaque();
    } finally {
      setBusyAction(false);
    }
  };

  const renderShelfTile = (item: BackdropChoice) => {
    const selected = current === item.id;
    const pending = item.downloaded === false;
    const tip = item.attribution && item.attribution !== item.title ? `${item.title}\n${item.attribution}` : item.title;
    return (
      <Tooltip key={item.id} /* tooltip-allow: full title and attribution for compact tile */ label={tip}>
        <Button
          bare
          type="button"
          className={pending ? "bg-shelf-tile bg-shelf-pending" : "bg-shelf-tile"}
          aria-pressed={selected}
          disabled={disabled}
          onClick={() => void choose(item)}
        >
          <span className="bg-shelf-frame">
            <ThumbMedia item={item} hasHostBackdrops={hasHostBackdrops} />
            {isLiveBackdrop(item) && <span className="bg-shelf-tag">{t("settingsPage.background.live")}</span>}
            {pending && (
              <span className="bg-shelf-pending-icon" aria-hidden="true">
                <Icon name="icloud.and.arrow.down" className="backdrop-download" />
              </span>
            )}
            <span className="bg-shelf-check" aria-hidden="true">
              <svg
                width="12"
                height="12"
                viewBox="0 0 16 16"
                fill="none"
                stroke="currentColor"
                strokeWidth="2.4"
                strokeLinecap="round"
                strokeLinejoin="round"
              >
                <path d="M3.2 8.4 6.6 11.8 13 4.8" />
              </svg>
            </span>
          </span>
          <span className="bg-shelf-name">{shortShelfTitle(item)}</span>
        </Button>
      </Tooltip>
    );
  };

  const renderPopoverTile = (item: BackdropChoice) => {
    const selected = current === item.id;
    const pending = item.downloaded === false;
    const tip = item.attribution && item.attribution !== item.title ? `${item.title}\n${item.attribution}` : item.title;
    return (
      <Tooltip key={item.id} /* tooltip-allow: full title and attribution for compact tile */ label={tip}>
        <Button
          bare
          type="button"
          className={pending ? "bg-pop-tile bg-shelf-pending" : "bg-pop-tile"}
          aria-pressed={selected}
          disabled={disabled}
          onClick={() => void choose(item)}
        >
          <span className="bg-pop-thumb">
            <ThumbMedia item={item} hasHostBackdrops={hasHostBackdrops} />
            {isLiveBackdrop(item) && (
              <span className="bg-shelf-tag bg-pop-tag">{t("settingsPage.background.live")}</span>
            )}
            {pending && (
              <span className="bg-shelf-pending-icon" aria-hidden="true">
                <Icon name="icloud.and.arrow.down" className="backdrop-download" />
              </span>
            )}
          </span>
          <span className="bg-pop-cap">{item.title}</span>
        </Button>
      </Tooltip>
    );
  };

  const renderCustomSeg = (isOpenState: boolean) => (
    <div
      className="bg-seg-ctrl"
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
      role="group"
      aria-label={t("settingsPage.background.customSources")}
      data-bg-custom-seg={isOpenState ? "open" : "closed"}
    >
      {(
        [
          ["upload", t("settingsPage.background.upload")],
          ["link", t("settingsPage.background.link")],
          ["folder", t("settingsWindow.wallpaperSwitch.folder")],
        ] as const
      ).map(([targetTab, label]) => {
        const active = isOpenState && tab === targetTab;
        return (
          <Button
            bare
            key={targetTab}
            type="button"
            className={active ? "bg-seg-ctrl-btn is-active" : "bg-seg-ctrl-btn"}
            aria-pressed={isOpenState ? active : undefined}
            disabled={disabled}
            data-bg-source-tab={targetTab}
            onClick={() => {
              if (isOpenState) {
                setTab(targetTab);
                setVisibleCount(INITIAL_GALLERY_COUNT);
              } else {
                openPopoverOn(targetTab);
              }
            }}
          >
            {label}
          </Button>
        );
      })}
    </div>
  );

  const lipNode = (
    <div className={direction === "down" ? "bg-pop-lip is-top" : "bg-pop-lip is-bottom"}>
      <div className="bg-pop-lip-left">
        <Button
          bare
          ref={showLessRef}
          type="button"
          className="bg-more-btn is-open"
          data-bg-shelf-close=""
          onClick={() => closePopover(true)}
        >
          <span>{t("settingsPage.background.showLess")}</span>
          <ChevronDown className="bg-shelf-chevron" />
        </Button>

        {/* oxlint-disable-next-line jsx-a11y/prefer-tag-over-role */}
        <div className="bg-seg-ctrl" role="group" aria-label={t("settingsPage.background.librarySections")}>
          <Button
            bare
            type="button"
            aria-pressed={tab === "gallery"}
            className={tab === "gallery" ? "bg-seg-ctrl-btn is-active" : "bg-seg-ctrl-btn"}
            data-bg-pop-tab="gallery"
            onClick={() => {
              setTab("gallery");
              setVisibleCount(INITIAL_GALLERY_COUNT);
            }}
          >
            {galleryPool.length > 0
              ? t("settingsPage.background.galleryCount", galleryPool.length)
              : t("settingsPage.background.gallery")}
          </Button>
          <Button
            bare
            type="button"
            aria-pressed={tab === "live"}
            className={tab === "live" ? "bg-seg-ctrl-btn is-active" : "bg-seg-ctrl-btn"}
            data-bg-pop-tab="live"
            onClick={() => {
              setTab("live");
              setVisibleCount(INITIAL_GALLERY_COUNT);
            }}
          >
            {livePool.length > 0
              ? t("settingsPage.background.liveCount", livePool.length)
              : t("settingsPage.background.live")}
          </Button>
        </div>
      </div>

      {renderCustomSeg(true)}
    </div>
  );

  const statusNode = (
    <div className={direction === "down" ? "bg-pop-status is-bottom" : "bg-pop-status is-top"}>
      <span className="bg-pop-status-active">
        {tParts("settingsPage.background.active", <strong key="active">{activeLabel}</strong>)}
      </span>
      {direction === "up" && (
        <div
          className="bg-pop-quick-swatches"
          // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
          role="group"
          aria-label={t("settingsPage.background.quickPresets")}
          data-bg-quick-swatches=""
        >
          {featured.map((item) => {
            const selected = current === item.id;
            return (
              <Tooltip key={item.id} /* tooltip-allow: swatch has no visible text label */ label={item.title}>
                <Button
                  bare
                  type="button"
                  className="bg-pop-swatch"
                  aria-label={item.title}
                  aria-pressed={selected}
                  disabled={disabled}
                  onClick={() => void choose(item)}
                >
                  <ThumbMedia item={item} hasHostBackdrops={hasHostBackdrops} compact />
                </Button>
              </Tooltip>
            );
          })}
        </div>
      )}
    </div>
  );

  const isCustomFile = current.startsWith("file:");
  const isCustomFolder = current.startsWith("folder:");

  const bodyNode =
    tab === "upload" ? (
      <div className="bg-pop-custom-pane" data-bg-pane="upload">
        <Button
          bare
          type="button"
          className="bg-pop-drop-box"
          disabled={disabled || busyAction}
          onClick={() => void runAction(() => store.chooseBackdropImage())}
        >
          <svg
            width="16"
            height="16"
            viewBox="0 0 16 16"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.4"
            strokeLinecap="round"
            strokeLinejoin="round"
            aria-hidden="true"
          >
            <path d="M8 10V3M5 5.5 8 2.5l3 3" />
            <path d="M3 11.5v1.5a1 1 0 0 0 1 1h8a1 1 0 0 0 1-1v-1.5" />
          </svg>
          <span>
            {isCustomFile ? (
              <>{tParts("settingsPage.background.activeChooseAnother", <strong key="active">{activeLabel}</strong>)}</>
            ) : (
              <>
                <strong>{t("settingsPage.background.chooseImage")}</strong> (PNG, JPG, HEIC, AVIF)
              </>
            )}
          </span>
        </Button>
      </div>
    ) : tab === "link" ? (
      <div className="bg-pop-custom-pane" data-bg-pane="link">
        <div className="bg-pop-custom-desc">{t("settingsPage.background.pasteUrl")}</div>
        <BackdropLink onAdded={() => void restoreOpacityIfOpaque()} onClose={() => closePopover(true)} />
      </div>
    ) : tab === "folder" ? (
      <div className="bg-pop-custom-pane" data-bg-pane="folder">
        <div className="bg-pop-custom-desc">
          {isCustomFolder ? (
            <>{tParts("settingsPage.background.shufflingFrom", <strong key="folder">{activeLabel}</strong>)}</>
          ) : (
            t("settingsPage.background.folderHelp")
          )}
        </div>
        <div className="bg-pop-folder-actions">
          <Button
            type="button"
            variant="subtle"
            size="sm"
            disabled={disabled || busyAction}
            onClick={() => void runAction(() => store.chooseBackdropFolder())}
          >
            {isCustomFolder ? t("settingsPage.background.changeFolder") : t("settingsPage.background.chooseFolder")}
          </Button>
        </div>
      </div>
    ) : (
      <>
        <div className="bg-pop-search-row">
          <label className="search bg-pop-search">
            <Icon name="search" />
            <Input
              ref={searchInputRef}
              size="lg"
              type="text"
              className="field search-input bg-pop-search-input"
              value={query}
              placeholder={
                tab === "live"
                  ? t("settingsPage.background.searchLive")
                  : galleryPool.length > 0
                    ? t("settingsPage.background.searchArtworksCount", galleryPool.length)
                    : t("settingsPage.background.searchArtworks")
              }
              aria-label={t("settingsPage.background.searchLabel")}
              spellCheck={false}
              onChange={(event) => {
                setQuery(event.currentTarget.value);
                setVisibleCount(INITIAL_GALLERY_COUNT);
              }}
            />
            {query && (
              <Button
                bare
                type="button"
                className="bg-pop-search-clear"
                aria-label={t("settingsPage.background.clearSearch")}
                onClick={() => {
                  setQuery("");
                  setVisibleCount(INITIAL_GALLERY_COUNT);
                  focusRoute(searchInputRef.current, "person", "background search cleared");
                }}
              >
                ×
              </Button>
            )}
          </label>

          {tab === "gallery" && collections.length > 1 && (
            <Select
              value={collection}
              options={collectionOptions}
              onChange={(next) => {
                setCollection(next);
                setVisibleCount(INITIAL_GALLERY_COUNT);
              }}
              label={t("settingsPage.background.collection")}
              closeOnPick
              itemAligned
              align="end"
              className="bg-pop-col-select"
              buttonClassName="bg-pop-col-trigger"
            />
          )}
        </div>

        <div ref={scrollRef} className="bg-pop-scroll" style={{ height: scrollMaxH }}>
          {shownItems.length > 0 ? (
            <div className="bg-pop-grid">{shownItems.map(renderPopoverTile)}</div>
          ) : (
            <div className="bg-shelf-empty">
              {query.trim()
                ? t("settingsPage.background.noMatch", query.trim())
                : tab === "live"
                  ? t("settingsPage.background.noLive")
                  : t("settingsPage.background.noArtworks")}
            </div>
          )}
          {remainingCount > 0 && <div ref={sentinelRef} className="bg-shelf-sentinel" aria-hidden="true" />}
        </div>
      </>
    );

  return (
    <div
      ref={wrapRef}
      className="bg-shelf-wrap"
      data-card="backgroundShelf"
      data-row-key={BACKGROUND_KEY}
      data-focused={focus === BACKGROUND_KEY ? "" : undefined}
    >
      <div className="bg-shelf-head">
        <div className="row-label">
          <div className="row-title">{t("settingsPage.background.title")}</div>
          <div className="row-help">{t("settingsPage.background.help")}</div>
        </div>
        <span className="bg-shelf-active-note">{activeLabel}</span>
      </div>

      {/* oxlint-disable-next-line jsx-a11y/prefer-tag-over-role */}
      <div className="bg-shelf-grid" role="group" aria-label={t("settingsPage.background.featured")}>
        {featured.map(renderShelfTile)}
      </div>

      <div
        className={open ? "bg-shelf-footer is-hidden" : "bg-shelf-footer"}
        aria-hidden={open || undefined}
        inert={open || undefined}
      >
        <Button
          bare
          ref={viewMoreRef}
          type="button"
          className="bg-more-btn"
          aria-expanded={open}
          data-bg-shelf-toggle=""
          onClick={() => (open ? closePopover(false) : openPopoverOn("gallery"))}
        >
          <span>
            {browseTotal > 0
              ? t("settingsPage.background.showMoreCount", browseTotal)
              : t("settingsPage.background.showMore")}
          </span>
          <ChevronDown className="bg-shelf-chevron" />
        </Button>

        {renderCustomSeg(false)}
      </div>

      {open &&
        typeof document !== "undefined" &&
        createPortal(
          <section
            ref={popoverRef}
            className="bg-popover ui-glass ui-glass-transient"
            aria-label={t("settingsPage.background.library")}
            data-bg-shelf-drawer=""
            data-direction={direction}
            style={
              popoverBox
                ? {
                    left: popoverBox.left,
                    width: popoverBox.width,
                    ...(popoverBox.top !== undefined ? { top: popoverBox.top } : {}),
                    ...(popoverBox.bottom !== undefined ? { bottom: popoverBox.bottom } : {}),
                  }
                : undefined
            }
          >
            {direction === "down" ? (
              <>
                {lipNode}
                {bodyNode}
                {statusNode}
              </>
            ) : (
              <>
                {statusNode}
                {bodyNode}
                {lipNode}
              </>
            )}
          </section>,
          document.body,
        )}
    </div>
  );
}
