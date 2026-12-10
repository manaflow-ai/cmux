"use client";

import { BrowserPane } from "../live-demo/browser-pane";
import { ChatPane } from "../live-demo/chat-pane";
import { MODEL_CATALOG, type ChatMessage } from "../live-demo/interactive-data";
import { CmuxKiteCursor } from "./cmux-ui-kit";
import { AgentDrivingBadge, CmuxSiteDocs, CmuxSiteHome, SITE_DOCS_LINK } from "./cmux-site-pages";
import { Macro3DStage, useScenePlayer, type MacroCamera, type SceneSpec } from "./scene-player";
import { SceneSidebar } from "./scene-sidebar";

type Page = "loading" | "home" | "docs";

type BrowserRealFrame = {
  /** Where the macro camera looks during this step. */
  shot: MacroCamera;
  page: Page;
  tagline: string;
  sec: number;
  activity?: string;
  /** Page-relative cursor, in the browser viewport's px. */
  cursorX: number;
  cursorY: number;
  pressing: boolean;
  rippleKey: number;
};

const OPUS_MODEL = MODEL_CATALOG[0];

// A macro shot: steep and close, centered on one point of the scene so it
// stays sharp while the rest falls off into blur.
const shot = (focusX: number, focusY: number, scale: number, turn = 0): MacroCamera => ({
  perspective: 900,
  rotateX: 19,
  rotateY: -12 + turn,
  rotateZ: -7 + turn / 2,
  scale,
  focusX,
  focusY,
});


// The recording's prompt, steps and answer (public/next/browser-use.mp4).
const USER_MSG: ChatMessage = {
  id: "bu-u1",
  role: "user",
  mention: { kind: "browser-use" },
  text: "open up cmux.com and go to the docs",
};

const DOCS_LINK = SITE_DOCS_LINK;

export const BROWSER_USE_SCENE_SPEC: SceneSpec<BrowserRealFrame> = {
  id: "browser-use",
  title: "Browser Use",
  width: 1340,
  height: 500,
  staticStepIndex: 4,
  steps: [
    {
      id: "open",
      durationMs: 1100,
      state: { shot: shot(380, 111, 1.6), page: "loading", tagline: "", sec: 2, activity: "Open cmux.com in cmux browser", cursorX: 260, cursorY: 240, pressing: false, rippleKey: 0 },
    },
    {
      id: "loaded",
      durationMs: 1200,
      state: { shot: shot(760, 210, 1.26, 16), page: "home", tagline: "The terminal built for coding ag", sec: 5, activity: "Navigate to docs and verify", cursorX: 250, cursorY: 210, pressing: false, rippleKey: 0 },
    },
    {
      id: "look",
      durationMs: 1200,
      state: { shot: shot(720, 170, 1.34, 16), page: "home", tagline: "The terminal built for Claude C", sec: 9, activity: "Find the docs link on the page rather than guess", cursorX: 200, cursorY: 120, pressing: false, rippleKey: 0 },
    },
    {
      id: "hover-docs",
      durationMs: 800,
      state: { shot: shot(700, 114, 1.76, 16), page: "home", tagline: "The terminal built for coding agents", sec: 14, activity: "Click Docs link and verify page", cursorX: DOCS_LINK.x, cursorY: DOCS_LINK.y, pressing: false, rippleKey: 0 },
    },
    {
      id: "click-docs",
      durationMs: 500,
      state: { shot: shot(700, 114, 1.76, 16), page: "home", tagline: "The terminal built for coding agents", sec: 15, activity: "Click Docs link and verify page", cursorX: DOCS_LINK.x, cursorY: DOCS_LINK.y, pressing: true, rippleKey: 1 },
    },
    {
      id: "docs",
      durationMs: 1300,
      state: { shot: shot(760, 190, 1.34, 16), page: "docs", tagline: "", sec: 18, activity: "Click Docs link and verify page", cursorX: 150, cursorY: 120, pressing: false, rippleKey: 1 },
    },
    {
      id: "done",
      durationMs: 3400,
      state: { shot: shot(420, 230, 1.01, 8), page: "docs", tagline: "", sec: 22, cursorX: 150, cursorY: 120, pressing: false, rippleKey: 1 },
    },
  ],
};

function pageFor(frame: BrowserRealFrame) {
  if (frame.page === "docs") {
    return { title: "Getting Started · cmux", url: "cmux.com/docs/getting-started", content: <CmuxSiteDocs /> };
  }
  if (frame.page === "home") {
    return {
      title: "cmux · The terminal built for coding agents",
      url: "cmux.com",
      content: <CmuxSiteHome tagline={frame.tagline} />,
    };
  }
  return { title: "Opening cmux.com", url: "cmux.com", content: <div className="mc-site is-loading" /> };
}

const noop = () => {};

/**
 * 3D macro snippet using the real cmux NEXT ChatPane and BrowserPane split:
 * @Browser Use opening cmux.com and clicking through to its docs, as in the
 * recording, with the cmux kite cursor on the page.
 */
export function BrowserUseScene({ label, onEnd }: { label: string; onEnd?: () => void }) {
  const player = useScenePlayer(BROWSER_USE_SCENE_SPEC, onEnd);
  const frame = player.step.state;
  const page = pageFor(frame);
  const messages: ChatMessage[] = [
    USER_MSG,
    frame.activity
      ? {
          id: "bu-w",
          role: "assistant",
          text: "",
          workingLabel: `Working for ${frame.sec}s`,
          workingActivity: frame.activity,
        }
      : {
          id: "bu-a1",
          role: "assistant",
          workedLabel: `Worked for ${frame.sec}s`,
          text: "Opened cmux.com and clicked Docs. Getting Started is open in the browser split.",
        },
  ];

  return (
    <Macro3DStage
      stageRef={player.stageRef}
      width={BROWSER_USE_SCENE_SPEC.width}
      height={BROWSER_USE_SCENE_SPEC.height}
      label={label}
      tone="dark"
      focalPoint="52% 48%"
      camera={frame.shot}
      paused={player.paused}
      onTogglePause={player.togglePause}
    >
      <div className="cmux-demo mc-real-host mc-browser-real-host" data-ready="1" inert>
        <div className="cm-window mc-real-win has-sidebar mc-browser-real-win">
          <SceneSidebar id="bu-docs" title="Opening cmux.com docs" />
          <div className="mc-real-chat-col">
            <ChatPane
              tabTitle="Opening cmux.com docs in browser"
              messages={messages}
              selectedModel={OPUS_MODEL}
              reasoning="Low"
              fastMode={false}
              permissionMode="bypass"
              modelPickerOpen={false}
              showRightSplit
              onToggleModelPicker={noop}
              onCloseModelPicker={noop}
              onSelectModel={noop}
              onSelectReasoning={noop}
              onToggleFast={noop}
              onSelectPermission={noop}
              onSendMessage={noop}
              onResolvePermission={noop}
              onOpenNewTab={noop}
            />
          </div>
          <div className="cm-vdivider" />
          <div className="mc-real-browser-col">
            <BrowserPane
              activeTab="localhost"
              onSelectTab={noop}
              onOpenNewTab={noop}
              page={{
                ...page,
                content: (
                  <div className="mc-site-wrap">
                    {page.content}
                    {frame.activity && <AgentDrivingBadge>Browser Use is driving</AgentDrivingBadge>}
                    <CmuxKiteCursor
                      x={frame.cursorX}
                      y={frame.cursorY}
                      pressing={frame.pressing}
                      rippleKey={frame.rippleKey}
                    />
                  </div>
                ),
              }}
            />
          </div>
        </div>
      </div>
    </Macro3DStage>
  );
}
