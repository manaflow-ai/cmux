import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { Button } from "../../../ui/Button";
import type { Strings } from "../../shared/i18n";
import type { ImmersivePayload, SplashSidebarMetrics } from "./ImmersiveOnboarding";
import { tr } from "./immStrings";
import cmuxDarkIconImg from "./assets/cmux-dark-icon.png";
import { Tooltip } from "../../../ui/Tooltip";

const DEFAULT_SIDEBAR_METRICS: SplashSidebarMetrics = {
  dividerX: 240,
  sidebarWidth: 240,
  toggleCenterX: 98,
  toggleCenterY: 20.5,
  toggleSvgSize: 18,
  backCenterX: 129,
  backCenterY: 20.5,
  forwardCenterX: 158,
  forwardCenterY: 20.5,
  arrowSvgSize: 16,
  plusCenterX: 218,
  plusCenterY: 20.5,
  plusSvgSize: 18,
  searchCenterX: 218,
  searchCenterBottomY: 20,
  searchSvgSize: 17,
  avatarCenterX: 24,
  avatarCenterBottomY: 20,
  avatarDiameter: 18,
  avatarInitial: "",
  chiefRowTopY: 44,
  chiefRowHeight: 30,
  homeIconCenterX: 24,
  homeIconCenterY: 59,
  homeIconSvgSize: 15,
  chiefTextX: 46,
  webappRowTopY: 77,
  rowHeight: 30,
  rowGap: 2,
  rowFillLeftX: 8,
  rowFillWidth: 224,
  rowCornerRadius: 8,
  workspaceTextX: 16,
  titleFontSize: 14,
  titleFontFamily: null,
};

function initialsFromMemberName(name: string | undefined): string {
  const cleaned = (name ?? "").trim();
  if (!cleaned) return "C";
  const parts = cleaned.split(/\s+/).filter(Boolean);
  if (parts.length === 1) return parts[0].slice(0, 1).toUpperCase();
  return `${parts[0][0] ?? ""}${parts[parts.length - 1][0] ?? ""}`.toUpperCase();
}

export const CMUX_DARK_ICON_DATA_URI = cmuxDarkIconImg;

const CMD_TEXT = "cmux welcome";

// Exact true-color ANSI gradient & copy from `CLI/cmux.swift printWelcome` and `cmux-motd`
const WELCOME_CHEVRON: Array<{ text: string; rgb: [number, number, number] }> = [
  { text: "  ::", rgb: [0, 212, 255] },
  { text: "    ::::", rgb: [24, 181, 250] },
  { text: "      ::::::", rgb: [48, 150, 245] },
  { text: "        ::::::", rgb: [72, 119, 241] },
  { text: "      ::::::", rgb: [96, 88, 239] },
  { text: "    ::::", rgb: [110, 73, 238] },
  { text: "  ::", rgb: [124, 58, 237] },
];

const WELCOME_WORDMARK: Array<{ ch: string; rgb: [number, number, number] }> = [
  { ch: "c", rgb: [0, 212, 255] },
  { ch: "m", rgb: [24, 181, 250] },
  { ch: "u", rgb: [48, 150, 245] },
  { ch: "x", rgb: [124, 58, 237] },
];

const WELCOME_SUBS: Array<{ row: number; text: string; rgb: [number, number, number] }> = [
  { row: 3, text: "the open source terminal", rgb: [130, 130, 140] },
  { row: 4, text: "built for coding agents", rgb: [130, 130, 140] },
];

const WELCOME_SHORTCUTS = [
  { key: "⌘N", label: "New Workspace" },
  { key: "⌘T", label: "New Surface" },
  { key: "⌘P", label: "Go to Workspace..." },
  { key: "⌘B", label: "Toggle Left Sidebar" },
  { key: "⌥⌘B", label: "Toggle Right Sidebar" },
  { key: "⌘D", label: "Split Right" },
  { key: "⇧⌘D", label: "Split Down" },
  { key: "⇧⌘P", label: "Command Palette..." },
];

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a |= 0;
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function clamp01(v: number): number {
  return Math.max(0, Math.min(1, v));
}

function easeOutCubic(u: number): number {
  const c = clamp01(u);
  return 1 - Math.pow(1 - c, 3);
}

function easeOutQuad(u: number): number {
  const c = clamp01(u);
  return 1 - (1 - c) * (1 - c);
}

interface GlyphParticle {
  ch: string;
  x0: number;
  y0: number;
  x: number;
  y: number;
  rgb: [number, number, number];
  kind: "prompt" | "chevron" | "wordmark" | "sub" | "shortcut";
  rowIdx: number;
  fontWeight: number;
  size: number;
  font: string;
  delay: number;
  vx0: number;
  vy0: number;
  vx: number;
  vy: number;
  rot: number;
  rotV0: number;
  rotV: number;
  role: "drop" | "pressure-chev";
  targetX: number;
  targetY: number;
  alpha: number;
  scale: number;
  bounced: boolean;
  printRow: number;
  typeCharIndex?: number;
}

interface SplashLayout {
  vw: number;
  vh: number;
  introBox: { x: number; y: number; width: number; height: number };
  window: { x: number; y: number; width: number; height: number };
  showcase: { x: number; y: number; width: number; height: number };
  sidebarWidth: number;
  tabbarHeight: number;
  logoX: number;
  logoTop: number;
  targetIconX: number;
  targetIconY: number;
  ctaTop: number;
}

function computeSplashLayout(
  vw: number,
  vh: number,
  safe: ImmersivePayload["safeInsets"],
  showcaseRect: ImmersivePayload["showcaseRect"],
  splashWindowRect: ImmersivePayload["splashWindowRect"],
  splashSidebarWidth: number | undefined,
  splashTabBarHeight: number | undefined,
): SplashLayout {
  const fallbackTop = Math.round(Math.min(144, Math.max(108, (vh - safe.top) * 0.125)));
  const fallbackBot = Math.round(Math.min(126, Math.max(98, (vh - safe.top) * 0.11)));
  const fallbackRawH = Math.max(440, vh - safe.top - fallbackTop - fallbackBot - 24);
  const fallbackSide = Math.max(24, Math.min(140, Math.round(vw * 0.06)));
  const fallbackMaxW = Math.max(920, vw - fallbackSide * 2);
  const fallbackW = Math.round(
    Math.min(2480, Math.min(fallbackMaxW, Math.max(Math.min(fallbackMaxW, 1280), Math.round(fallbackRawH * 2.02)))),
  );
  const fallbackH = Math.round(Math.min(fallbackRawH, Math.max(440, fallbackW / 1.48)));

  const showcase =
    showcaseRect && showcaseRect.width > 300 && showcaseRect.height > 200
      ? {
          x: showcaseRect.x,
          y: showcaseRect.y,
          width: showcaseRect.width,
          height: showcaseRect.height,
        }
      : {
          x: Math.round((vw - fallbackW) / 2),
          y: Math.round(safe.top + fallbackTop + 12 + (fallbackRawH - fallbackH) * 0.5),
          width: fallbackW,
          height: fallbackH,
        };

  const hasRealSplashRect = splashWindowRect && splashWindowRect.width > 300 && splashWindowRect.height > 200;
  let win: { x: number; y: number; width: number; height: number };

  if (hasRealSplashRect) {
    win = {
      x: splashWindowRect.x,
      y: splashWindowRect.y,
      width: splashWindowRect.width,
      height: splashWindowRect.height,
    };
  } else {
    const visH = Math.max(480, vh - safe.top - safe.bottom);
    const aspect = showcase.width / Math.max(1, showcase.height);
    const headerReserve = 178;
    const footerReserve = 112;
    const maxW = Math.min(1680, Math.max(760, showcase.width * 0.72));
    const maxH = Math.min(920, Math.max(380, Math.min(showcase.height * 0.74, visH - headerReserve - footerReserve)));
    const width = Math.round(Math.min(maxW, maxH * aspect));
    const height = Math.round(width / aspect);
    const minTop = safe.top + headerReserve;
    const maxTop = Math.max(minTop, vh - safe.bottom - height - footerReserve);
    const idealTop = Math.round(minTop + (maxTop - minTop) * 0.5);
    const top = Math.round(Math.max(minTop, Math.min(maxTop, idealTop)));
    win = { x: Math.round((vw - width) / 2), y: top, width, height };
  }

  // Exact compact cmux terminal window scaling proportionally on large displays
  // (matches `SplashStageGeometry.terminalRectAppKit` in Swift to 0.0 px; zero PNG images).
  const introW = Math.round(Math.min(780, Math.max(500, win.width * 0.64)));
  const introH = Math.round(Math.min(478, Math.max(326, Math.min(win.height * 0.74, introW * 0.613))));
  const introBox = {
    x: Math.round(win.x + (win.width - introW) / 2),
    y: Math.round(win.y + (win.height - introH) / 2),
    width: introW,
    height: introH,
  };

  const sidebarWidth = splashSidebarWidth && splashSidebarWidth > 40 ? splashSidebarWidth : 240;
  const tabbarHeight = splashTabBarHeight && splashTabBarHeight >= 22 ? splashTabBarHeight : 36;

  const logoX = vw / 2;
  const targetIconX = logoX;
  const targetIconY = win.y - 124;
  const logoTop = targetIconY + 40;
  const ctaTop = Math.min(vh - safe.bottom - 76, win.y + win.height + 28);

  return {
    vw,
    vh,
    introBox,
    window: win,
    showcase,
    sidebarWidth,
    tabbarHeight,
    logoX,
    logoTop,
    targetIconX,
    targetIconY,
    ctaTop,
  };
}

