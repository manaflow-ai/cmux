"use client";

import { useCallback, useEffect, useRef, useState, type RefObject } from "react";
import type { DemoBackgroundId } from "./command-palette";
import { TOUR_SWITCH_MODEL, type ProviderId, type ReasoningLevel } from "./interactive-data";
import { TOUR_CHIEF_PROMPT } from "./tour-helpers";
import {
  CAMERA_REST,
  INITIAL_CURSOR,
  computeTourCamera,
  measureTourTarget,
  type TourCamera,
  type TourCursorState,
} from "./tour-cursor";

export type TourStatus = "idle" | "playing" | "paused" | "finished";

export type TourChapter = {
  id: string;
  label: string;
  caption: string;
};

export const TOUR_CHAPTERS: TourChapter[] = [
  {
    id: "chief",
    label: "Chief",
    caption: "Message Chief to spin up a GPT-6.3 Astra agent in a new workspace",
  },
  {
    id: "models",
    label: "Workspaces & models",
    caption: "Create a workspace (⌘N) and switch models across providers",
  },
  {
    id: "tabs",
    label: "Tabs, browser & terminal",
    caption: "Add tabs (⌘T), open Chromium, and split Ghostty panes (⌘D)",
  },
  {
    id: "drag",
    label: "Drag panes",
    caption: "Drag any tab across panes to split or rearrange your layout",
  },
  {
    id: "palette",
    label: "Palette & background",
    caption: "Jump anywhere with Command Palette (⌘⇧P) and Set Background",
  },
];

export type TourDriver = {
  seedStateForChapter: (chapterIdx: number) => void;
  selectChief: () => void;
  setChiefDraft: (text: string) => void;
  sendChiefTourMessage: (text: string) => void;
  setChiefTyping: (typing: boolean) => void;
  deliverChiefSpawn: () => void;
  openSpawnedWorkspace: () => void;
  createTourWorkspace: () => void;
  openModelPicker: () => void;
  setTourProvider: (provider: ProviderId | null) => void;
  pickModel: (modelId: string) => void;
  pickReasoning: (reasoning: ReasoningLevel) => void;
  setNewTabInput: (text: string | null) => void;
  setTourOmnibarOpen: (open: boolean) => void;
  setTourOmnibarInput: (text: string | null) => void;
  submitNewTabPrompt: (text: string) => void;
  addNewTabInActivePane: () => void;
  quickOpenBrowser: () => void;
  splitTerminalRight: () => void;
  setTourTerminalCommand: (cmd: string) => void;
  commitTourTerminalCommand: () => void;
  previewDragAt: (x: number, y: number, showDropTop: boolean) => void;
  commitDragTopRight: () => void;
  clearTourTransient: () => void;
  openPalette: (query: string) => void;
  openBackgroundPicker: () => void;
  previewBackground: (id: DemoBackgroundId | null, selIdx?: number) => void;
  selectBackground: (id: DemoBackgroundId) => void;
  completeAuditTurn: () => void;
};

type StepCtx = {
  alive: () => boolean;
  reducedMotion: boolean;
  sleep: (ms: number) => Promise<boolean>;
  focus: (cx: number, cy: number, zoom: number) => void;
  resetCamera: () => void;
  moveToPoint: (x: number, y: number, durationMs?: number) => Promise<boolean>;
  moveToTarget: (
    selector: string,
    fallback: [number, number],
    opts?: { fx?: number; fy?: number; durationMs?: number },
  ) => Promise<{ x: number; y: number } | null>;
  clickAt: (
    selector: string,
    fallback: [number, number],
    action: () => void,
    opts?: { fx?: number; fy?: number; durationMs?: number },
  ) => Promise<boolean>;
  typeText: (text: string, setVal: (s: string) => void, charMs?: number) => Promise<boolean>;
  setChapter: (idx: number) => void;
  driver: TourDriver;
};

