"use client";

import React, { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  ImmersiveOnboardingUI,
  type ImmersiveImporterPayload,
  type ImmersivePayload,
} from "./ImmersiveOnboardingUI";
import { StudioBackdrop } from "./StudioBackdrop";
import { SimulatedCmuxWindow } from "./SimulatedCmuxWindow";
import { soundEngine, type OnboardingSoundCue } from "./soundEngine";
import { AGENT_ICON_DATA_URIS, BROWSER_ICON_DATA_URIS } from "./BrandIcons";
import type {
  DemoRect,
  SimWindowState,
  SimulatedWindowHandle,
  WorkspaceId,
} from "./types";
import { CMUX_NEXT_DOWNLOAD_PATH } from "@/app/lib/nightly-downloads";

const STAGE_IDS = [
  "splash",
  "tour",
  "agents",
  "permissions",
  "importData",
  "makeYours",
  "welcome",
] as const;

const SHORTCUT_ORDER = [
  "splitRight",
  "openBrowser",
  "visitWebsite",
  "splitDown",
  "newSurface",
] as const;

const TOUR_COPY: Record<number, { title: string; subtitle: string }> = {
  1: {
    title: "Watch your agent work.",
    subtitle:
      "Live thinking, tool calls, inline diffs, and streaming answers inside one focused workspace.",
  },
  2: {
    title: "Build your workspace with shortcuts.",
    subtitle:
      "Press ⌘D to split right, ⇧⌘L for a browser, ⇧⌘D to split down, then ⌃` for a terminal.",
  },
  3: {
    title: "Browser Use & Computer Use.",
    subtitle:
      "Mention @browser-use for the built-in browser and @computer-use to drive any native Mac app.",
  },
  4: {
    title: "Get notified when an agent finishes.",
    subtitle:
      "Background workspaces ping you when a task completes. Click checkout-api or press ⇧⌘U to view its finished reply.",
  },
};

function shortcutNudgeText(activeId: string | null): string | null {
  switch (activeId) {
    case "splitRight":
      return "Press ⌘D to split right";
    case "openBrowser":
      return "Press ⇧⌘L to open the browser";
    case "visitWebsite":
      return "Type any URL and press Enter";
    case "splitDown":
      return "Press ⇧⌘D to split down";
    case "newSurface":
      return "Press ⌃` to open a terminal";
    default:
      return null;
  }
}

const INITIAL_AGENTS: ImmersivePayload["agents"] = [
  {
    id: "claude",
    name: "Claude Code",
    installed: true,
    signedIn: true,
    icon: AGENT_ICON_DATA_URIS.claude,
  },
  {
    id: "codex",
    name: "Codex",
    installed: true,
    signedIn: false,
    icon: AGENT_ICON_DATA_URIS.codex,
  },
  {
    id: "copilot",
    name: "GitHub Copilot",
    installed: false,
    signedIn: false,
    icon: AGENT_ICON_DATA_URIS.copilot,
  },
  {
    id: "opencode",
    name: "OpenCode",
    installed: false,
    signedIn: false,
    icon: AGENT_ICON_DATA_URIS.opencode,
  },
];

const INITIAL_IMPORTER: ImmersiveImporterPayload = {
  phase: "ready",
  editable: true,
  targetChoices: [{ id: "default", name: "Default" }],
  targetFixed: true,
  kindChoices: [
    "bookmarks",
    "history",
    "openTabs",
    "extensions",
    "cookies",
    "searchEngines",
    "passwords",
  ],
  kinds: ["bookmarks", "history", "openTabs", "extensions", "cookies"],
  keepsHistoryInSync: true,
  offersPasswordCSV: false,
  summary: null,
  rows: [
    {
      kind: "profile",
      id: "chrome-work",
      browser: "chrome",
      browserName: "Google Chrome",
      profileName: "Work",
      icon: { src: BROWSER_ICON_DATA_URIS.chrome, template: false },
      checked: true,
      state: { kind: "idle" },
    },
    {
      kind: "profile",
      id: "arc-default",
      browser: "arc",
      browserName: "Arc",
      profileName: "Default",
      icon: { src: BROWSER_ICON_DATA_URIS.arc, template: false },
      checked: true,
      state: { kind: "idle" },
    },
    {
      kind: "profile",
      id: "safari-personal",
      browser: "safari",
      browserName: "Safari",
      profileName: "Personal",
      icon: { src: BROWSER_ICON_DATA_URIS.safari, template: false },
      checked: false,
      state: { kind: "idle" },
    },
    {
      kind: "profile",
      id: "brave-default",
      browser: "brave",
      browserName: "Brave",
      profileName: "Default",
      icon: { src: BROWSER_ICON_DATA_URIS.brave, template: false },
      checked: false,
      state: { kind: "idle" },
    },
  ],
};

const CURATED_BACKGROUNDS: ImmersivePayload["backgrounds"] = [
  { id: null, name: "None", preview: null },
  {
    id: "dahl-dresden-moonlight",
    name: "Dresden by Moonlight",
    preview: "/onboarding/backdrops/dahl-dresden-moonlight.avif",
  },
  {
    id: "roerich-himalayas",
    name: "Himalayas",
    preview: "/onboarding/backdrops/roerich-himalayas.avif",
  },
  {
    id: "van-gogh-starry-night",
    name: "The Starry Night",
    preview: "/onboarding/backdrops/van-gogh-starry-night.avif",
  },
  {
    id: "friedrich-forest-moonlight",
    name: "Forest in Moonlight",
    preview: "/onboarding/backdrops/friedrich-forest-moonlight.avif",
  },
  {
    id: "el-greco-view-of-toledo",
    name: "View of Toledo",
    preview: "/onboarding/backdrops/el-greco-view-of-toledo.avif",
  },
];

const DENSITIES: ImmersivePayload["densities"] = [
  { id: "compact", name: "Compact" },
  { id: "cozy", name: "Standard" },
  { id: "comfortable", name: "Comfortable" },
];