// Splash timeline (ms): Clean terminal shell -> Prompt wakes with angelic breath & cursor blinks ->
// Frame-locked typing (`~ % cmux welcome`) -> Return & shimmer print -> Clean read beat ->
// Domino text break (952ms WAV) -> Sidebar -> Logo slice -> Real live 3-pane `cmux` NSWindow.
const CURSOR_BLINK_TIMES_MS = [20, 420] as const;
const TYPE_START_AT = 760; // 0..300ms: v88 Cmaj9 glass chord bloom; 300..760ms: crisp cursor flicker before typing
const TYPE_KEY_OFFSETS_MS = [0, 95, 185, 290, 410, 585, 675, 760, 850, 935, 1025, 1110];
const RETURN_AT = TYPE_START_AT + 1190; // 2290 (80ms crisp breath after final `e`)
const PRINT_START_AT = RETURN_AT + 90; // 2380 (cursor drops to col 0 for 90ms before banner draws)
const BREAK_STARTED_AT = PRINT_START_AT + 900; // 3280 (clean breathable read beat on drawn welcome banner)
const BEZEL_HIT_AT = BREAK_STARTED_AT + 250; // 3730 (exact +250ms impact peak of `text-break.wav`)
const CHEV_LIFT_AT = BREAK_STARTED_AT + 640; // 4120
const VESSEL_IN_AT = BREAK_STARTED_AT + 740; // 4220
const SIDEBAR_OPEN_AT = BREAK_STARTED_AT + 800; // 4280 (as `text-break.wav` dominoes settle cleanly)
const SIDEBAR_OPEN_DUR = 380; // 4280 -> 4660
const ARRIVE_AT = BREAK_STARTED_AT + 1140; // 4620 (logo `::` lands in 54x54 vessel)
const SLICE_START_AT = ARRIVE_AT + 30; // 4650 (cleanly after 952ms `text-break.wav` finishes)
const SLICE_DUR = 360;
const SLICE_END_AT = SLICE_START_AT + SLICE_DUR; // 5010
const GUI_AT = ARRIVE_AT + 90; // 4710
const EXPAND_HERO_AT = SIDEBAR_OPEN_AT + 420; // 4700 (terminal+sidebar grows to exact `splashRect`)
const EXPAND_HERO_DUR = 420; // 4700 -> 5120
// Reveal real window ONLY AFTER `expandU === 1.0` so outer frame and sidebar are 100% settled at 0.0 px.
const WINDOW_ARRIVE_AT = EXPAND_HERO_AT + EXPAND_HERO_DUR; // 5120
const WINDOW_ARRIVE_DUR = 0; // instant behind opaque CSS shell, then shell crossfades 1->0 over 280ms
const CROSSFADE_START_AT = WINDOW_ARRIVE_AT + 20; // 5140
const CROSSFADE_DUR = 280; // 5140 -> 5420
const CTA_AT = CROSSFADE_START_AT + CROSSFADE_DUR + 30; // 5450
const SPLASH_IDLE_AT = CTA_AT + 320; // 5770
const GET_STARTED_AT = SPLASH_IDLE_AT + 40; // 5810
const SHOWCASE_EXPAND_AT = GET_STARTED_AT + 40; // 5850
const SHOWCASE_EXPAND_DUR = 440; // 5850 -> 6290
const BLANK_AT = SHOWCASE_EXPAND_AT + SHOWCASE_EXPAND_DUR; // 6290
const PROMPT_AT = BLANK_AT + 160; // 6450
const WORK_AT = PROMPT_AT + 520; // 6970
const READ_AT = WORK_AT + 500; // 7470
const SCRUB_END_AT = READ_AT + 440; // 7910

const PHYSICS_STEP_MS = 1000 / 120;

const SCRUB_MARKERS: Array<{ label: string; t: number }> = [
  { label: "Type", t: TYPE_START_AT },
  { label: "Break", t: BREAK_STARTED_AT },
  { label: "Side", t: SIDEBAR_OPEN_AT },
  { label: "App", t: CROSSFADE_START_AT },
  { label: "1.0x", t: BLANK_AT },
  { label: "End", t: SCRUB_END_AT },
];

const PLAYBACK_SPEEDS = [0.1, 0.25, 0.5, 1] as const;

function typedCharCountAt(t: number): number {
  let count = 0;
  for (let i = 0; i < TYPE_KEY_OFFSETS_MS.length; i++) {
    if (t >= TYPE_START_AT + TYPE_KEY_OFFSETS_MS[i]) count = i + 1;
  }
  return count;
}

function sliceStateAt(t: number): { active: boolean; done: boolean; xTopPct: number; xBotPct: number } {
  if (t < SLICE_START_AT) return { active: false, done: false, xTopPct: -24, xBotPct: -48 };
  if (t >= SLICE_END_AT) return { active: false, done: true, xTopPct: 124, xBotPct: 100 };
  const u = (t - SLICE_START_AT) / SLICE_DUR;
  const s = 1 - Math.pow(1 - u, 3);
  const skew = 24;
  const xTopPct = -skew + s * (100 + skew * 2);
  const xBotPct = xTopPct - skew;
  return { active: true, done: false, xTopPct, xBotPct };
}