async function runChiefChapter(ctx: StepCtx): Promise<boolean> {
  ctx.setChapter(0);
  if (!(await ctx.sleep(360))) return false;
  if (
    !(await ctx.clickAt("[data-tour='sb-chief']", [113, 59], () => ctx.driver.selectChief(), {
      durationMs: 520,
    }))
  ) {
    return false;
  }
  if (!(await ctx.sleep(340))) return false;
  // Bottom-right corner at 1.24x: the view starts just past the 227px
  // sidebar and keeps Chief's whole composer row (228-1180, 664-710) with
  // its icons on screen.
  ctx.focus(1180, 710, 1.24);
  if (!(await ctx.sleep(360))) return false;

  if (
    !(await ctx.clickAt("[data-tour='chief-input']", [520, 676], () => {}, {
      fx: 0.25,
      durationMs: 420,
    }))
  ) {
    return false;
  }

  const prompt = TOUR_CHIEF_PROMPT;
  if (!(await ctx.typeText(prompt, (s) => ctx.driver.setChiefDraft(s), 26))) return false;
  if (!(await ctx.sleep(220))) return false;

  if (
    !(await ctx.clickAt(
      "[data-tour='chief-send']",
      [1105, 676],
      () => {
        ctx.driver.sendChiefTourMessage(prompt);
        ctx.driver.setChiefTyping(true);
      },
      { durationMs: 320 },
    ))
  ) {
    return false;
  }
  if (!(await ctx.sleep(1050))) return false;

  ctx.driver.deliverChiefSpawn();
  if (!(await ctx.sleep(820))) return false;
  if (
    !(await ctx.clickAt(
      "[data-tour='chief-link-recent-merged-prs']",
      [485, 626],
      () => ctx.driver.openSpawnedWorkspace(),
      { durationMs: 500 },
    ))
  ) {
    return false;
  }
  ctx.resetCamera();
  return ctx.sleep(1650);
}

async function runModelsChapter(ctx: StepCtx): Promise<boolean> {
  ctx.setChapter(1);
  if (
    !(await ctx.clickAt(
      "[data-tour='sb-plus']",
      [207, 21],
      () => ctx.driver.createTourWorkspace(),
      { durationMs: 540 },
    ))
  ) {
    return false;
  }
  if (!(await ctx.sleep(420))) return false;
  ctx.focus(688, 395, 1.3);
  if (!(await ctx.sleep(420))) return false;

  if (
    !(await ctx.clickAt(
      "[data-tour='nt-model-btn']",
      [818, 360],
      () => ctx.driver.openModelPicker(),
      { durationMs: 460 },
    ))
  ) {
    return false;
  }
  if (!(await ctx.sleep(360))) return false;

  if (
    !(await ctx.clickAt(
      "[data-tour='mp-provider-claude']",
      [500, 488],
      () => ctx.driver.setTourProvider(TOUR_SWITCH_MODEL.provider),
      { durationMs: 420 },
    ))
  ) {
    return false;
  }
  if (!(await ctx.sleep(280))) return false;

  if (
    !(await ctx.clickAt(
      `[data-tour='mp-model-${TOUR_SWITCH_MODEL.id}']`,
      [624, 440],
      () => ctx.driver.pickModel(TOUR_SWITCH_MODEL.id),
      { durationMs: 360 },
    ))
  ) {
    return false;
  }
  if (!(await ctx.sleep(260))) return false;

  if (
    !(await ctx.clickAt(
      "[data-tour='mp-reason-high']",
      [805, 492],
      () => ctx.driver.pickReasoning("High"),
      { durationMs: 360 },
    ))
  ) {
    return false;
  }
  if (!(await ctx.sleep(380))) return false;

  if (
    !(await ctx.clickAt("[data-tour='nt-input']", [560, 322], () => {}, {
      fx: 0.25,
      durationMs: 360,
    }))
  ) {
    return false;
  }

  const prompt = "Audit webhook retries and verify backoff caps";
  if (!(await ctx.typeText(prompt, (s) => ctx.driver.setNewTabInput(s), 24))) return false;
  if (!(await ctx.sleep(220))) return false;

  if (
    !(await ctx.clickAt(
      "[data-tour='nt-send']",
      [938, 360],
      () => {
        ctx.driver.setNewTabInput(null);
        ctx.driver.submitNewTabPrompt(prompt);
      },
      { durationMs: 300 },
    ))
  ) {
    return false;
  }
  ctx.resetCamera();
  return ctx.sleep(850);
}