function computeStageGeometry(vw: number, vh: number): {
  showcaseRect: DemoRect;
  splashWindowRect: DemoRect;
} {
  const safeTop = 24;
  const safeBottom = 20;
  const sideMargin = Math.max(24, Math.min(72, Math.round(vw * 0.055)));
  const maxShowW = Math.min(1160, Math.max(320, vw - sideMargin * 2));
  const topReserved = Math.min(144, Math.max(110, Math.round(vh * 0.16)));
  const bottomReserved = Math.min(136, Math.max(106, Math.round(vh * 0.15)));
  const maxShowH = Math.min(648, Math.max(290, vh - topReserved - bottomReserved));

  const showW = Math.round(maxShowW);
  const showH = Math.round(maxShowH);
  const showX = Math.round((vw - showW) / 2);
  const showY = Math.round(
    topReserved + Math.max(0, (vh - topReserved - bottomReserved - showH) * 0.45),
  );

  // Reserve clean top header space (icon+wordmark+tagline: win.y >= 178 so 54px icon sits >= 27px from top)
  // and clean bottom CTA+dots clearance (win.y + win.height <= vh - 134 so Get Started floats 28px below window).
  const splashTopMin = Math.max(178, safeTop + 154);
  const splashBottomReserve = safeBottom + 118;
  const availSplashH = Math.max(220, vh - splashTopMin - splashBottomReserve);
  const scaleByH = availSplashH / Math.max(1, showH);
  const splashScale = Math.min(0.835, Math.max(0.56, scaleByH));
  const swW = Math.round(showW * splashScale);
  const swH = Math.round(showH * splashScale);
  const swX = Math.round((vw - swW) / 2);
  const swY = Math.round(splashTopMin + Math.max(0, (availSplashH - swH) * 0.42));

  return {
    showcaseRect: { x: showX, y: showY, width: showW, height: showH },
    splashWindowRect: { x: swX, y: swY, width: swW, height: swH },
  };
}

function makeInitialSimState(): SimWindowState {
  return {
    visible: false,
    mode: "splash",
    activeWorkspace: "webapp",
    beat1Phase: "idle",
    beat1ComposerText: "",
    beat1StreamProgress: 0,
    splitRightOpen: false,
    browserOpen: false,
    browserUrl: "cmux.com",
    browserInput: "cmux.com",
    browserVisited: false,
    splitDownOpen: false,
    terminalOpen: false,
    beat3Phase: "idle",
    beat3ComposerText: "",
    beat3MentionOpen: null,
    beat3MentionTag: null,
    cursor: { visible: false, x: 400, y: 240, clickNonce: 0, durationMs: 0 },
    calc: { visible: false, expression: "", display: "0", pressedKey: null, activeOp: null },
    checkoutNotified: false,
    checkoutRingShakeId: 0,
    shortcutHud: null,
  };
}

export interface ImmersiveOnboardingWebProps {
  fullscreen?: boolean;
  onExit?: () => void;
  initialStageIndex?: number;
  showDevScrubber?: boolean;
}