export function SplashBezelBounceStage({
  state,
  send,
  strings,
  dots,
  onScrubTopChromeHiddenChange,
  onSplashIdleChange,
}: {
  state: ImmersivePayload;
  send: (action: string, extra?: Record<string, unknown>) => void;
  strings?: Strings;
  dots: ReactNode;
  onScrubTopChromeHiddenChange?: (hidden: boolean) => void;
  onSplashIdleChange?: (idle: boolean) => void;
}) {
  const [viewport, setViewport] = useState(() => ({
    w: typeof window !== "undefined" ? window.innerWidth : 1440,
    h: typeof window !== "undefined" ? window.innerHeight : 900,
  }));
  const [localReplay, setLocalReplay] = useState(0);

  const [scrubberOpen, setScrubberOpen] = useState(true);
  const [scrubberPlaying, setScrubberPlaying] = useState(true);
  const [scrubberSpeed, setScrubberSpeed] = useState<number>(1);

  const playingRef = useRef(scrubberPlaying);
  playingRef.current = scrubberPlaying;
  const speedRef = useRef(scrubberSpeed);
  speedRef.current = scrubberSpeed;
  const playTargetRef = useRef<number>(SPLASH_IDLE_AT);
  const scrubbingRef = useRef(false);
  const simTRef = useRef(0);
  const seekFnRef = useRef<((targetMs: number, fromUserScrub?: boolean) => void) | null>(null);
  const startLoopRef = useRef<(() => void) | null>(null);
  const scrubberRangeRef = useRef<HTMLInputElement | null>(null);
  const scrubberTimeRef = useRef<HTMLSpanElement | null>(null);
  const syncScrubberDisplay = useCallback((ms: number) => {
    const rounded = Math.round(ms);
    if (scrubberRangeRef.current) scrubberRangeRef.current.value = String(rounded);
    if (scrubberTimeRef.current) scrubberTimeRef.current.textContent = `${String(rounded).padStart(4, "0")}ms`;
  }, []);

  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const introTermRef = useRef<HTMLDivElement | null>(null);
  const introTermBarRef = useRef<HTMLDivElement | null>(null);
  const introDotsRef = useRef<HTMLDivElement | null>(null);
  const introSidebarRef = useRef<HTMLDivElement | null>(null);
  const introSidebarInnerRef = useRef<HTMLDivElement | null>(null);
  const introTabGroupRef = useRef<HTMLDivElement | null>(null);
  const windowRimRef = useRef<HTMLDivElement | null>(null);
  const heroFrameRef = useRef<HTMLDivElement | null>(null);
  const iconVesselRef = useRef<HTMLDivElement | null>(null);
  const iconImgRef = useRef<HTMLImageElement | null>(null);
  const logoRef = useRef<HTMLDivElement | null>(null);
  const wordmarkRef = useRef<HTMLHeadingElement | null>(null);
  const taglineRef = useRef<HTMLParagraphElement | null>(null);
  const onScrubChromeRef = useRef(onScrubTopChromeHiddenChange);
  onScrubChromeRef.current = onScrubTopChromeHiddenChange;
  const onSplashIdleRef = useRef(onSplashIdleChange);
  onSplashIdleRef.current = onSplashIdleChange;
  const ctaDockRef = useRef<HTMLDivElement | null>(null);
  const ctaBtnRef = useRef<HTMLButtonElement | null>(null);
  const dotsWrapRef = useRef<HTMLDivElement | null>(null);

  const expanding = state.isExpandingFromSplash;
  const expandingRef = useRef(expanding);
  expandingRef.current = expanding;
  const realReadyRef = useRef(Boolean(state.splashRealWindowReady));
  realReadyRef.current = Boolean(state.splashRealWindowReady);
  const audioReadyRef = useRef(state.splashAudioReady !== false);
  audioReadyRef.current = state.splashAudioReady !== false;
  const sendRef = useRef(send);
  sendRef.current = send;

  const safeTop = state.safeInsets.top;
  const safeBottom = state.safeInsets.bottom;
  const safeLeft = state.safeInsets.left;
  const safeRight = state.safeInsets.right;
  const showX = state.showcaseRect.x;
  const showY = state.showcaseRect.y;
  const showW = state.showcaseRect.width;
  const showH = state.showcaseRect.height;
  const swX = state.splashWindowRect?.x ?? 0;
  const swY = state.splashWindowRect?.y ?? 0;
  const swW = state.splashWindowRect?.width ?? 0;
  const swH = state.splashWindowRect?.height ?? 0;
  const sbMetrics = state.splashSidebarMetrics ?? DEFAULT_SIDEBAR_METRICS;
  const sbMetricsRef = useRef(sbMetrics);
  sbMetricsRef.current = sbMetrics;
  const swSide =
    state.splashSidebarMetrics && state.splashSidebarMetrics.dividerX > 40
      ? state.splashSidebarMetrics.dividerX
      : state.splashSidebarWidth;
  const swTab = state.splashTabBarHeight;
  const sbFontFamily = sbMetrics.titleFontFamily
    ? `"${sbMetrics.titleFontFamily}", -apple-system, BlinkMacSystemFont, system-ui, sans-serif`
    : undefined;
  const sbAvatarInitial = sbMetrics.avatarInitial || initialsFromMemberName(state.memberName);
  const sbWsPadLeft = Math.max(0, sbMetrics.workspaceTextX - sbMetrics.rowFillLeftX);

  const layout = useMemo(
    () =>
      computeSplashLayout(
        viewport.w,
        viewport.h,
        { top: safeTop, bottom: safeBottom, left: safeLeft, right: safeRight },
        { x: showX, y: showY, width: showW, height: showH },
        swW > 0 && swH > 0 ? { x: swX, y: swY, width: swW, height: swH } : undefined,
        swSide,
        swTab,
      ),
    [
      viewport.w,
      viewport.h,
      safeTop,
      safeBottom,
      safeLeft,
      safeRight,
      showX,
      showY,
      showW,
      showH,
      swX,
      swY,
      swW,
      swH,
      swSide,
      swTab,
    ],
  );
  const layoutRef = useRef(layout);
  layoutRef.current = layout;

  useEffect(() => {
    const onResize = () => setViewport({ w: window.innerWidth, h: window.innerHeight });
    window.addEventListener("resize", onResize);
    return () => window.removeEventListener("resize", onResize);
  }, []);

  useEffect(() => {
    if (expanding) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.code !== "Space") return;
      const target = e.target as HTMLElement | null;
      if (target && (target.tagName === "INPUT" || target.tagName === "TEXTAREA" || target.tagName === "BUTTON")) {
        return;
      }
      e.preventDefault();
      if (simTRef.current >= SPLASH_IDLE_AT - 1 && !playingRef.current) {
        playTargetRef.current = SCRUB_END_AT;
        setScrubberPlaying(true);
      } else {
        setScrubberPlaying((p) => !p);
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [expanding]);

  // Starts IMMEDIATELY at t = 0ms on the dark studio backdrop so the `cmux welcome` intro and
  // particle break-apart run while the hidden real 3-pane `webapp` window prepares in RAM.
  useEffect(() => {
    const reducedMotion =
      typeof window !== "undefined" && window.matchMedia?.("(prefers-reduced-motion: reduce)").matches;
    const curLayout = layoutRef.current;
    const r = curLayout.introBox;
    const win = curLayout.window;
    const show = curLayout.showcase;
    const tx = curLayout.targetIconX;
    const ty = curLayout.targetIconY;

    const rand = mulberry32(17441);
    const fontSize = Math.round(Math.max(10.5, Math.min(13.5, r.height / 32)) * 2) / 2;
    const termFontFamily = `ui-monospace, "SF Mono", Menlo, monospace`;
    const measureCtx = canvasRef.current?.getContext("2d");
    let charW = fontSize * 0.602;
    if (measureCtx) {
      measureCtx.font = `400 ${fontSize}px ${termFontFamily}`;
      const measured = measureCtx.measureText("M").width;
      if (measured > 4) charW = measured;
    }
    const termBarH = 42;
    const lineH = Math.round(fontSize * 1.38);
    const padLeft = Math.round(r.x + 24);
    const promptY = Math.round(r.y + termBarH + 20);
    const bannerTopY = promptY + Math.round(lineH * 1.65);
    const wordmarkCol = 21;
    const chevCenterX0 = padLeft + 7.5 * charW;
    const chevCenterY = bannerTopY + 3 * lineH;
    const chevRawH = 6 * lineH + fontSize * 0.62;
    const chevLandScale = 32.2 / chevRawH;
    const headY = bannerTopY + 8.3 * lineH;

    const particles: GlyphParticle[] = [];
    const addGlyph = (
      ch: string,
      x0: number,
      y0: number,
      rgb: [number, number, number],
      kind: GlyphParticle["kind"],
      rowIdx: number,
      fontWeight = 400,
    ) => {
      const isChev = kind === "chevron";
      const cellCenterX = x0 + charW * 0.5;
      const vx0 = isChev ? 0 : (rand() - 0.5) * 62;
      const vy0 = isChev ? 0 : -(24 + rand() * 52);
      const rotV0 = (rand() - 0.5) * 4.4;
      particles.push({
        ch,
        x0: cellCenterX,
        y0,
        x: cellCenterX,
        y: y0,
        rgb,
        kind,
        rowIdx,
        fontWeight,
        size: fontSize,
        font: `${fontWeight} ${fontSize}px ${termFontFamily}`,
        delay: isChev ? 0 : Math.max(0, 17 - rowIdx) * 20 + rand() * 50,
        vx0,
        vy0,
        vx: vx0,
        vy: vy0,
        rot: 0,
        rotV0,
        rotV: rotV0,
        role: isChev ? "pressure-chev" : "drop",
        targetX: isChev ? cellCenterX - chevCenterX0 : 0,
        targetY: isChev ? y0 - chevCenterY : 0,
        alpha: 1,
        scale: 1,
        bounced: false,
        printRow: kind === "prompt" ? -1 : rowIdx,
      });
    };

    const promptPrefixStr = "~ % ";
    for (let idx = 0; idx < promptPrefixStr.length; idx++) {
      const ch = promptPrefixStr[idx];
      if (ch === " ") continue;
      addGlyph(ch, padLeft + idx * charW, promptY, [176, 180, 188], "prompt", 0, 400);
    }
    const cmdStartCol = promptPrefixStr.length;
    for (let i = 0; i < CMD_TEXT.length; i++) {
      const ch = CMD_TEXT[i];
      if (ch === " ") continue;
      addGlyph(ch, padLeft + (cmdStartCol + i) * charW, promptY, [224, 226, 232], "prompt", 0, 400);
      particles[particles.length - 1].typeCharIndex = i;
    }

    WELCOME_CHEVRON.forEach((row, rIdx) => {
      const y = bannerTopY + rIdx * lineH;
      for (let c = 0; c < row.text.length; c++) {
        if (row.text[c] === " ") continue;
        addGlyph(row.text[c], padLeft + c * charW, y, row.rgb, "chevron", rIdx, 600);
      }
    });

    WELCOME_WORDMARK.forEach((item, i) => {
      addGlyph(item.ch, padLeft + (wordmarkCol + i) * charW, bannerTopY + 1 * lineH, item.rgb, "wordmark", 1, 600);
    });
    WELCOME_SUBS.forEach((sub) => {
      const y = bannerTopY + sub.row * lineH;
      for (let i = 0; i < sub.text.length; i++) {
        if (sub.text[i] === " ") continue;
        addGlyph(sub.text[i], padLeft + (wordmarkCol + i) * charW, y, sub.rgb, "sub", sub.row, 400);
      }
    });

    const headText = "  Default shortcuts";
    for (let i = 0; i < headText.length; i++) {
      if (headText[i] === " ") continue;
      addGlyph(headText[i], padLeft + i * charW, headY, [212, 215, 222], "shortcut", 8, 600);
    }
    const maxRowsAvail = Math.max(5, Math.floor((r.y + r.height - (headY + 1.8 * lineH) - 24) / lineH));
    const visibleShortcuts = WELCOME_SHORTCUTS.slice(0, Math.min(WELCOME_SHORTCUTS.length, maxRowsAvail));
    visibleShortcuts.forEach((sc, idx) => {
      const sy = headY + (idx + 1.9) * lineH;
      const keyStr = "  " + sc.key;
      for (let i = 0; i < keyStr.length; i++) {
        if (keyStr[i] === " ") continue;
        addGlyph(keyStr[i], padLeft + i * charW, sy, [176, 180, 188], "shortcut", 9 + idx, 400);
      }
      for (let i = 0; i < sc.label.length; i++) {
        if (sc.label[i] === " ") continue;
        addGlyph(sc.label[i], padLeft + (wordmarkCol + i) * charW, sy, [118, 122, 132], "shortcut", 9 + idx, 400);
      }
    });
    const postPromptY = headY + (visibleShortcuts.length + 2.35) * lineH;
    const hasPostPromptRoom = postPromptY <= r.y + r.height - 14;

    const landTx = tx + 1.3;
    const landTy = ty - 0.25;
    const termMidX = r.x + r.width * 0.5;
    const cpX = (chevCenterX0 + landTx) * 0.5 - 24;
    const cpY = Math.min(chevCenterY, landTy) - 26;
    const floorY = r.y + r.height - 10;

    const liftOffset = CHEV_LIFT_AT - BREAK_STARTED_AT;
    const arriveOffset = ARRIVE_AT - BREAK_STARTED_AT;
    const sliceEndOffset = SLICE_END_AT - BREAK_STARTED_AT;

    const resetParticlesForBreak = () => {
      for (const p of particles) {
        p.x = p.x0;
        p.y = p.y0;
        p.vx = p.vx0;
        p.vy = p.vy0;
        p.rot = 0;
        p.rotV = p.rotV0;
        p.bounced = false;
        p.alpha = 1;
        p.scale = 1;
      }
    };

    const stepBreakPhysics = (dtSec: number, sinceBreakMs: number) => {
      for (const p of particles) {
        if (p.role === "drop") {
          const localMs = sinceBreakMs - p.delay;
          if (localMs <= 0) continue;
          p.vy += 1260 * dtSec;
          p.x += p.vx * dtSec;
          p.y += p.vy * dtSec;
          p.rot += p.rotV * dtSec;

          if (!p.bounced && p.y >= floorY && p.vy > 0) {
            p.y = floorY;
            p.vy = -p.vy * 0.34;
            p.vx += (p.x - termMidX) * 0.45;
            p.rotV *= 1.4;
            p.bounced = true;
          }
          p.alpha = Math.max(0, 1 - Math.max(0, (localMs - 280) / 360));
        }
      }
    };

    const updateChevronParticles = (sinceBreakMs: number) => {
      for (const p of particles) {
        if (p.role !== "pressure-chev") continue;
        let curCx = chevCenterX0;
        let curCy = chevCenterY;
        let compScale = 1;

        if (sinceBreakMs < liftOffset) {
          const breath = Math.sin(Math.min(1, sinceBreakMs / liftOffset) * Math.PI);
          compScale = 1 + 0.03 * breath;
        } else if (sinceBreakMs < arriveOffset) {
          const glideU = Math.min(1, (sinceBreakMs - liftOffset) / (arriveOffset - liftOffset));
          const e = glideU < 0.5 ? 4 * glideU * glideU * glideU : 1 - Math.pow(-2 * glideU + 2, 3) / 2;
          const inv = 1 - e;
          curCx = inv * inv * chevCenterX0 + 2 * inv * e * cpX + e * e * landTx;
          curCy = inv * inv * chevCenterY + 2 * inv * e * cpY + e * e * landTy;
          compScale = 1 - (1 - chevLandScale) * e;
        } else {
          curCx = landTx;
          curCy = landTy;
          compScale = chevLandScale;
        }

        p.x = curCx + p.targetX * compScale;
        p.y = curCy + p.targetY * compScale;
        p.scale = compScale;
        p.alpha = sinceBreakMs >= sliceEndOffset ? 0 : 1;
      }
    };

    let simulatedBreakMs = -1;
    const ensureParticlesAt = (t: number) => {
      if (t < BREAK_STARTED_AT) {
        if (simulatedBreakMs !== -1) {
          resetParticlesForBreak();
          simulatedBreakMs = -1;
        }
        return;
      }

      const targetBreakMs = t - BREAK_STARTED_AT;
      if (simulatedBreakMs < 0 || targetBreakMs < simulatedBreakMs) {
        resetParticlesForBreak();
        simulatedBreakMs = 0;
      }

      while (simulatedBreakMs + PHYSICS_STEP_MS <= targetBreakMs) {
        simulatedBreakMs += PHYSICS_STEP_MS;
        stepBreakPhysics(PHYSICS_STEP_MS / 1000, simulatedBreakMs);
      }
      const rem = targetBreakMs - simulatedBreakMs;
      if (rem > 0.01) {
        simulatedBreakMs = targetBreakMs;
        stepBreakPhysics(rem / 1000, simulatedBreakMs);
      }
      updateChevronParticles(targetBreakMs);
    };

    let windowRevealed = false;

    const fireRealWindowMilestones = (t: number) => {
      if (expandingRef.current) return;
      if (!windowRevealed && t >= WINDOW_ARRIVE_AT && realReadyRef.current) {
        windowRevealed = true;
        // Real cmux window ALREADY has its real sidebar open at exact `splashRect`; turn it on
        // directly behind the opaque expanding CSS shell so the 300ms crossfade reveals live panes at 0.0 px.
        sendRef.current("splashRevealWindow", {
          alpha: 1,
          durationMs: WINDOW_ARRIVE_DUR,
        });
      }
    };

    let lastScrubKey = "";
    let lastChromeHidden = false;
    const syncNativeScrub = (t: number, force = false) => {
      if (expandingRef.current) return;
      const inScrub = t >= SHOWCASE_EXPAND_AT;
      const rawScale = easeOutQuad(clamp01((t - SHOWCASE_EXPAND_AT) / SHOWCASE_EXPAND_DUR));
      const scaleProgress = Math.round(rawScale * 1000) / 1000;
      const hudAlpha =
        t >= SHOWCASE_EXPAND_AT + 160
          ? Math.round(easeOutCubic(clamp01((t - (SHOWCASE_EXPAND_AT + 160)) / 220)) * 100) / 100
          : 0;
      const beat1Phase = !inScrub
        ? -1
        : t < PROMPT_AT
          ? 0
          : t < WORK_AT
            ? 1
            : t < READ_AT
              ? 2
              : t < READ_AT + 240
                ? 3
                : 4;

      const chromeHidden = hudAlpha > 0.05;
      if (chromeHidden !== lastChromeHidden) {
        lastChromeHidden = chromeHidden;
        onScrubChromeRef.current?.(chromeHidden);
      }

      const key = `${inScrub ? 1 : 0}:${scaleProgress.toFixed(3)}:${hudAlpha.toFixed(2)}:${beat1Phase}`;
      if (!force && key === lastScrubKey) return;
      lastScrubKey = key;
      sendRef.current("scrubSplashTransition", {
        active: inScrub,
        appVisible: t >= WINDOW_ARRIVE_AT,
        scaleProgress,
        blankAlpha: 0,
        hudAlpha,
        beat1Phase,
      });
    };

    let lastDomStateKey = "";
    let heroFrameBoundsKey = "";

    const updateDOMAt = (t: number) => {
      // During native Get Started expansion, leave Splash overlay DOM elements untouched so native
      // `overlayWindow.alphaValue` smoothly dissolves them behind the scaling window with ZERO
      // single-frame DOM opacity snap!
      if (expandingRef.current) return;

      const inScrubTransition = t >= GET_STARTED_AT;
      const chromeExitU = easeOutCubic(clamp01((t - (GET_STARTED_AT + 40)) / 140));
      const sideU = easeOutCubic(clamp01((t - SIDEBAR_OPEN_AT) / SIDEBAR_OPEN_DUR));
      const rawExpand = clamp01((t - EXPAND_HERO_AT) / EXPAND_HERO_DUR);
      const expandU = easeOutCubic(rawExpand);
      const crossfadeU = easeOutCubic(clamp01((t - CROSSFADE_START_AT) / CROSSFADE_DUR));
      const sl = sliceStateAt(t);
      const vOp = clamp01((t - VESSEL_IN_AT) / 220);
      const vScale = 0.92 + 0.08 * easeOutCubic(clamp01((t - VESSEL_IN_AT) / 280));
      const wOp = easeOutCubic(clamp01((t - (GUI_AT + 30)) / 240));
      const tOp = easeOutCubic(clamp01((t - (GUI_AT + 70)) / 240));
      const cOp = easeOutCubic(clamp01((t - CTA_AT) / 260));
      const pressWindow = t >= GET_STARTED_AT && t < GET_STARTED_AT + 90;
      const m = sbMetricsRef.current;
      const tlKey = `${m.trafficLightSize ?? 0},${m.trafficLightLeft ?? 0},${m.trafficLightTop ?? 0},${m.trafficLightGap ?? 0}`;
      const domStateKey = `${inScrubTransition ? 1 : 0}|${chromeExitU.toFixed(3)}|${sideU.toFixed(4)}|${expandU.toFixed(4)}|${crossfadeU.toFixed(3)}|${sl.active ? `${sl.xTopPct.toFixed(1)},${sl.xBotPct.toFixed(1)}` : sl.done ? "d" : "0"}|${vOp.toFixed(3)}|${vScale.toFixed(4)}|${wOp.toFixed(3)}|${tOp.toFixed(3)}|${cOp.toFixed(3)}|${pressWindow ? 1 : 0}|${tlKey}`;
      if (domStateKey === lastDomStateKey) return;
      lastDomStateKey = domStateKey;

      // 0. Terminal -> Sidebar (`⌘ B`) -> Expand to exact `splashRect` -> Crossfade onto real 3-pane window.
      //    All sidebar & traffic-light chrome renders at exact `1.00x` AppKit metrics scaled by
      //    `optScale = win.width / show.width` so every element aligns to < 1 px during crossfade.
      const introTerm = introTermRef.current;
      const introTermBar = introTermBarRef.current;
      const introDots = introDotsRef.current;
      const introSidebar = introSidebarRef.current;
      const introSidebarInner = introSidebarInnerRef.current;
      const introTabGroup = introTabGroupRef.current;
      const curOptScale = win.width / Math.max(1, show.width);
      // Render compact terminal at crisp 1.00x real cmux look while typing, then smoothly
      // interpolate chrome scale (`1.00 -> curOptScale`) during `EXPAND_HERO` so the sidebar
      // and traffic lights land within < 1 px of the real scaled window at `expandU === 1`.
      const chromeScale = 1 + (curOptScale - 1) * expandU;
      const scaledSidebarW = curLayout.sidebarWidth * chromeScale;
      const curSidebarW = scaledSidebarW * sideU;
      const curTermW = r.width + (win.width - r.width) * expandU;
      const curTermH = r.height + (win.height - r.height) * expandU;
      const curTermX = r.x + (win.x - r.x) * expandU;
      const curTermY = r.y + (win.y - r.y) * expandU;

      const curRadius = 15 + (16 * curOptScale - 15) * expandU;
      if (introTerm) {
        const termOp = inScrubTransition ? 0 : 1 - crossfadeU;
        introTerm.style.left = `${curTermX.toFixed(2)}px`;
        introTerm.style.top = `${curTermY.toFixed(2)}px`;
        introTerm.style.width = `${curTermW.toFixed(2)}px`;
        introTerm.style.height = `${curTermH.toFixed(2)}px`;
        introTerm.style.borderRadius = `${curRadius.toFixed(2)}px`;
        // Match `#0f1116` at compact terminal handoff, then settle on `#101216` as it expands to the real app.
        introTerm.style.background = expandU > 0.01 ? "#101216" : "#0f1116"; // colour-allow: approved immersive onboarding studio palette
        introTerm.style.opacity = termOp.toFixed(3);
        introTerm.style.visibility = termOp <= 0.001 ? "hidden" : "visible";
      }
      const heroFrame = heroFrameRef.current;
      if (heroFrame) {
        // Takes over studio elevation shadows in lockstep as `.imm-bb-intro-terminal` crossfades out
        // onto the real live cmux window, without obscuring any interior pixel or shifting coordinates.
        const frameOp = inScrubTransition ? 1 - chromeExitU : crossfadeU;
        const nextBoundsKey = `${win.x.toFixed(2)},${win.y.toFixed(2)},${win.width.toFixed(2)},${win.height.toFixed(2)},${curOptScale.toFixed(4)}`;
        if (nextBoundsKey !== heroFrameBoundsKey) {
          heroFrameBoundsKey = nextBoundsKey;
          heroFrame.style.left = `${win.x.toFixed(2)}px`;
          heroFrame.style.top = `${win.y.toFixed(2)}px`;
          heroFrame.style.width = `${win.width.toFixed(2)}px`;
          heroFrame.style.height = `${win.height.toFixed(2)}px`;
          heroFrame.style.borderRadius = `${(16 * curOptScale).toFixed(2)}px`;
        }
        heroFrame.style.visibility = frameOp <= 0.001 ? "hidden" : "visible";
        heroFrame.style.opacity = frameOp.toFixed(3);
      }
      if (introTermBar) {
        const barH = 42 + (40 * curOptScale - 42) * expandU;
        introTermBar.style.height = `${barH.toFixed(2)}px`;
      }
      if (introDots) {
        const targetDotSize = (m.trafficLightSize ?? 13.5) * curOptScale;
        const targetDotLeft = (m.trafficLightLeft ?? 14.8) * curOptScale;
        const targetDotTop = (m.trafficLightTop ?? 14.8) * curOptScale;
        const targetDotGap = (m.trafficLightGap ?? 9.1) * curOptScale;
        const dotSize = 12 + (targetDotSize - 12) * expandU;
        const dotLeft = 15 + (targetDotLeft - 15) * expandU;
        const dotTop = 15 + (targetDotTop - 15) * expandU;
        const dotGap = 8 + (targetDotGap - 8) * expandU;
        introDots.style.left = `${dotLeft.toFixed(2)}px`;
        introDots.style.top = `${dotTop.toFixed(2)}px`;
        introDots.style.gap = `${dotGap.toFixed(2)}px`;
        for (let i = 0; i < introDots.children.length; i++) {
          const el = introDots.children[i] as HTMLElement;
          el.style.width = `${dotSize.toFixed(2)}px`;
          el.style.height = `${dotSize.toFixed(2)}px`;
        }
      }
      if (windowRimRef.current) {
        // Ease the bright compact-terminal top specular highlight down to macOS's native window rim
        // during expansion so the top edge crossfades seamlessly onto the real cmux NSWindow.
        const topSpecAlpha = (0.22 * (1 - expandU) + 0.03 * expandU).toFixed(3);
        windowRimRef.current.style.boxShadow = `inset 0 1px 0 rgba(255, 255, 255, ${topSpecAlpha}), inset 0 0 0 0.5px rgba(255, 255, 255, 0.11)`; // colour-allow: approved immersive onboarding studio palette
      }
      if (introSidebar) {
        introSidebar.style.width = `${curSidebarW.toFixed(2)}px`;
        introSidebar.style.opacity = sideU > 0.005 ? "1" : "0";
      }
      if (introSidebarInner) {
        introSidebarInner.style.width = `${curLayout.sidebarWidth.toFixed(2)}px`;
        introSidebarInner.style.height = `${(curTermH / Math.max(0.1, chromeScale)).toFixed(2)}px`;
        introSidebarInner.style.transform = `translateZ(0) scale(${chromeScale.toFixed(5)})`;
      }
      if (introTabGroup) {
        const closedLeft = 79;
        const openLeft = scaledSidebarW + 12 * chromeScale;
        const curTabLeft = closedLeft + (openLeft - closedLeft) * sideU;
        introTabGroup.style.left = `${curTabLeft.toFixed(2)}px`;
        introTabGroup.style.opacity = (1 - Math.min(1, expandU * 1.15)).toFixed(3);
      }

      // 1. 54x54 icon vessel + diagonal specular reveal (above the real window)
      const vessel = iconVesselRef.current;
      const img = iconImgRef.current;
      if (vessel) {
        if (inScrubTransition) {
          const vExit = 1 - chromeExitU;
          vessel.style.opacity = vExit.toFixed(3);
          vessel.style.transform = `translate(-50%, ${(-50 - 6 * chromeExitU).toFixed(2)}%) scale(${(1 - 0.06 * chromeExitU).toFixed(4)})`;
          vessel.style.pointerEvents = "none";
          vessel.dataset.sliced = "true";
        } else {
          vessel.style.opacity = vOp.toFixed(3);
          vessel.style.transform = `translate(-50%, -50%) scale(${vScale.toFixed(4)})`;
          vessel.style.pointerEvents = vOp > 0.5 ? "auto" : "none";
          vessel.dataset.sliced = sl.done ? "true" : "false";
        }
      }
      if (img) {
        if (sl.done || inScrubTransition) {
          img.style.clipPath = "";
        } else if (!sl.active) {
          img.style.clipPath = "polygon(0% 0%, 0% 0%, 0% 100%, 0% 100%)";
        } else {
          const ct = Math.max(0, Math.min(100, sl.xTopPct)).toFixed(2);
          const cb = Math.max(0, Math.min(100, sl.xBotPct)).toFixed(2);
          img.style.clipPath = `polygon(0% 0%, ${ct}% 0%, ${cb}% 100%, 0% 100%)`;
        }
      }

      // 2. Wordmark & tagline (above the real window)
      const logo = logoRef.current;
      const wm = wordmarkRef.current;
      const tag = taglineRef.current;
      if (logo && wm && tag) {
        if (inScrubTransition) {
          const lExit = 1 - chromeExitU;
          logo.style.opacity = lExit.toFixed(3);
          logo.style.transform = `translate(-50%, ${(-6 * chromeExitU).toFixed(2)}px) scale(${(1 - 0.05 * chromeExitU).toFixed(4)})`;
          logo.style.pointerEvents = "none";
          wm.style.opacity = "1";
          wm.style.transform = "translateY(0)";
          tag.style.opacity = "1";
          tag.style.transform = "translateY(0)";
        } else {
          logo.style.opacity = Math.max(wOp, tOp) > 0.01 ? "1" : "0";
          logo.style.transform = "translate(-50%, 0)";
          logo.style.pointerEvents = wOp > 0.5 ? "auto" : "none";
          wm.style.opacity = wOp.toFixed(3);
          wm.style.transform = `translateY(${((1 - wOp) * 6).toFixed(2)}px)`;
          tag.style.opacity = tOp.toFixed(3);
          tag.style.transform = `translateY(${((1 - tOp) * 6).toFixed(2)}px)`;
        }
      }

      // 3. Get Started CTA dock (below the real window, after `⌘ B` HUD exits)
      const cta = ctaDockRef.current;
      const ctaBtn = ctaBtnRef.current;
      if (cta) {
        if (inScrubTransition) {
          const cExit = 1 - chromeExitU;
          cta.style.opacity = cExit.toFixed(3);
          cta.style.transform = `translateX(-50%) translateY(${(6 * chromeExitU).toFixed(2)}px)`;
          cta.style.pointerEvents = "none";
        } else {
          cta.style.opacity = cOp.toFixed(3);
          cta.style.transform = `translateX(-50%) translateY(${((1 - cOp) * 6).toFixed(2)}px)`;
          cta.style.pointerEvents = cOp > 0.5 ? "auto" : "none";
        }
      }
      if (ctaBtn) {
        ctaBtn.dataset.scrubPressed = pressWindow ? "true" : "false";
      }
      if (dotsWrapRef.current) {
        const dotsOp = inScrubTransition ? 1 - chromeExitU : 1;
        dotsWrapRef.current.style.opacity = dotsOp.toFixed(3);
        dotsWrapRef.current.style.pointerEvents = dotsOp > 0.5 ? "auto" : "none";
      }
    };

    const drawCanvas = (t: number) => {
      if (expandingRef.current) return;
      const canvas = canvasRef.current;
      if (!canvas) return;
      const dpr = Math.min(2, window.devicePixelRatio || 2);
      const targetW = Math.round(curLayout.vw * dpr);
      const targetH = Math.round(curLayout.vh * dpr);
      if (canvas.width !== targetW || canvas.height !== targetH) {
        canvas.width = targetW;
        canvas.height = targetH;
      }
      const ctx = canvas.getContext("2d");
      if (!ctx) return;
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      ctx.clearRect(0, 0, curLayout.vw, curLayout.vh);

      // Nothing left to paint on the canvas after the diagonal specular slice completes.
      if (t >= SLICE_END_AT + 120) return;

      const inBreak = t >= BREAK_STARTED_AT;
      // At t = 0 (exact handoff frame from native empty terminal shell) promptFade is 0 for a
      // 0.00-delta invisible swap, then the shell prompt wakes cleanly over 90ms with `angelicWake`.
      const promptFade = t <= 0 ? 0 : easeOutQuad(clamp01(t / 45));
      const typedCount = typedCharCountAt(t);

      if (!inBreak && promptFade > 0.01) {
        const curH = Math.round(fontSize * 1.18);
        const curW = Math.round(charW);

        if (t < RETURN_AT) {
          // Movie-paced opening blinks synced 1:1 to `CURSOR_BLINK_TIMES_MS` (`cursorBlink` SFX),
          // locking solid while live keystrokes type.
          const openingCursorOn = t >= TYPE_START_AT || t < 220 || (t >= 420 && t < 620);
          if (openingCursorOn) {
            const curX = Math.round(padLeft + (cmdStartCol + typedCount) * charW);
            ctx.fillStyle = `rgba(216, 222, 234, ${(0.88 * promptFade).toFixed(3)})`; // colour-allow: approved immersive onboarding studio palette
            ctx.fillRect(curX, Math.round(promptY - curH * 0.5), curW, curH);
          }
        } else if (t < PRINT_START_AT) {
          // Enter pressed: drop cursor to col 0 of the next line right before banner draws.
          ctx.fillStyle = `rgba(216, 222, 234, ${(0.84 * promptFade).toFixed(3)})`; // colour-allow: approved immersive onboarding studio palette
          ctx.fillRect(Math.round(padLeft), Math.round(promptY + lineH - curH * 0.5), curW, curH);
        } else if (hasPostPromptRoom && t >= PRINT_START_AT + 240) {
          const postAlpha = clamp01((t - (PRINT_START_AT + 240)) / 70);
          const blinkOn = Math.floor((t - (PRINT_START_AT + 240)) / 420) % 2 === 0;
          ctx.font = `400 ${fontSize}px ${termFontFamily}`;
          ctx.textAlign = "left";
          ctx.textBaseline = "middle";
          ctx.fillStyle = `rgba(176, 180, 188, ${postAlpha.toFixed(3)})`; // colour-allow: approved immersive onboarding studio palette
          ctx.fillText(promptPrefixStr.trimEnd(), padLeft, postPromptY);
          if (blinkOn) {
            ctx.fillStyle = `rgba(216, 222, 234, ${(0.88 * postAlpha).toFixed(3)})`; // colour-allow: approved immersive onboarding studio palette
            ctx.fillRect(Math.round(padLeft + cmdStartCol * charW), Math.round(postPromptY - curH * 0.5), curW, curH);
          }
        }
      }

      const sl = sliceStateAt(t);
      const iconSize = 54;
      const iconLeft = tx - iconSize / 2;
      const iconTop = ty - iconSize / 2;

      ctx.save();
      if (sl.active) {
        const cutTopX = iconLeft + (sl.xTopPct / 100) * iconSize;
        const cutBotX = iconLeft + (sl.xBotPct / 100) * iconSize;
        ctx.beginPath();
        ctx.moveTo(cutTopX, iconTop - 8);
        ctx.lineTo(iconLeft + iconSize + 24, iconTop - 8);
        ctx.lineTo(iconLeft + iconSize + 24, iconTop + iconSize + 8);
        ctx.lineTo(cutBotX, iconTop + iconSize + 8);
        ctx.closePath();
        ctx.clip();
      }
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      let lastFont = "";
      let lastFill = "";
      for (const p of particles) {
        let visAlpha = p.alpha;
        if (p.kind === "prompt") {
          if (p.typeCharIndex !== undefined && p.typeCharIndex >= typedCount) continue;
          visAlpha *= promptFade;
        } else {
          if (t < PRINT_START_AT) continue;
          visAlpha *= clamp01((t - PRINT_START_AT - p.printRow * 13) / 34);
        }
        if (visAlpha <= 0.01) continue;
        if (p.font !== lastFont) {
          ctx.font = p.font;
          lastFont = p.font;
        }
        const [cr, cg, cb] = p.rgb;
        const fill = `rgba(${cr},${cg},${cb},${visAlpha.toFixed(2)})`;
        if (fill !== lastFill) {
          ctx.fillStyle = fill;
          lastFill = fill;
        }
        if (p.rot === 0 && p.scale === 1) {
          ctx.fillText(p.ch, p.x, p.y);
        } else {
          ctx.save();
          ctx.translate(p.x, p.y);
          if (p.rot) ctx.rotate(p.rot);
          if (p.scale !== 1) ctx.scale(p.scale, p.scale);
          ctx.fillText(p.ch, 0, 0);
          ctx.restore();
        }
      }
      ctx.restore();

      if (sl.active) {
        const u = (t - SLICE_START_AT) / SLICE_DUR;
        const edgeAlpha = Math.sin(u * Math.PI);
        const cutTopX = iconLeft + (sl.xTopPct / 100) * iconSize;
        const cutBotX = iconLeft + (sl.xBotPct / 100) * iconSize;

        ctx.save();
        ctx.beginPath();
        ctx.roundRect(iconLeft, iconTop, iconSize, iconSize, 12.5);
        ctx.clip();

        const grad = ctx.createLinearGradient(cutTopX - 7, iconTop, cutTopX + 4, iconTop);
        grad.addColorStop(0, "rgba(255, 255, 255, 0)"); // colour-allow: approved immersive onboarding studio palette
        grad.addColorStop(0.68, `rgba(255, 255, 255, ${(0.22 * edgeAlpha).toFixed(3)})`); // colour-allow: approved immersive onboarding studio palette
        grad.addColorStop(0.86, `rgba(255, 255, 255, ${(0.78 * edgeAlpha).toFixed(3)})`); // colour-allow: approved immersive onboarding studio palette
        grad.addColorStop(1, "rgba(255, 255, 255, 0)"); // colour-allow: approved immersive onboarding studio palette
        ctx.fillStyle = grad;
        ctx.beginPath();
        ctx.moveTo(cutTopX - 7, iconTop);
        ctx.lineTo(cutTopX + 4, iconTop);
        ctx.lineTo(cutBotX + 4, iconTop + iconSize);
        ctx.lineTo(cutBotX - 7, iconTop + iconSize);
        ctx.closePath();
        ctx.fill();

        ctx.strokeStyle = `rgba(255, 255, 255, ${(0.82 * edgeAlpha).toFixed(3)})`; // colour-allow: approved immersive onboarding studio palette
        ctx.lineWidth = 1.2;
        ctx.beginPath();
        ctx.moveTo(cutTopX, iconTop);
        ctx.lineTo(cutBotX, iconTop + iconSize);
        ctx.stroke();
        ctx.restore();
      }
    };

    let lastIdleNotified = false;
    const notifyIdleIfChanged = (idle: boolean) => {
      if (idle === lastIdleNotified) return;
      lastIdleNotified = idle;
      onSplashIdleRef.current?.(idle);
    };

    const renderAt = (t: number, forceSync = false) => {
      const clamped = Math.max(0, Math.min(SCRUB_END_AT, t));
      simTRef.current = clamped;
      notifyIdleIfChanged(clamped >= SPLASH_IDLE_AT && clamped < GET_STARTED_AT);
      ensureParticlesAt(clamped);
      syncNativeScrub(clamped, forceSync);
      updateDOMAt(clamped);
      drawCanvas(clamped);
    };

    if (reducedMotion) {
      fireRealWindowMilestones(SPLASH_IDLE_AT);
      renderAt(SPLASH_IDLE_AT, true);
      sendRef.current("splashIntroMounted");
      sendRef.current("splashTypingFinished");
      sendRef.current("splashSettled");
      syncScrubberDisplay(SPLASH_IDLE_AT);
      setScrubberPlaying(false);
      return;
    }

    // Cohesive Splash opening sequence synced frame-for-frame to cursor wake, keystrokes,
    // silent banner print, domino cascade, clean logo swoosh, and warm app-loaded reveal.
    const cueThresholds: Array<{ at: number; cue: string; fired: boolean }> = [
      { at: 0, cue: "angelicWake", fired: false },
      ...CURSOR_BLINK_TIMES_MS.map((at) => ({ at, cue: "cursorBlink", fired: false })),
      ...TYPE_KEY_OFFSETS_MS.map((off) => ({ at: TYPE_START_AT + off, cue: "splashKeystroke", fired: false })),
      { at: RETURN_AT, cue: "splashReturn", fired: false },
      { at: BREAK_STARTED_AT, cue: "textBreak", fired: false },
      { at: SLICE_START_AT, cue: "logoSwoosh", fired: false },
      { at: CROSSFADE_START_AT, cue: "splashReveal", fired: false },
      { at: GET_STARTED_AT, cue: "stepForward", fired: false },
      { at: BLANK_AT, cue: "tourBeat1", fired: false },
    ];

    const syncCueFlagsTo = (t: number) => {
      for (const item of cueThresholds) {
        item.fired = t > 0 && t >= item.at;
      }
    };

    const AUDIO_HANDOFF_CAP_MS = 250;
    let introHandedOff = false;
    let introCommitFrames = 0;
    let typingFinishedSent = false;
    let splashSettledSent = false;
    let mountTs = 0;
    let wallOriginTs = 0;

    const completeIntroHandoff = (ts: number) => {
      if (introHandedOff) return;
      introHandedOff = true;
      introCommitFrames = 2;
      sendRef.current("splashIntroMounted");
      wallOriginTs = ts - simTRef.current;
    };

    seekFnRef.current = (targetMs: number, fromUserScrub = true) => {
      const clamped = Math.max(0, Math.min(SCRUB_END_AT, targetMs));
      completeIntroHandoff(performance.now());
      wallOriginTs = 0;
      syncCueFlagsTo(clamped);
      if (clamped >= RETURN_AT && !typingFinishedSent) {
        typingFinishedSent = true;
        sendRef.current("splashTypingFinished");
      }
      if (clamped >= SPLASH_IDLE_AT && !splashSettledSent) {
        splashSettledSent = true;
        sendRef.current("splashSettled");
      }
      if (clamped < WINDOW_ARRIVE_AT) {
        windowRevealed = false;
        sendRef.current("splashRevealWindow", { alpha: 0, durationMs: 0 });
      } else if (fromUserScrub) {
        windowRevealed = true;
        sendRef.current("splashRevealWindow", { alpha: 1, durationMs: 0 });
      }
      renderAt(clamped, true);
      syncScrubberDisplay(clamped);
    };

    playTargetRef.current = SPLASH_IDLE_AT;
    simTRef.current = 0;
    windowRevealed = false;
    syncCueFlagsTo(0);
    setScrubberPlaying(true);
    syncScrubberDisplay(0);
    renderAt(0, true);

    let lastTs = 0;
    let lastUiSyncTs = 0;
    let rafId = 0;
    let loopRunning = false;

    const scheduleNextFrame = () => {
      if (loopRunning) return;
      loopRunning = true;
      rafId = requestAnimationFrame(tick);
    };

    startLoopRef.current = () => {
      lastTs = 0;
      wallOriginTs = 0;
      scheduleNextFrame();
    };

    const tick = (ts: number) => {
      loopRunning = false;
      if (!mountTs) mountTs = ts;
      if (!lastTs) lastTs = ts;
      const rawDt = Math.min(40, ts - lastTs);
      lastTs = ts;

      // Stay 100% idle during native Get Started expansion so WebKit does zero main-thread
      // layout/paint work while `RealWindowOpticalScaler` runs at 120Hz.
      if (expandingRef.current) {
        wallOriginTs = 0;
        return;
      }

      // Wait for WebKit to commit frame 0 AND CoreAudio to be warm (typically already true before
      // mount, capped at 250ms) before swapping off the empty native terminal shell. That way the
      // cursor wakes live on the very first visible frame with 0ms audio or visual lag.
      if (!introHandedOff) {
        if (introCommitFrames < 2) {
          introCommitFrames += 1;
          scheduleNextFrame();
          return;
        }
        if (!audioReadyRef.current && ts - mountTs < AUDIO_HANDOFF_CAP_MS) {
          scheduleNextFrame();
          return;
        }
        completeIntroHandoff(ts);
      }

      const stopAt = playTargetRef.current;
      if (playingRef.current && !scrubbingRef.current && simTRef.current < stopAt) {
        const prevT = simTRef.current;
        const speed = speedRef.current;
        let nextT: number;
        if (speed >= 0.99) {
          // Anchor live 1x playback to monotonic wall time so visual frames and audio never drift.
          if (!wallOriginTs) wallOriginTs = ts - prevT;
          nextT = Math.min(stopAt, Math.max(prevT, ts - wallOriginTs));
        } else {
          wallOriginTs = 0;
          nextT = Math.min(stopAt, prevT + rawDt * speed);
        }

        if (!typingFinishedSent && nextT >= RETURN_AT) {
          typingFinishedSent = true;
          sendRef.current("splashTypingFinished");
        }

        // Hold seamlessly right after the logo lands if the hidden real window is still
        // finishing its first-run prepare; resume the exact frame `realReadyRef` flips true.
        if (!realReadyRef.current && nextT >= WINDOW_ARRIVE_AT) {
          nextT = WINDOW_ARRIVE_AT - 1;
          wallOriginTs = ts - nextT;
        }

        fireRealWindowMilestones(nextT);

        if (speed >= 0.99) {
          for (const item of cueThresholds) {
            if (!item.fired && nextT >= item.at) {
              item.fired = true;
              sendRef.current("playCue", { cue: item.cue });
            }
          }
        } else {
          syncCueFlagsTo(nextT);
        }

        renderAt(nextT);
        if (ts - lastUiSyncTs >= 48 || nextT >= stopAt) {
          lastUiSyncTs = ts;
          syncScrubberDisplay(nextT);
        }
        if (nextT >= SPLASH_IDLE_AT && !splashSettledSent) {
          splashSettledSent = true;
          sendRef.current("splashSettled");
        }
        if (nextT >= stopAt) {
          wallOriginTs = 0;
          setScrubberPlaying(false);
          return;
        }
        scheduleNextFrame();
      } else {
        wallOriginTs = 0;
      }
    };

    scheduleNextFrame();
    return () => {
      cancelAnimationFrame(rafId);
      loopRunning = false;
      seekFnRef.current = null;
      startLoopRef.current = null;
      if (lastIdleNotified) {
        onSplashIdleRef.current?.(false);
      }
      if (lastChromeHidden) {
        onScrubChromeRef.current?.(false);
      }
      if (lastScrubKey.startsWith("1:")) {
        sendRef.current("scrubSplashTransition", {
          active: false,
          appVisible: true,
          scaleProgress: 0,
          blankAlpha: 0,
          hudAlpha: 0,
          beat1Phase: -1,
        });
      }
    };
  }, [state.splashReplayNonce, localReplay]);

  const handleScrubTo = useCallback((ms: number) => {
    setScrubberPlaying(false);
    seekFnRef.current?.(ms, true);
  }, []);

  const handleStepFrame = useCallback((deltaMs: number) => {
    setScrubberPlaying(false);
    seekFnRef.current?.(simTRef.current + deltaMs, true);
  }, []);

  const handleReplay = useCallback(() => {
    sendRef.current("splashRevealWindow", { alpha: 0, durationMs: 0 });
    setTimeout(() => {
      setLocalReplay((n) => n + 1);
    }, 32);
  }, []);

  const handleTogglePlay = useCallback(() => {
    if (simTRef.current >= SCRUB_END_AT - 1) {
      playTargetRef.current = SCRUB_END_AT;
      handleReplay();
    } else if (simTRef.current >= SPLASH_IDLE_AT - 1 && !playingRef.current) {
      playTargetRef.current = SCRUB_END_AT;
      playingRef.current = true;
      setScrubberPlaying(true);
      startLoopRef.current?.();
    } else {
      playTargetRef.current = simTRef.current >= SPLASH_IDLE_AT ? SCRUB_END_AT : SPLASH_IDLE_AT;
      const next = !playingRef.current;
      playingRef.current = next;
      setScrubberPlaying(next);
      if (next) startLoopRef.current?.();
    }
  }, [handleReplay]);

  const initOptScale = layout.window.width / Math.max(1, layout.showcase.width);

  return (
    <div className="imm-bb-stage" data-expanding={expanding}>
      <div
        ref={introTermRef}
        className="imm-bb-intro-terminal"
        dir="ltr"
        aria-hidden="true"
        style={{
          left: layout.introBox.x,
          top: layout.introBox.y,
          width: layout.introBox.width,
          height: layout.introBox.height,
          borderRadius: 15,
          opacity: 1,
        }}
      >
        <div ref={introSidebarRef} className="imm-bb-intro-sidebar" style={{ width: 0, opacity: 0 }}>
          <div
            ref={introSidebarInnerRef}
            className="imm-bb-intro-sidebar-inner"
            style={{
              width: layout.sidebarWidth,
              height: layout.introBox.height / Math.max(0.1, initOptScale),
              transform: `translateZ(0) scale(${initOptScale.toFixed(5)})`,
              fontFamily: sbFontFamily,
            }}
          >
            <span
              className="imm-bb-intro-sidebar-icon"
              aria-hidden="true"
              style={{
                left: sbMetrics.toggleCenterX,
                top: sbMetrics.toggleCenterY,
                color: "var(--imm-ink-56)",
              }}
            >
              <svg width={sbMetrics.toggleSvgSize} height={sbMetrics.toggleSvgSize} viewBox="0 0 24 24" fill="none">
                <path
                  d="M5.5 4.75L18.5 4.75C19.881 4.75 21 5.869 21 7.25L21 16.75C21 18.131 19.881 19.25 18.5 19.25L5.5 19.25C4.119 19.25 3 18.131 3 16.75L3 7.25C3 5.869 4.119 4.75 5.5 4.75Z"
                  stroke="currentColor"
                  strokeWidth="1.5"
                />
                <path d="M9 4.75L9 19.25" stroke="currentColor" strokeWidth="1.5" />
              </svg>
            </span>
            <span
              className="imm-bb-intro-sidebar-icon"
              aria-hidden="true"
              style={{ left: sbMetrics.backCenterX, top: sbMetrics.backCenterY, color: "var(--imm-ink-58)" }}
            >
              <svg width={sbMetrics.arrowSvgSize} height={sbMetrics.arrowSvgSize} viewBox="0 0 24 24" fill="none">
                <path
                  d="M8.256 12.9L13.284 17.928L12 19.2L4.8 12L12 4.8L13.272 6.072L8.256 11.1L19.2 11.1L19.2 12.9Z"
                  fill="currentColor"
                />
              </svg>
            </span>
            <span
              className="imm-bb-intro-sidebar-icon"
              aria-hidden="true"
              style={{
                left: sbMetrics.forwardCenterX,
                top: sbMetrics.forwardCenterY,
                color: "var(--imm-ink-46)",
              }}
            >
              <svg width={sbMetrics.arrowSvgSize} height={sbMetrics.arrowSvgSize} viewBox="0 0 24 24" fill="none">
                <path
                  d="M15.756 12.9L4.8 12.9L4.8 11.1L15.756 11.1L10.728 6.072L12 4.8L19.2 12L12 19.2L10.728 17.928Z"
                  fill="currentColor"
                />
              </svg>
            </span>
            <span
              className="imm-bb-intro-sidebar-icon"
              aria-hidden="true"
              style={{ left: sbMetrics.plusCenterX, top: sbMetrics.plusCenterY, color: "var(--imm-ink-58)" }}
            >
              <svg width={sbMetrics.plusSvgSize} height={sbMetrics.plusSvgSize} viewBox="0 0 24 24" fill="none">
                <path d="M12 5L12 19M5 12L19 12" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
              </svg>
            </span>

            <span
              className="imm-bb-intro-sidebar-icon imm-bb-intro-sidebar-home"
              aria-hidden="true"
              style={{ left: sbMetrics.homeIconCenterX, top: sbMetrics.homeIconCenterY }}
            >
              <svg
                width={sbMetrics.homeIconSvgSize}
                height={sbMetrics.homeIconSvgSize * (18.0 / 19.8)}
                viewBox="2.1 2.85 19.8 18.0"
                fill="none"
              >
                <path
                  d="M2.85 11.25L12 3.6L21.15 11.25"
                  stroke="currentColor"
                  strokeWidth="1.5"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                />
                <path
                  d="M5.25 9.45L5.25 18.75C5.25 19.496 5.854 20.1 6.6 20.1L9.375 20.1L9.375 14.325C9.375 13.952 9.677 13.65 10.05 13.65L13.95 13.65C14.323 13.65 14.625 13.952 14.625 14.325L14.625 20.1L17.4 20.1C18.146 20.1 18.75 19.496 18.75 18.75L18.75 9.45"
                  stroke="currentColor"
                  strokeWidth="1.5"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                />
              </svg>
            </span>
            <div
              className="imm-bb-intro-sidebar-row imm-bb-intro-sidebar-row-chief"
              style={{
                left: sbMetrics.chiefTextX,
                top: sbMetrics.chiefRowTopY,
                height: sbMetrics.chiefRowHeight,
                fontSize: sbMetrics.titleFontSize,
              }}
            >
              Chief
            </div>
            {(["webapp", "checkout-api", "docs-site"] as const).map((label, idx) => (
              <div
                key={label}
                className={
                  idx === 0 ? "imm-bb-intro-sidebar-row imm-bb-intro-sidebar-row-active" : "imm-bb-intro-sidebar-row"
                }
                style={{
                  left: sbMetrics.rowFillLeftX,
                  top: sbMetrics.webappRowTopY + idx * (sbMetrics.rowHeight + sbMetrics.rowGap),
                  width: sbMetrics.rowFillWidth,
                  height: sbMetrics.rowHeight,
                  borderRadius: sbMetrics.rowCornerRadius,
                  paddingLeft: sbWsPadLeft,
                  fontSize: sbMetrics.titleFontSize,
                }}
              >
                {label}
              </div>
            ))}

            <span
              className="imm-bb-intro-sidebar-avatar"
              style={{
                left: sbMetrics.avatarCenterX,
                bottom: sbMetrics.avatarCenterBottomY,
                width: sbMetrics.avatarDiameter,
                height: sbMetrics.avatarDiameter,
                fontSize: Math.max(7, Math.round(sbMetrics.avatarDiameter * 0.48 * 10) / 10),
              }}
            >
              {sbAvatarInitial}
            </span>
            <span
              className="imm-bb-intro-sidebar-search"
              aria-hidden="true"
              style={{ left: sbMetrics.searchCenterX, bottom: sbMetrics.searchCenterBottomY }}
            >
              <svg width={sbMetrics.searchSvgSize} height={sbMetrics.searchSvgSize} viewBox="0 0 24 24" fill="none">
                <path
                  d="M16.5 10.5C16.5 13.814 13.814 16.5 10.5 16.5C7.186 16.5 4.5 13.814 4.5 10.5C4.5 7.186 7.186 4.5 10.5 4.5C13.814 4.5 16.5 7.186 16.5 10.5Z"
                  stroke="currentColor"
                  strokeWidth="1.5"
                />
                <path d="M14.75 14.75L20 20" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
              </svg>
            </span>
          </div>
        </div>

        <div ref={introTermBarRef} className="imm-bb-intro-term-bar" style={{ height: 42 }}>
          <div
            ref={introDotsRef}
            className="imm-bb-intro-term-dots"
            style={{
              left: 15,
              top: 15,
              gap: 8,
            }}
          >
            <span className="imm-bb-intro-term-dot imm-bb-intro-term-dot-r" style={{ width: 12, height: 12 }} />
            <span className="imm-bb-intro-term-dot imm-bb-intro-term-dot-y" style={{ width: 12, height: 12 }} />
            <span className="imm-bb-intro-term-dot imm-bb-intro-term-dot-g" style={{ width: 12, height: 12 }} />
          </div>
          <div ref={introTabGroupRef} className="imm-bb-intro-term-tabgroup" style={{ left: 79, height: 30 }}>
            <div className="imm-bb-intro-term-pill" style={{ width: 186, height: 30 }}>
              <span className="imm-bb-intro-term-glyph">&gt;_</span>
              <span>~</span>
            </div>
            <span className="imm-bb-intro-term-plus" aria-hidden="true">
              <svg width="13" height="13" viewBox="0 0 14 14" fill="none">
                <path d="M7 2.25V11.75M2.25 7H11.75" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" />
              </svg>
            </span>
          </div>
        </div>
        <div ref={windowRimRef} className="imm-bb-window-rim" aria-hidden="true" />
      </div>

      <div
        ref={heroFrameRef}
        className="imm-bb-hero-frame"
        aria-hidden="true"
        style={{
          left: layout.window.x,
          top: layout.window.y,
          width: layout.window.width,
          height: layout.window.height,
          borderRadius: 16 * initOptScale,
          opacity: 0,
        }}
      />

      <div
        ref={iconVesselRef}
        className="imm-bb-icon-vessel"
        data-sliced="false"
        style={{ left: layout.targetIconX, top: layout.targetIconY, opacity: 0 }}
      >
        <img
          ref={iconImgRef}
          className="imm-bb-logo-icon-sliced"
          src={CMUX_DARK_ICON_DATA_URI}
          alt="cmux"
          draggable={false}
        />
      </div>

      <div ref={logoRef} className="imm-bb-logo" style={{ left: layout.logoX, top: layout.logoTop, opacity: 0 }}>
        <h1 ref={wordmarkRef} className="imm-bb-logo-wordmark">
          cmux
        </h1>
        <p ref={taglineRef} className="imm-bb-logo-tagline">
          {tr(strings, "onboarding.imm.splash.tagline", "One workspace for your AI agents.")}
        </p>
      </div>

      <div
        ref={ctaDockRef}
        className="imm-bb-cta-dock"
        style={{ top: layout.ctaTop, opacity: 0, pointerEvents: "none" }}
      >
        <Button
          bare
          ref={ctaBtnRef}
          type="button"
          className="imm-bb-hero-cta"
          disabled={expanding}
          onMouseEnter={() => send("playCue", { cue: "hover" })}
          onClick={() => send("beginTourFromSplash")}
        >
          <span>{tr(strings, "onboarding.imm.splash.getStarted", "Get Started")}</span>
          <span className="imm-bb-keycap">↵</span>
        </Button>
      </div>

      <div
        ref={dotsWrapRef}
        className="imm-bb-dots"
        data-expanding={expanding}
        style={{ bottom: Math.max(24, state.safeInsets.bottom * 0.42) }}
      >
        {dots}
      </div>

      {!expanding &&
        state.showDevBar &&
        (scrubberOpen ? (
          <div className="imm-bb-scrubber" onPointerDown={(e) => e.stopPropagation()}>
            <div className="imm-bb-scrubber-row">
              {/* tooltip-allow: the button draws a glyph, not words */}
              <Tooltip label={scrubberPlaying ? "Pause (Space)" : "Play (Space)"}>
                <Button
                  bare
                  type="button"
                  className="imm-bb-scrubber-btn"
                  aria-label={scrubberPlaying ? "Pause" : "Play"}
                  onClick={handleTogglePlay}
                >
                  {scrubberPlaying ? "⏸" : "▶"}
                </Button>
              </Tooltip>
              <Tooltip label="Replay from 0ms">
                <Button bare type="button" className="imm-bb-scrubber-btn" aria-label="Replay" onClick={handleReplay}>
                  ↺
                </Button>
              </Tooltip>
              <Tooltip label="Step back 1 frame (-16ms)">
                <Button
                  bare
                  type="button"
                  className="imm-bb-scrubber-btn"
                  aria-label="Step back 1 frame"
                  onClick={() => handleStepFrame(-16)}
                >
                  ‹
                </Button>
              </Tooltip>
              <Tooltip label="Step forward 1 frame (+16ms)">
                <Button
                  bare
                  type="button"
                  className="imm-bb-scrubber-btn"
                  aria-label="Step forward 1 frame"
                  onClick={() => handleStepFrame(16)}
                >
                  ›
                </Button>
              </Tooltip>

              <div className="imm-bb-scrubber-track-wrap">
                <input
                  ref={scrubberRangeRef}
                  type="range"
                  className="imm-bb-scrubber-range"
                  min={0}
                  max={SCRUB_END_AT}
                  step={1}
                  defaultValue={Math.round(simTRef.current)}
                  aria-label="Splash and Get Started transition timeline"
                  onPointerDown={() => {
                    scrubbingRef.current = true;
                    setScrubberPlaying(false);
                  }}
                  onPointerUp={() => {
                    scrubbingRef.current = false;
                  }}
                  onChange={(e) => {
                    const v = Number(e.target.value);
                    seekFnRef.current?.(v, true);
                  }}
                />
                <div className="imm-bb-scrubber-markers">
                  {SCRUB_MARKERS.map((m) => (
                    <Tooltip key={m.label} /* tooltip-allow: adds the marker's time */ label={`${m.label} (${m.t}ms)`}>
                      <Button
                        bare
                        type="button"
                        className="imm-bb-scrubber-mark"
                        style={{ left: `${((m.t / SCRUB_END_AT) * 100).toFixed(2)}%` }}
                        onClick={() => handleScrubTo(m.t)}
                      >
                        {m.label}
                      </Button>
                    </Tooltip>
                  ))}
                </div>
              </div>

              <span ref={scrubberTimeRef} className="imm-bb-scrubber-time">
                {String(Math.round(simTRef.current)).padStart(4, "0")}ms
              </span>

              <div className="imm-bb-scrubber-speeds">
                {PLAYBACK_SPEEDS.map((spd) => (
                  <Button
                    bare
                    key={spd}
                    type="button"
                    className="imm-bb-scrubber-spd"
                    data-active={scrubberSpeed === spd}
                    onClick={() => setScrubberSpeed(spd)}
                  >
                    {spd}×
                  </Button>
                ))}
              </div>

              <Tooltip label="Hide scrubber">
                <Button
                  bare
                  type="button"
                  className="imm-bb-scrubber-btn"
                  aria-label="Hide scrubber"
                  onClick={() => setScrubberOpen(false)}
                >
                  ×
                </Button>
              </Tooltip>
            </div>
          </div>
        ) : (
          <Button bare type="button" className="imm-bb-scrubber-pill" onClick={() => setScrubberOpen(true)}>
            Scrub
          </Button>
        ))}

      <canvas ref={canvasRef} className="imm-bb-canvas" aria-hidden="true" />
    </div>
  );
}