async function runTabsChapter(ctx: StepCtx): Promise<boolean> {
  ctx.setChapter(2);
  if (
    !(await ctx.clickAt(
      "[data-tour='pane-plus']",
      [410, 18],
      () => ctx.driver.addNewTabInActivePane(),
      { durationMs: 460 },
    ))
  ) {
    return false;
  }
  if (!(await ctx.sleep(360))) return false;

  ctx.focus(580, 210, 1.16);
  if (!(await ctx.sleep(340))) return false;

  if (
    !(await ctx.clickAt(
      "[data-tour='nt-omnibar']",
      [520, 52],
      () => {
        ctx.driver.setTourOmnibarOpen(true);
        ctx.driver.setTourOmnibarInput("");
      },
      { fx: 0.25, durationMs: 400 },
    ))
  ) {
    return false;
  }
  if (!(await ctx.sleep(360))) return false;

  if (!(await ctx.typeText("x.com", (s) => ctx.driver.setTourOmnibarInput(s), 72))) {
    return false;
  }
  if (!(await ctx.sleep(440))) return false;

  if (
    !(await ctx.clickAt(
      "[data-tour='omni-row-x-home']",
      [520, 86],
      () => {
        ctx.driver.setTourOmnibarOpen(false);
        ctx.driver.setTourOmnibarInput(null);
        ctx.driver.quickOpenBrowser();
      },
      { fx: 0.35, durationMs: 360 },
    ))
  ) {
    return false;
  }
  ctx.resetCamera();
  if (!(await ctx.sleep(740))) return false;

  ctx.driver.splitTerminalRight();
  if (!(await ctx.sleep(420))) return false;
  if (!(await ctx.typeText("cmux welcome", (s) => ctx.driver.setTourTerminalCommand(s), 60))) {
    return false;
  }
  if (!(await ctx.sleep(240))) return false;
  ctx.driver.commitTourTerminalCommand();
  return ctx.sleep(680);
}

async function runDragChapter(ctx: StepCtx): Promise<boolean> {
  ctx.setChapter(3);
  ctx.focus(700, 260, 1.08);
  const start = await ctx.moveToTarget("[data-tour='tab-browser']", [440, 18], {
    durationMs: 500,
  });
  if (!start || !(await ctx.sleep(200))) return false;

  ctx.driver.previewDragAt(start.x, start.y, false);
  if (!(await ctx.sleep(180))) return false;

  // Drag the Home / X tab smoothly onto the top half of the right Ghostty pane for a spacious L-split.
  const midX = 640;
  const midY = 175;
  const endX = 890;
  const endY = 132;
  const frames = 24;
  for (let i = 1; i <= frames; i += 1) {
    if (!ctx.alive()) return false;
    const t = i / frames;
    const u = t < 0.5 ? 2 * t * t : 1 - (-2 * t + 2) ** 2 / 2;
    const x = (1 - u) * (1 - u) * start.x + 2 * (1 - u) * u * midX + u * u * endX;
    const y = (1 - u) * (1 - u) * start.y + 2 * (1 - u) * u * midY + u * u * endY;
    if (!(await ctx.moveToPoint(x, y, 26))) return false;
    ctx.driver.previewDragAt(x, y, u > 0.52);
  }
  if (!(await ctx.sleep(460))) return false;

  ctx.driver.commitDragTopRight();
  ctx.resetCamera();
  return ctx.sleep(1050);
}

const BG_TOUR_WALK: Array<{ id: DemoBackgroundId; idx: number; fallback: [number, number] }> = [
  { id: "monet-sunrise", idx: 2, fallback: [560, 326] },
  { id: "dahl-clouds", idx: 3, fallback: [560, 368] },
  { id: "starry-night", idx: 4, fallback: [560, 410] },
];