export function ImmersiveOnboardingWeb({
  fullscreen = true,
  onExit,
  initialStageIndex = 0,
  showDevScrubber = false,
}: ImmersiveOnboardingWebProps) {
  const containerRef = useRef<HTMLDivElement | null>(null);
  const simWindowRef = useRef<SimulatedWindowHandle | null>(null);
  const [viewport, setViewport] = useState({ w: 1280, h: 800 });

  const [stageIndex, setStageIndex] = useState(
    Math.max(0, Math.min(6, initialStageIndex)),
  );
  const [beat, setBeat] = useState(1);
  const [isExpandingFromSplash, setIsExpandingFromSplash] = useState(false);
  const [auroraMix, setAuroraMix] = useState(initialStageIndex === 0 ? 0 : 1);
  const [isMuted, setIsMuted] = useState(false);
  const [showDevBar, setShowDevBar] = useState(showDevScrubber);
  const [splashReplayNonce, setSplashReplayNonce] = useState(0);
  const [finaleDone, setFinaleDone] = useState(false);

  // Tour beat gating state
  const [completedShortcuts, setCompletedShortcuts] = useState<string[]>([]);
  const [nudgeToken, setNudgeToken] = useState(0);
  const [nudgeMessage, setNudgeMessage] = useState<string | null>(null);
  const [beat3Complete, setBeat3Complete] = useState(false);
  const [jumpedBack, setJumpedBack] = useState(false);

  // Stage 2: Agents
  const [agents, setAgents] = useState(INITIAL_AGENTS);
  const [launchAtLogin, setLaunchAtLogin] = useState(true);

  // Stage 3: Permissions
  const [accessibilityGranted, setAccessibilityGranted] = useState(false);
  const [screenRecordingGranted, setScreenRecordingGranted] = useState(false);

  // Stage 4: Import
  const [importer, setImporter] = useState<ImmersiveImporterPayload>(INITIAL_IMPORTER);

  // Stage 5: Make Yours
  const [workStyle, setWorkStyle] = useState<"gui" | "terminal">("gui");
  const [density, setDensity] = useState<string>("cozy");
  const [textSize, setTextSize] = useState<number | null>(null);
  const [background, setBackground] = useState<string | null>(null);

  // Simulated cmux macOS window
  const [sim, setSim] = useState<SimWindowState>(() => {
    const base = makeInitialSimState();
    if (initialStageIndex === 1 || initialStageIndex === 5) {
      base.visible = true;
      base.mode = initialStageIndex === 5 ? "makeYours" : "tour";
    }
    return base;
  });

  const timersRef = useRef<number[]>([]);
  const clearTimers = useCallback(() => {
    for (const id of timersRef.current) window.clearTimeout(id);
    timersRef.current = [];
  }, []);

  const schedule = useCallback((ms: number, fn: () => void) => {
    const id = window.setTimeout(fn, ms);
    timersRef.current.push(id);
    return id;
  }, []);

  useEffect(() => {
    const updateSize = () => {
      const el = containerRef.current;
      if (fullscreen) {
        setViewport({ w: window.innerWidth, h: window.innerHeight });
      } else if (el) {
        const rect = el.getBoundingClientRect();
        if (rect.width > 100 && rect.height > 100) {
          setViewport({ w: Math.round(rect.width), h: Math.round(rect.height) });
        }
      }
    };
    updateSize();
    window.addEventListener("resize", updateSize);
    const ro = typeof ResizeObserver !== "undefined" ? new ResizeObserver(updateSize) : null;
    if (ro && containerRef.current) ro.observe(containerRef.current);
    return () => {
      window.removeEventListener("resize", updateSize);
      ro?.disconnect();
    };
  }, [fullscreen]);

  useEffect(() => {
    void soundEngine.preload();
    const onGesture = () => {
      void soundEngine.unlock();
    };
    window.addEventListener("pointerdown", onGesture, { passive: true });
    window.addEventListener("keydown", onGesture, { passive: true });
    return () => {
      window.removeEventListener("pointerdown", onGesture);
      window.removeEventListener("keydown", onGesture);
      clearTimers();
      soundEngine.stopLongSamples();
    };
  }, [clearTimers]);

  const playCue = useCallback((cue: OnboardingSoundCue) => {
    soundEngine.play(cue);
  }, []);

  const flashShortcutHud = useCallback((keys: string, label: string) => {
    setSim((prev) => ({
      ...prev,
      shortcutHud: { keys, label, id: Date.now() + Math.random() },
    }));
  }, []);

  // ── Choreographed Tour Beats ────────────────────────────────────────────────
  const startBeat1 = useCallback(() => {
    clearTimers();
    setSim((prev) => ({
      ...prev,
      visible: true,
      mode: "tour",
      activeWorkspace: "webapp",
      beat1Phase: "new-tab",
      beat1ComposerText: "",
      beat1StreamProgress: 0,
      splitRightOpen: false,
      browserOpen: false,
      browserVisited: false,
      splitDownOpen: false,
      terminalOpen: false,
      beat3Phase: "idle",
      beat3ComposerText: "",
      beat3MentionOpen: null,
      beat3MentionTag: null,
      cursor: { visible: false, x: 400, y: 240, clickNonce: 0, durationMs: 0 },
      calc: { visible: false, expression: "", display: "0", pressedKey: null, activeOp: null },
      checkoutNotified: false,
    }));

    const prompt = "Add dark mode support across the dashboard and verify contrast in the live browser.";

    schedule(260, () => {
      flashShortcutHud("⌘ N", "New Workspace");
      playCue("tourBeat1");
    });

    schedule(520, () => {
      setSim((p) => ({ ...p, beat1Phase: "typing", beat1ComposerText: "" }));
      const steps = 24;
      for (let i = 1; i <= steps; i++) {
        schedule(i * 34, () => {
          setSim((p) => ({
            ...p,
            beat1ComposerText: prompt.slice(0, Math.round((prompt.length * i) / steps)),
          }));
          if (i % 3 === 1) playCue("keystroke");
        });
      }
    });

    const submitAt = 520 + 24 * 34 + 140;
    schedule(submitAt, () => {
      playCue("keyReturn");
      setSim((p) => ({ ...p, beat1Phase: "submitted" }));
    });
    schedule(submitAt + 320, () => setSim((p) => ({ ...p, beat1Phase: "thinking" })));
    schedule(submitAt + 820, () => setSim((p) => ({ ...p, beat1Phase: "read-theme" })));
    schedule(submitAt + 1320, () => setSim((p) => ({ ...p, beat1Phase: "edit-theme" })));
    schedule(submitAt + 1860, () => setSim((p) => ({ ...p, beat1Phase: "edit-header" })));
    schedule(submitAt + 2380, () => setSim((p) => ({ ...p, beat1Phase: "run-tests" })));
    schedule(submitAt + 2920, () => setSim((p) => ({ ...p, beat1Phase: "worked" })));

    const streamStart = submitAt + 3100;
    const totalStreamSteps = 16;
    for (let s = 1; s <= totalStreamSteps; s++) {
      schedule(streamStart + s * 44, () => {
        setSim((p) => ({
          ...p,
          beat1Phase: s === totalStreamSteps ? "done" : "streaming",
          beat1StreamProgress: s / totalStreamSteps,
        }));
      });
    }

    schedule(streamStart + totalStreamSteps * 44 + 200, () => playCue("notification"));
    schedule(streamStart + totalStreamSteps * 44 + 1100, () => {
      setBeat(2);
      playCue("tourBeat2");
    });
  }, [clearTimers, flashShortcutHud, playCue, schedule]);

  const startBeat2 = useCallback(() => {
    clearTimers();
    setCompletedShortcuts([]);
    setNudgeMessage(null);
    setSim((prev) => ({
      ...prev,
      visible: true,
      mode: "tour",
      activeWorkspace: "webapp",
      beat1Phase: "done",
      beat1StreamProgress: 1,
      splitRightOpen: false,
      browserOpen: false,
      browserInput: "cmux.com",
      browserUrl: "cmux.com",
      browserVisited: false,
      splitDownOpen: false,
      terminalOpen: false,
      beat3Phase: "idle",
      cursor: { visible: false, x: 400, y: 240, clickNonce: 0, durationMs: 0 },
      calc: { visible: false, expression: "", display: "0", pressedKey: null, activeOp: null },
      checkoutNotified: false,
    }));
  }, [clearTimers]);

  const startBeat3 = useCallback(() => {
    clearTimers();
    setBeat3Complete(false);
    playCue("tourBeat3");
    setSim((prev) => ({
      ...prev,
      visible: true,
      mode: "tour",
      activeWorkspace: "webapp",
      beat1Phase: "done",
      splitRightOpen: true,
      browserOpen: true,
      browserVisited: true,
      splitDownOpen: true,
      terminalOpen: true,
      beat3Phase: "type-brow",
      beat3ComposerText: "",
      beat3MentionOpen: null,
      beat3MentionTag: null,
      cursor: { visible: false, x: 740, y: 180, clickNonce: 0, durationMs: 0 },
      calc: { visible: false, expression: "", display: "0", pressedKey: null, activeOp: null },
      checkoutNotified: false,
    }));

    // Helper: move Brand-Gradient AgentCursor to exact real pixel coordinate
    const moveCursor = (pt: { x: number; y: number } | null, durationMs: number, arcBias = 1) => {
      if (!pt) return;
      setSim((p) => ({
        ...p,
        cursor: {
          ...p.cursor,
          visible: true,
          x: pt.x,
          y: pt.y,
          durationMs,
          arcBias,
        },
      }));
    };

    const clickCursor = () => {
      playCue("mouseClick");
      setSim((p) => ({
        ...p,
        cursor: { ...p.cursor, clickNonce: p.cursor.clickNonce + 1 },
      }));
    };

    // Part 1: @browser-use driving Lucas's exact localhost:5173 iframe DOM
    const browQuery = "@brow";
    for (let i = 1; i <= browQuery.length; i++) {
      schedule(220 + i * 70, () => {
        setSim((p) => ({
          ...p,
          beat3ComposerText: browQuery.slice(0, i),
          beat3MentionOpen: i >= 2 ? "browser" : null,
        }));
        playCue("keystroke");
      });
    }

    schedule(740, () => {
      playCue("interact");
      setSim((p) => ({
        ...p,
        beat3Phase: "type-brow-prompt",
        beat3MentionOpen: null,
        beat3MentionTag: "Browser Use",
        beat3ComposerText: "",
      }));
    });

    const browPrompt = "verify dark mode and tokens on localhost:5173";
    const browSteps = 14;
    for (let i = 1; i <= browSteps; i++) {
      schedule(860 + i * 38, () => {
        setSim((p) => ({
          ...p,
          beat3ComposerText: browPrompt.slice(0, Math.round((browPrompt.length * i) / browSteps)),
        }));
        if (i % 3 === 1) playCue("keystroke");
      });
    }

    const browSendAt = 860 + browSteps * 38 + 160;
    schedule(browSendAt, () => {
      playCue("keyReturn");
      simWindowRef.current?.runWebappHook("__cuReset");
      const frame = simWindowRef.current?.getWebappFrameRect();
      const startPt = frame
        ? { x: frame.x + frame.width * 0.4, y: frame.y + frame.height * 0.42 }
        : { x: 760, y: 200 };
      setSim((p) => ({
        ...p,
        beat3Phase: "brow-working",
        beat3ComposerText: "",
        beat3MentionTag: null,
        cursor: { visible: true, x: startPt.x, y: startPt.y, clickNonce: 0, durationMs: 0 },
      }));
    });

    // Step 1: Glide to real #themeDark button & click
    schedule(browSendAt + 180, () => {
      moveCursor(simWindowRef.current?.getWebappElementPoint("themeDark") ?? null, 440, -1);
    });
    schedule(browSendAt + 640, () => {
      clickCursor();
      simWindowRef.current?.runWebappHook("__cuSelectDark");
    });

    // Step 2: Glide to real #tabTokens & click
    schedule(browSendAt + 1140, () => {
      moveCursor(simWindowRef.current?.getWebappElementPoint("tabTokens") ?? null, 420, 1);
    });
    schedule(browSendAt + 1580, () => {
      clickCursor();
      simWindowRef.current?.runWebappHook("__cuSelectTab", "tokens");
    });

    // Step 3: Glide to scroll anchor & smooth scroll down inside iframe
    schedule(browSendAt + 2000, () => {
      const frame = simWindowRef.current?.getWebappFrameRect();
      if (frame) {
        moveCursor({ x: frame.x + frame.width * 0.54, y: frame.y + frame.height * 0.44 }, 360, -1);
      }
    });
    schedule(browSendAt + 2380, () => {
      simWindowRef.current?.runWebappHook("__cuSmoothScroll", 999, 720);
    });

    // Step 4: Glide to real #rowHeader & expand
    schedule(browSendAt + 3180, () => {
      moveCursor(simWindowRef.current?.getWebappElementPoint("rowHeader") ?? null, 380, 1);
    });
    schedule(browSendAt + 3580, () => {
      clickCursor();
      simWindowRef.current?.runWebappHook("__cuExpandHeader");
    });

    // Step 5: Glide to real #rowFocus & toggle
    schedule(browSendAt + 4020, () => {
      moveCursor(simWindowRef.current?.getWebappElementPoint("rowFocus") ?? null, 340, -1);
    });
    schedule(browSendAt + 4380, () => {
      clickCursor();
      simWindowRef.current?.runWebappHook("__cuToggleFocus");
    });

    // Step 6: Glide to real #verifyBtn & approve build
    schedule(browSendAt + 4780, () => {
      moveCursor(simWindowRef.current?.getWebappElementPoint("verifyBtn") ?? null, 380, 1);
    });
    schedule(browSendAt + 5180, () => {
      clickCursor();
      simWindowRef.current?.runWebappHook("__cuPressVerify");
      setSim((p) => ({ ...p, beat3Phase: "brow-done" }));
    });

    // Part 2: @computer-use driving exact macOS Tahoe Dark Calculator (1,283 × 213 = 273,279)
    const compStart = browSendAt + 5720;
    schedule(compStart, () =>
      setSim((p) => ({
        ...p,
        beat3Phase: "type-comp",
        cursor: { ...p.cursor, visible: false },
      })),
    );

    const compQuery = "@comp";
    for (let i = 1; i <= compQuery.length; i++) {
      schedule(compStart + 140 + i * 70, () => {
        setSim((p) => ({
          ...p,
          beat3ComposerText: compQuery.slice(0, i),
          beat3MentionOpen: i >= 2 ? "computer" : null,
        }));
        playCue("keystroke");
      });
    }

    schedule(compStart + 640, () => {
      playCue("interact");
      setSim((p) => ({
        ...p,
        beat3Phase: "type-comp-prompt",
        beat3MentionOpen: null,
        beat3MentionTag: "Computer Use",
        beat3ComposerText: "",
      }));
    });

    const compPrompt = "calculate 1283 × 213 in Calculator";
    const compSteps = 11;
    for (let i = 1; i <= compSteps; i++) {
      schedule(compStart + 740 + i * 38, () => {
        setSim((p) => ({
          ...p,
          beat3ComposerText: compPrompt.slice(0, Math.round((compPrompt.length * i) / compSteps)),
        }));
        if (i % 3 === 1) playCue("keystroke");
      });
    }

    const calcOpenAt = compStart + 740 + compSteps * 38 + 180;
    schedule(calcOpenAt, () => {
      playCue("keyReturn");
      setSim((p) => ({
        ...p,
        beat3Phase: "calc-open",
        beat3ComposerText: "",
        beat3MentionTag: null,
        calc: { visible: true, expression: "", display: "0", pressedKey: null, activeOp: null },
      }));
    });

    // Exact calculation steps & timings from `OnboardingCalculatorDemoWindow.swift` lines 124–134
    const calcSteps: Array<{
      key: string;
      display: string;
      expr: string;
      op: string | null;
      glideMs: number;
      dwellMs: number;
    }> = [
      { key: "1", display: "1", expr: "", op: null, glideMs: 310, dwellMs: 110 },
      { key: "2", display: "12", expr: "", op: null, glideMs: 230, dwellMs: 105 },
      { key: "8", display: "128", expr: "", op: null, glideMs: 275, dwellMs: 110 },
      { key: "3", display: "1,283", expr: "", op: null, glideMs: 285, dwellMs: 125 },
      { key: "×", display: "1,283×", expr: "", op: "×", glideMs: 270, dwellMs: 165 },
      { key: "2", display: "1,283×2", expr: "", op: null, glideMs: 290, dwellMs: 110 },
      { key: "1", display: "1,283×21", expr: "", op: null, glideMs: 230, dwellMs: 110 },
      { key: "3", display: "1,283×213", expr: "", op: null, glideMs: 260, dwellMs: 210 },
      { key: "=", display: "273,279", expr: "1,283×213", op: null, glideMs: 280, dwellMs: 180 },
    ];

    let cursorTime = calcOpenAt + 310;
    schedule(cursorTime - 40, () => {
      const p1 = simWindowRef.current?.getCalcKeyPoint("1");
      if (p1) {
        moveCursor({ x: p1.x - 130, y: p1.y - 80 }, 0, 1);
      }
    });

    calcSteps.forEach((step, idx) => {
      const startAt = cursorTime;
      schedule(startAt, () => {
        const pt = simWindowRef.current?.getCalcKeyPoint(step.key) ?? null;
        setSim((p) => ({ ...p, beat3Phase: "calc-typing" }));
        moveCursor(pt, step.glideMs, idx % 2 === 0 ? -1 : 1);
      });
      schedule(startAt + step.glideMs, () => {
        clickCursor();
        setSim((p) => ({
          ...p,
          calc: { ...p.calc, pressedKey: step.key },
        }));
      });
      schedule(startAt + step.glideMs + 55, () => {
        setSim((p) => ({
          ...p,
          calc: {
            visible: true,
            display: step.display,
            expression: step.expr,
            pressedKey: step.key,
            activeOp: step.op,
          },
        }));
      });
      schedule(startAt + step.glideMs + 120, () => {
        setSim((p) => ({
          ...p,
          calc: { ...p.calc, pressedKey: null },
        }));
      });
      cursorTime = startAt + step.glideMs + 120 + step.dwellMs;
    });

    schedule(cursorTime + 80, () => {
      const eqPt = simWindowRef.current?.getCalcKeyPoint("=");
      if (eqPt) moveCursor({ x: eqPt.x + 32, y: eqPt.y - 22 }, 280, -1);
    });
    schedule(cursorTime + 320, () => {
      playCue("granted");
      setBeat3Complete(true);
      setSim((p) => ({
        ...p,
        beat3Phase: "calc-done",
        cursor: { ...p.cursor, visible: false },
      }));
    });
  }, [clearTimers, playCue, schedule]);

  const startBeat4 = useCallback(() => {
    clearTimers();
    setJumpedBack(false);
    setSim((prev) => ({
      ...prev,
      visible: true,
      mode: "tour",
      activeWorkspace: "webapp",
      splitRightOpen: true,
      browserOpen: true,
      browserVisited: true,
      splitDownOpen: true,
      terminalOpen: true,
      cursor: { visible: false, x: 400, y: 240, clickNonce: 0, durationMs: 0 },
      calc: { visible: false, expression: "", display: "0", pressedKey: null, activeOp: null },
      checkoutNotified: false,
    }));
    schedule(360, () => {
      playCue("notification");
      setSim((p) => ({ ...p, checkoutNotified: true }));
    });
  }, [clearTimers, playCue, schedule]);

  useEffect(() => {
    if (stageIndex !== 1) return;
    if (beat === 1) startBeat1();
    else if (beat === 2) startBeat2();
    else if (beat === 3) startBeat3();
    else if (beat === 4) startBeat4();
  }, [stageIndex, beat, startBeat1, startBeat2, startBeat3, startBeat4]);

  const nextRequiredShortcutID = useMemo(() => {
    for (const id of SHORTCUT_ORDER) {
      if (!completedShortcuts.includes(id)) return id;
    }
    return null;
  }, [completedShortcuts]);

  const completeShortcut = useCallback(
    (id: string) => {
      if (stageIndex !== 1 || beat !== 2) return;
      if (completedShortcuts.includes(id)) return;
      if (nextRequiredShortcutID && id !== nextRequiredShortcutID) {
        setNudgeToken((n) => n + 1);
        setNudgeMessage(shortcutNudgeText(nextRequiredShortcutID));
        playCue("nudge");
        return;
      }

      setNudgeMessage(null);
      const next = [...completedShortcuts, id];
      setCompletedShortcuts(next);
      playCue(next.length === SHORTCUT_ORDER.length ? "granted" : "interact");

      if (id === "splitRight") {
        flashShortcutHud("⌘ D", "Split Right");
        setSim((p) => ({ ...p, splitRightOpen: true }));
      } else if (id === "openBrowser") {
        flashShortcutHud("⇧ ⌘ L", "Open Browser");
        setSim((p) => ({ ...p, splitRightOpen: true, browserOpen: true }));
      } else if (id === "visitWebsite") {
        flashShortcutHud("↵", "Navigate");
        setSim((p) => ({ ...p, browserOpen: true, browserVisited: true }));
      } else if (id === "splitDown") {
        flashShortcutHud("⇧ ⌘ D", "Split Down");
        setSim((p) => ({ ...p, splitRightOpen: true, splitDownOpen: true }));
      } else if (id === "newSurface") {
        flashShortcutHud("⌃ `", "Open Terminal");
        setSim((p) => ({ ...p, splitRightOpen: true, splitDownOpen: true, terminalOpen: true }));
      }
    },
    [beat, completedShortcuts, flashShortcutHud, nextRequiredShortcutID, playCue, stageIndex],
  );

  const handleSelectWorkspace = useCallback(
    (ws: WorkspaceId) => {
      playCue("interact");
      setSim((p) => ({ ...p, activeWorkspace: ws }));
      if (stageIndex === 1 && beat === 4 && ws === "checkout-api") {
        setJumpedBack(true);
        setNudgeMessage(null);
        playCue("granted");
        flashShortcutHud("⇧ ⌘ U", "Jumped to checkout-api");
      }
    },
    [beat, flashShortcutHud, playCue, stageIndex],
  );

  const goToStage = useCallback(
    (idx: number, opts?: { beat?: number; sound?: OnboardingSoundCue }) => {
      clearTimers();
      soundEngine.stopLongSamples();
      const clamped = Math.max(0, Math.min(6, idx));
      setIsExpandingFromSplash(false);
      setFinaleDone(false);
      setNudgeMessage(null);
      setStageIndex(clamped);
      if (clamped === 0) {
        setAuroraMix(0);
        setSim(makeInitialSimState());
        setSplashReplayNonce((n) => n + 1);
      } else if (clamped === 1) {
        setAuroraMix(1);
        setBeat(opts?.beat ?? 1);
        setSim((p) => ({ ...p, visible: true, mode: "tour" }));
      } else if (clamped === 5) {
        setAuroraMix(1);
        setSim((p) => ({
          ...p,
          visible: true,
          mode: "makeYours",
          activeWorkspace: "webapp",
          calc: { visible: false, expression: "", display: "0", pressedKey: null, activeOp: null },
          cursor: { visible: false, x: 400, y: 240, clickNonce: 0, durationMs: 0 },
          checkoutNotified: false,
        }));
      } else {
        setAuroraMix(1);
        setSim((p) => ({
          ...p,
          visible: false,
          calc: { visible: false, expression: "", display: "0", pressedKey: null, activeOp: null },
          cursor: { visible: false, x: 400, y: 240, clickNonce: 0, durationMs: 0 },
        }));
      }
      if (opts?.sound) playCue(opts.sound);
    },
    [clearTimers, playCue],
  );

  const beginTourFromSplash = useCallback(() => {
    if (isExpandingFromSplash) return;
    void soundEngine.unlock();
    soundEngine.stopLongSamples();
    playCue("stepForward");
    setIsExpandingFromSplash(true);
    setSim((p) => ({ ...p, visible: true, mode: "splash" }));
    setAuroraMix(1);

    schedule(440, () => {
      setIsExpandingFromSplash(false);
      setStageIndex(1);
      setBeat(1);
    });
  }, [isExpandingFromSplash, playCue, schedule]);

  const send = useCallback(
    (action: string, extra: Record<string, unknown> = {}) => {
      switch (action) {
        case "playCue": {
          const cue = extra.cue as OnboardingSoundCue | undefined;
          if (cue) playCue(cue);
          return;
        }
        case "splashRevealWindow": {
          const alpha = Number(extra.alpha ?? 1);
          setSim((p) => ({ ...p, visible: alpha > 0.01, mode: "splash" }));
          return;
        }
        case "scrubSplashTransition": {
          const appVisible = Boolean(extra.appVisible);
          const scaleProgress = Number(extra.scaleProgress ?? 0);
          setSim((p) => ({ ...p, visible: appVisible }));
          setAuroraMix(scaleProgress);
          return;
        }
        case "beginTourFromSplash":
          beginTourFromSplash();
          return;
        case "goTo": {
          const idx = Number(extra.stageIndex ?? 0);
          goToStage(idx, { beat: idx === 1 ? 1 : undefined, sound: "stepForward" });
          return;
        }
        case "setBeat": {
          const b = Math.max(1, Math.min(4, Number(extra.beat ?? 1)));
          if (stageIndex !== 1) {
            goToStage(1, { beat: b, sound: "stepForward" });
          } else {
            setBeat(b);
            playCue("stepForward");
          }
          return;
        }
        case "goBack": {
          if (stageIndex === 1 && beat > 1) {
            playCue("stepBack");
            setBeat((b) => Math.max(1, b - 1));
          } else if (stageIndex > 0) {
            const prev = stageIndex - 1;
            goToStage(prev, { beat: prev === 1 ? 4 : undefined, sound: "stepBack" });
          }
          return;
        }
        case "advance": {
          const force = Boolean(extra.force);
          if (stageIndex === 0) {
            beginTourFromSplash();
            return;
          }
          if (stageIndex === 1) {
            if (beat === 1) {
              setBeat(2);
              playCue("tourBeat2");
              return;
            }
            if (beat === 2) {
              if (!force && nextRequiredShortcutID !== null) {
                setNudgeToken((n) => n + 1);
                setNudgeMessage(shortcutNudgeText(nextRequiredShortcutID));
                playCue("nudge");
                return;
              }
              setBeat(3);
              return;
            }
            if (beat === 3) {
              setBeat(4);
              playCue("tourBeat4");
              return;
            }
            if (beat === 4) {
              if (!force && !jumpedBack) {
                setNudgeToken((n) => n + 1);
                setNudgeMessage("Click checkout-api or press ⇧⌘U");
                setSim((p) => ({ ...p, checkoutRingShakeId: p.checkoutRingShakeId + 1 }));
                playCue("nudge");
                return;
              }
              goToStage(2, { sound: "stepForward" });
              return;
            }
          }
          if (stageIndex < 6) {
            goToStage(stageIndex + 1, { sound: "stepForward" });
          }
          return;
        }
        case "triggerShortcut": {
          completeShortcut(String(extra.id ?? ""));
          return;
        }
        case "nudgeContinue":
          playCue("hover");
          return;
        case "toggleMute":
          setIsMuted((prev) => {
            const next = !prev;
            soundEngine.setMuted(next);
            return next;
          });
          return;
        case "toggleDevBar":
          setShowDevBar((v) => !v);
          return;
        case "agentInstall": {
          const id = String(extra.id ?? "");
          playCue("interact");
          setAgents((prev) =>
            prev.map((a) => (a.id === id ? { ...a, installState: "installing" } : a)),
          );
          schedule(950, () => {
            playCue("granted");
            setAgents((prev) =>
              prev.map((a) => (a.id === id ? { ...a, installed: true, installState: null } : a)),
            );
          });
          return;
        }
        case "agentSignIn": {
          const id = String(extra.id ?? "");
          playCue("interact");
          schedule(600, () => {
            playCue("granted");
            setAgents((prev) =>
              prev.map((a) => (a.id === id ? { ...a, installed: true, signedIn: true } : a)),
            );
          });
          return;
        }
        case "toggleLaunchAtLogin":
          playCue("interact");
          setLaunchAtLogin((v) => !v);
          return;
        case "allowPermission": {
          const pane = String(extra.pane ?? "");
          playCue("granted");
          if (pane === "accessibility") setAccessibilityGranted(true);
          if (pane === "screenRecording") setScreenRecordingGranted(true);
          return;
        }
        case "allowNextPermission":
          if (!accessibilityGranted) {
            playCue("granted");
            setAccessibilityGranted(true);
          } else if (!screenRecordingGranted) {
            playCue("granted");
            setScreenRecordingGranted(true);
          } else {
            goToStage(4, { sound: "stepForward" });
          }
          return;
        case "importToggleProfile": {
          const id = String(extra.id ?? "");
          playCue("interact");
          setImporter((prev) => ({
            ...prev,
            rows: prev.rows.map((r) => (r.id === id ? { ...r, checked: !r.checked } : r)),
          }));
          return;
        }
        case "importToggleKind": {
          const kind = String(extra.kind ?? "");
          playCue("interact");
          setImporter((prev) => {
            const has = prev.kinds.includes(kind);
            return {
              ...prev,
              kinds: has ? prev.kinds.filter((k) => k !== kind) : [...prev.kinds, kind],
            };
          });
          return;
        }
        case "importToggleKeepInSync":
          playCue("interact");
          setImporter((prev) => ({ ...prev, keepsHistoryInSync: !prev.keepsHistoryInSync }));
          return;
        case "importStart": {
          playCue("stepForward");
          setImporter((prev) => ({
            ...prev,
            phase: "importing",
            editable: false,
            rows: prev.rows.map((r) =>
              r.checked ? { ...r, state: { kind: "importing", dataKind: "bookmarks" } } : r,
            ),
          }));
          schedule(950, () => {
            playCue("granted");
            setImporter((prev) => ({
              ...prev,
              phase: "finished",
              editable: false,
              rows: prev.rows.map((r) =>
                r.checked
                  ? {
                      ...r,
                      state: {
                        kind: "done",
                        counts: {
                          bookmarks: 84,
                          history: 412,
                          openTabs: 9,
                          extensions: 5,
                          cookies: 32,
                          passwords: 0,
                          searchEngines: 3,
                        },
                      },
                    }
                  : r,
              ),
              summary: {
                counts: {
                  bookmarks: 142,
                  history: 820,
                  openTabs: 16,
                  extensions: 8,
                  cookies: 48,
                  passwords: 0,
                  searchEngines: 4,
                },
                passwordsSkipped: 0,
                passwordsConflicts: 0,
                passwordsNotRead: false,
                someFailed: false,
              },
            }));
          });
          return;
        }
        case "setWorkStyle":
          playCue("interact");
          setWorkStyle(extra.value === "terminal" ? "terminal" : "gui");
          return;
        case "setDensity":
          playCue("interact");
          setDensity(String(extra.value ?? "cozy"));
          return;
        case "setTextSize": {
          playCue("interact");
          const pts = extra.points;
          setTextSize(typeof pts === "number" ? pts : null);
          return;
        }
        case "setBackground": {
          playCue("cardShimmer");
          const val = String(extra.value ?? "");
          setBackground(val || null);
          return;
        }
        case "resetMakeItYours":
          playCue("interact");
          setWorkStyle("gui");
          setDensity("cozy");
          setTextSize(null);
          setBackground(null);
          return;
        case "finish": {
          const completed = Boolean(extra.completed);
          if (completed) {
            setFinaleDone(true);
          } else if (onExit) {
            onExit();
          } else {
            goToStage(6, { sound: "stepForward" });
          }
          return;
        }
      }
    },
    [
      accessibilityGranted,
      beat,
      beginTourFromSplash,
      completeShortcut,
      goToStage,
      jumpedBack,
      nextRequiredShortcutID,
      onExit,
      playCue,
      schedule,
      screenRecordingGranted,
      stageIndex,
    ],
  );

  // Global keyboard shortcuts matching macOS cmux
  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      const target = e.target as HTMLElement | null;
      const inInput = Boolean(
        target && (target.tagName === "INPUT" || target.tagName === "TEXTAREA"),
      );

      if (stageIndex === 1 && beat === 2) {
        const mod = e.metaKey || e.ctrlKey;
        if (mod && !e.shiftKey && e.key.toLowerCase() === "d") {
          e.preventDefault();
          completeShortcut("splitRight");
          return;
        }
        if (mod && e.shiftKey && e.key.toLowerCase() === "l") {
          e.preventDefault();
          completeShortcut("openBrowser");
          return;
        }
        if (mod && e.shiftKey && e.key.toLowerCase() === "d") {
          e.preventDefault();
          completeShortcut("splitDown");
          return;
        }
        if (e.ctrlKey && (e.key === "`" || e.code === "Backquote")) {
          e.preventDefault();
          completeShortcut("newSurface");
          return;
        }
      }

      if (stageIndex === 1 && beat === 4) {
        const mod = e.metaKey || e.ctrlKey;
        if (mod && e.shiftKey && e.key.toLowerCase() === "u") {
          e.preventDefault();
          handleSelectWorkspace("checkout-api");
          return;
        }
      }

      if (inInput) return;

      if (e.key === "Enter" && !e.metaKey && !e.ctrlKey && !e.altKey) {
        if (stageIndex === 0 && !isExpandingFromSplash) {
          e.preventDefault();
          beginTourFromSplash();
        } else if (stageIndex === 1 && beat !== 1) {
          e.preventDefault();
          send("advance");
        } else if (stageIndex === 2 || stageIndex === 5) {
          e.preventDefault();
          send("advance");
        } else if (stageIndex === 3 && accessibilityGranted && screenRecordingGranted) {
          e.preventDefault();
          send("advance");
        } else if (stageIndex === 4) {
          e.preventDefault();
          if (importer.phase === "finished") send("advance");
          else send("importStart");
        }
      } else if (e.key === "Escape" && onExit) {
        e.preventDefault();
        onExit();
      }
    };

    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [
    accessibilityGranted,
    beat,
    beginTourFromSplash,
    completeShortcut,
    handleSelectWorkspace,
    importer.phase,
    isExpandingFromSplash,
    onExit,
    screenRecordingGranted,
    send,
    stageIndex,
  ]);

  const geometry = useMemo(
    () => computeStageGeometry(viewport.w, viewport.h),
    [viewport.w, viewport.h],
  );

  const isCurrentBeatGated =
    stageIndex === 1 &&
    ((beat === 2 && nextRequiredShortcutID !== null) ||
      (beat === 3 && !beat3Complete) ||
      (beat === 4 && !jumpedBack));

  const payload: ImmersivePayload = useMemo(
    () => ({
      immersive: true,
      surface: "overlay",
      stage: STAGE_IDS[stageIndex] ?? "splash",
      stageIndex,
      isExpandingFromSplash,
      splashRealWindowReady: true,
      splashAudioReady: true,
      beat,
      tourCounter: `${beat} / 4`,
      tourTitle: TOUR_COPY[beat]?.title ?? "",
      tourSubtitle: TOUR_COPY[beat]?.subtitle ?? "",
      tourStatusHint: null,
      tourInteractiveComplete:
        beat === 2
          ? nextRequiredShortcutID === null
          : beat === 3
            ? beat3Complete
            : beat === 4
              ? jumpedBack
              : true,
      tourAutoAdvance: beat === 1,
      isCurrentBeatGated,
      nextRequiredShortcutID,
      missingRequirementHint:
        beat === 2
          ? shortcutNudgeText(nextRequiredShortcutID)
          : beat === 4 && !jumpedBack
            ? "Click checkout-api or press ⇧⌘U"
            : null,
      nudgeToken,
      nudgeMessage,
      isMuted,
      showDevBar,
      safeInsets: { top: 24, bottom: 20, left: 24, right: 24 },
      showcaseRect: geometry.showcaseRect,
      splashWindowRect: geometry.splashWindowRect,
      splashSidebarWidth: 240,
      splashTabBarHeight: 38,
      memberName: "Lawrence",
      detectedAgentCount: agents.filter((a) => a.installed).length,
      appIcon: "/onboarding/assets/cmux-dark-icon.png",
      computerUseIcon: "/onboarding/assets/computerUseTile.png",
      splashReplayNonce,
      agentsLoaded: true,
      agents,
      launchAtLogin,
      accessibilityGranted,
      screenRecordingGranted,
      allPermissionsGranted: accessibilityGranted && screenRecordingGranted,
      importer,
      importerCanStart: importer.rows.some((r) => r.checked),
      importerFlowProgress: importer.phase === "importing" ? 0.55 : null,
      workStyle,
      density,
      densities: DENSITIES,
      textSize,
      background,
      backgrounds: CURATED_BACKGROUNDS,
      cues: [],
      completedShortcuts,
    }),
    [
      accessibilityGranted,
      agents,
      background,
      beat,
      beat3Complete,
      completedShortcuts,
      density,
      geometry.showcaseRect,
      geometry.splashWindowRect,
      importer,
      isCurrentBeatGated,
      isExpandingFromSplash,
      isMuted,
      jumpedBack,
      launchAtLogin,
      nextRequiredShortcutID,
      nudgeMessage,
      nudgeToken,
      screenRecordingGranted,
      showDevBar,
      splashReplayNonce,
      stageIndex,
      textSize,
      workStyle,
    ],
  );

  const selectedWallpaperUrl =
    stageIndex === 5
      ? CURATED_BACKGROUNDS.find((b) => b.id && b.id === background)?.preview ?? null
      : null;

  return (
    <div
      ref={containerRef}
      className={`cmux-immersive-web ${fullscreen ? "is-fullscreen" : ""} ${
        stageIndex === 1 ? "is-tour-passthrough" : ""
      }`}
    >
      {/* Layer 0: Exact SplashStudioBackdrop + Sequoia 13-Ray TourAuroraRenderer */}
      <StudioBackdrop
        auroraMix={auroraMix}
        winRect={geometry.splashWindowRect}
        wallpaperUrl={selectedWallpaperUrl}
      />

      {/* Layer 1: Pixel-Faithful Simulated cmux Window */}
      <SimulatedCmuxWindow
        ref={simWindowRef}
        state={payload}
        sim={sim}
        viewport={viewport}
        onSelectWorkspace={handleSelectWorkspace}
        onBrowserInputChange={(val) => setSim((p) => ({ ...p, browserInput: val }))}
        onBrowserSubmit={(url) => {
          setSim((p) => ({ ...p, browserUrl: url, browserInput: url, browserVisited: true }));
          completeShortcut("visitWebsite");
        }}
      />

      {/* Layer 2: Lucas's Exact Immersive Onboarding UI (All 7 stages + 4 Tour Beats) */}
      {!finaleDone && (
        <ImmersiveOnboardingUI
          state={payload}
          send={send}
          viewport={viewport}
          allowDevBar={showDevScrubber}
        />
      )}

      {/* Post-Finale Web Download / Replay Overlay */}
      {finaleDone && (
        <div className="imm-finale-complete">
          <img
            src="/onboarding/assets/cmux-dark-icon.png"
            alt="cmux"
            className="imm-finale-complete-icon"
          />
          <h2>Ready for the real thing?</h2>
          <p>
            Download cmux NEXT for macOS and run Claude Code, Codex, Browser Use, and Computer
            Use side by side.
          </p>
          <div className="imm-finale-complete-actions">
            <a
              href={CMUX_NEXT_DOWNLOAD_PATH}
              className="imm-primary-pill"
              onMouseEnter={() => playCue("hover")}
            >
              <span>Download cmux for macOS</span>
              <span className="imm-enter-cap" aria-hidden="true">
                ↓
              </span>
            </a>
            <button
              type="button"
              className="imm-skip-btn"
              onClick={() => goToStage(0, { sound: "stepForward" })}
            >
              Replay onboarding
            </button>
            {onExit && (
              <button type="button" className="imm-skip-btn" onClick={onExit}>
                Back to landing page
              </button>
            )}
          </div>
        </div>
      )}
    </div>
  );
}