async function walkBackgroundOptions(ctx: StepCtx): Promise<boolean> {
  for (const stop of BG_TOUR_WALK) {
    const pt = await ctx.moveToTarget(`[data-tour='cp-bg-${stop.id}']`, stop.fallback, {
      fx: 0.48,
      durationMs: 380,
    });
    if (!pt) return false;
    ctx.driver.previewBackground(stop.id, stop.idx);
    if (!(await ctx.sleep(780))) return false;
  }
  const finalPt = await ctx.moveToTarget("[data-tour='cp-bg-bierstadt-rockies']", [560, 452], {
    fx: 0.48,
    durationMs: 380,
  });
  if (!finalPt) return false;
  ctx.driver.previewBackground("bierstadt-rockies", 5);
  if (!(await ctx.sleep(560))) return false;
  return ctx.clickAt(
    "[data-tour='cp-bg-bierstadt-rockies']",
    [560, 452],
    () => ctx.driver.selectBackground("bierstadt-rockies"),
    { fx: 0.48, durationMs: 140 },
  );
}

async function runPaletteChapter(ctx: StepCtx): Promise<boolean> {
  ctx.setChapter(4);
  if (
    !(await ctx.clickAt(
      "[data-tour='sb-search']",
      [209, 691],
      () => ctx.driver.openPalette(""),
      { durationMs: 540 },
    ))
  ) {
    return false;
  }
  if (!(await ctx.sleep(360))) return false;
  ctx.focus(590, 340, 1.16);
  if (!(await ctx.sleep(300))) return false;

  if (!(await ctx.typeText("background", (s) => ctx.driver.openPalette(s), 42))) return false;
  if (!(await ctx.sleep(340))) return false;

  if (
    !(await ctx.clickAt(
      "[data-tour='cp-row-setBackground']",
      [560, 292],
      () => ctx.driver.openBackgroundPicker(),
      { durationMs: 400 },
    ))
  ) {
    return false;
  }
  // Pull back to full frame so every wallpaper change is visible across cmux and around the palette.
  ctx.resetCamera();
  if (!(await ctx.sleep(460))) return false;

  if (!(await walkBackgroundOptions(ctx))) return false;
  if (!(await ctx.sleep(420))) return false;
  ctx.driver.completeAuditTurn();
  return ctx.sleep(1350);
}

/**
 * Interactive guided tour orchestrator: drives a real macOS cursor, character-by-character typing,
 * shortcut keycap HUD, live pane splitting/dragging, and smooth clamped Screen-Studio zoom/pan.
 */
export function useDemoTour(rigRef: RefObject<HTMLDivElement | null>, driver: TourDriver) {
  const [status, setStatus] = useState<TourStatus>("idle");
  const [chapterIdx, setChapterIdx] = useState(0);
  const [cursor, setCursor] = useState<TourCursorState>(INITIAL_CURSOR);
  const [camera, setCamera] = useState<TourCamera>(CAMERA_REST);

  const runIdRef = useRef(0);
  const pausedRef = useRef(false);
  const resumeResolversRef = useRef<(() => void)[]>([]);
  const timersRef = useRef<Set<ReturnType<typeof setTimeout>>>(new Set());
  const driverRef = useRef(driver);
  useEffect(() => {
    driverRef.current = driver;
  }, [driver]);

  const clearPendingTimers = useCallback(() => {
    for (const id of timersRef.current) clearTimeout(id);
    timersRef.current.clear();
  }, []);

  const flushResumes = useCallback(() => {
    const waiters = resumeResolversRef.current.splice(0);
    for (const resolve of waiters) resolve();
  }, []);

  const stop = useCallback(() => {
    runIdRef.current += 1;
    pausedRef.current = false;
    clearPendingTimers();
    flushResumes();
    driverRef.current.clearTourTransient();
    setCursor((prev) => ({ ...prev, visible: false, pressing: false }));
    setCamera(CAMERA_REST);
    setStatus("idle");
  }, [clearPendingTimers, flushResumes]);

  const pause = useCallback(() => {
    pausedRef.current = true;
    setStatus("paused");
  }, []);

  const resume = useCallback(() => {
    pausedRef.current = false;
    setStatus("playing");
    flushResumes();
  }, [flushResumes]);

  const start = useCallback(
    (fromChapter = 0) => {
      const myRun = ++runIdRef.current;
      pausedRef.current = false;
      clearPendingTimers();
      flushResumes();
      setStatus("playing");
      setChapterIdx(fromChapter);
      setCamera(CAMERA_REST);

      const reducedMotion =
        typeof window !== "undefined" &&
        window.matchMedia("(prefers-reduced-motion: reduce)").matches;

      const alive = () => runIdRef.current === myRun;

      const waitUnpaused = async (): Promise<boolean> => {
        if (!alive()) return false;
        while (pausedRef.current && alive()) {
          await new Promise<void>((resolve) => {
            resumeResolversRef.current.push(resolve);
          });
        }
        return alive();
      };

      const sleep = async (ms: number): Promise<boolean> => {
        if (!(await waitUnpaused())) return false;
        await new Promise<void>((resolve) => {
          const id = setTimeout(() => {
            timersRef.current.delete(id);
            resolve();
          }, ms);
          timersRef.current.add(id);
        });
        return waitUnpaused();
      };

      const focus = (cx: number, cy: number, zoom: number) => {
        if (!alive()) return;
        setCamera(reducedMotion ? CAMERA_REST : computeTourCamera(cx, cy, zoom));
      };

      const resetCamera = () => {
        if (alive()) setCamera(CAMERA_REST);
      };

      const moveToPoint = async (x: number, y: number, durationMs = 460): Promise<boolean> => {
        if (!alive()) return false;
        const dur = reducedMotion ? 80 : durationMs;
        setCursor((prev) => ({ ...prev, visible: true, x, y, durationMs: dur }));
        return sleep(dur);
      };

      const moveToTarget = async (
        selector: string,
        fallback: [number, number],
        opts?: { fx?: number; fy?: number; durationMs?: number },
      ) => {
        const pt = measureTourTarget(rigRef.current, selector, opts?.fx ?? 0.5, opts?.fy ?? 0.5) ?? {
          x: fallback[0],
          y: fallback[1],
        };
        const ok = await moveToPoint(pt.x, pt.y, opts?.durationMs ?? 480);
        return ok ? pt : null;
      };

      const clickAt = async (
        selector: string,
        fallback: [number, number],
        action: () => void,
        opts?: { fx?: number; fy?: number; durationMs?: number },
      ): Promise<boolean> => {
        const pt = await moveToTarget(selector, fallback, opts);
        if (!pt) return false;
        setCursor((prev) => ({ ...prev, pressing: true, rippleKey: prev.rippleKey + 1 }));
        if (!(await sleep(130))) return false;
        action();
        setCursor((prev) => ({ ...prev, pressing: false }));
        return sleep(140);
      };

      const typeText = async (
        text: string,
        setVal: (s: string) => void,
        charMs = 28,
      ): Promise<boolean> => {
        for (let i = 1; i <= text.length; i += 1) {
          if (!alive()) return false;
          setVal(text.slice(0, i));
          if (!(await sleep(reducedMotion ? 10 : charMs))) return false;
        }
        return alive();
      };

      const ctx: StepCtx = {
        alive,
        reducedMotion,
        sleep,
        focus,
        resetCamera,
        moveToPoint,
        moveToTarget,
        clickAt,
        typeText,
        setChapter: (idx) => {
          if (alive()) setChapterIdx(idx);
        },
        driver: driverRef.current,
      };

      const runners = [
        runChiefChapter,
        runModelsChapter,
        runTabsChapter,
        runDragChapter,
        runPaletteChapter,
      ];

      void (async () => {
        driverRef.current.seedStateForChapter(fromChapter);
        setCursor({ ...INITIAL_CURSOR, visible: true, x: 560, y: 340, durationMs: 0 });
        if (!(await sleep(120))) return;
        for (let i = fromChapter; i < runners.length; i += 1) {
          const ok = await runners[i](ctx);
          if (!ok) return;
        }
        if (!alive()) return;
        setCursor((prev) => ({ ...prev, visible: false, pressing: false }));
        setCamera(CAMERA_REST);
        setStatus("finished");
      })();
    },
    [clearPendingTimers, flushResumes, rigRef],
  );

  useEffect(
    () => () => {
      runIdRef.current += 1;
      clearPendingTimers();
      flushResumes();
    },
    [clearPendingTimers, flushResumes],
  );

  return {
    status,
    chapterIdx,
    chapter: TOUR_CHAPTERS[chapterIdx] ?? TOUR_CHAPTERS[0],
    cursor,
    camera,
    start,
    pause,
    resume,
    stop,
  };
}
