"use client";

import { useLayoutEffect, useRef, useState, type RefObject } from "react";
import { ChatPane } from "../live-demo/chat-pane";
import { ChiefPane, type ChiefItem } from "../live-demo/chief-pane";
import {
  INITIAL_WORKSPACES,
  MODEL_CATALOG,
  PRIME_DIFF_LINES,
  type ChatMessage,
  type DemoWorkspace,
} from "../live-demo/interactive-data";
import { InteractiveSidebar } from "../live-demo/interactive-sidebar";
import { CmuxKiteCursor } from "./cmux-ui-kit";
import { Macro3DStage, useScenePlayer, type MacroCamera, type SceneSpec } from "./scene-player";

/**
 * The Chief recording (public/next/chief.mp4) as a scene: you type a task to
 * Chief, Chief starts Claude on it in a workspace of its own and replies with
 * a link, and the link takes you to that workspace, where Claude is already
 * working on what Chief handed it. Chief's reply follows a preference it saved
 * to memory the day before.
 */

type View = "chief" | "workspace";

type ChiefFrame = {
  shot: MacroCamera;
  view: View;
  draft: string;
  items: ChiefItem[];
  typing: boolean;
  spawned: boolean;
  /** The cursor heads for Chief's link, then clicks it. */
  cursor: "away" | "link";
  pressing: boolean;
  rippleKey: number;
  sec: number;
};

const OPUS_MODEL = MODEL_CATALOG[0];
const TASK = "send claude to make the Chief popover look native";
const WS_ID = "native-chief-popover";
const WS_TITLE = "Native Chief popover";

const BASE_WS: DemoWorkspace[] = INITIAL_WORKSPACES.filter((ws) => ws.id !== "workspace-22");

const SPAWNED_WS: DemoWorkspace = {
  id: WS_ID,
  title: WS_TITLE,
  status: "spinner",
  kind: "split",
  chatTabTitle: WS_TITLE,
  modelId: "opus-5.5",
  reasoning: "Medium",
  browserTab: "github-pr",
  diffTitle: "git diff",
  diffLines: PRIME_DIFF_LINES,
  messages: [],
};

// Yesterday you told Chief how you like to work and it saved that to its
// memory (memory.jsonl, beside person.md and instructions.md in the Chief
// home); today it follows it without being reminded.
const EARLIER: ChiefItem[] = [
  { id: "t0", kind: "timestamp", label: "Yesterday 6:02 PM" },
  {
    id: "u0",
    kind: "outgoing",
    text: "remember: open my PRs as drafts, and I review in the morning",
    receipt: "Read 6:02 PM",
  },
  { id: "m0", kind: "system", label: "Chief saved this to memory" },
  { id: "t1", kind: "timestamp", label: "Today 5:18 PM" },
  { id: "u1", kind: "outgoing", text: "what are my agents working on?", receipt: "Read 5:18 PM" },
  {
    id: "a1",
    kind: "incoming",
    avatar: "CH",
    text: "Two are running: the landing page videos and the rate limiter fix. Nothing needs you right now.",
  },
];

const ASK: ChiefItem = { id: "u2", kind: "outgoing", text: TASK, receipt: "Read 5:19 PM" };

const STARTED: ChiefItem = {
  id: "a2",
  kind: "incoming",
  avatar: "CH",
  text: "Sending Claude to make the Chief popover look native. It's working in ",
  linkText: WS_TITLE,
  linkTargetWs: WS_ID,
  afterLink: ". It'll open the PR as a draft, ready for your morning review.",
};

// Steep and close on one point; see scene-computer-use.tsx.
const shot = (focusX: number, focusY: number, scale: number, turn = 0): MacroCamera => ({
  perspective: 900,
  rotateX: 19,
  rotateY: -12 + turn,
  rotateZ: -7 + turn / 2,
  scale,
  focusX,
  focusY,
});

const COMPOSER = shot(690, 470, 1.51, 8);
const REPLY = shot(660, 420, 1.43, 8);
// Typed a few characters per frame (about 70 ms each), the way a person
// types, instead of in a handful of big jumps that read as dropped frames.
const TYPE_FRAMES = 28;
const typed = (n: number) => TASK.slice(0, Math.round((TASK.length * n) / TYPE_FRAMES));

const chiefStep = (id: string, durationMs: number, state: Partial<ChiefFrame>) => ({
  id,
  durationMs,
  state: {
    shot: COMPOSER,
    view: "chief" as View,
    draft: "",
    items: EARLIER,
    typing: false,
    spawned: false,
    cursor: "away" as const,
    pressing: false,
    rippleKey: 0,
    sec: 0,
    ...state,
  },
});

const TYPING = Array.from({ length: TYPE_FRAMES }, (_, i) =>
  chiefStep(`type-${i + 1}`, i === TYPE_FRAMES - 1 ? 700 : 70, { draft: typed(i + 1) }),
);

export const CHIEF_SCENE_SPEC: SceneSpec<ChiefFrame> = {
  id: "chief",
  title: "Delegate to Chief",
  width: 1160,
  height: 600,
  // The workspace Claude is working in, after the typing and the link.
  staticStepIndex: TYPE_FRAMES + 4,
  steps: [
    ...TYPING,
    chiefStep("sent", 1100, { items: [...EARLIER, ASK], typing: true, shot: REPLY }),
    chiefStep("started", 1500, { items: [...EARLIER, ASK, STARTED], spawned: true, shot: REPLY }),
    chiefStep("hover-link", 700, { items: [...EARLIER, ASK, STARTED], spawned: true, shot: REPLY, cursor: "link" }),
    chiefStep("click-link", 450, {
      items: [...EARLIER, ASK, STARTED],
      spawned: true,
      shot: REPLY,
      cursor: "link",
      pressing: true,
      rippleKey: 1,
    }),
    chiefStep("workspace", 3600, {
      view: "workspace",
      items: [...EARLIER, ASK, STARTED],
      spawned: true,
      shot: shot(560, 200, 1.3, 6),
      rippleKey: 1,
      sec: 4,
    }),
  ],
};

const HANDOFF: ChatMessage[] = [
  {
    id: "w-u1",
    role: "user",
    mention: { kind: "chat", label: "Chief" },
    text: "Make the Chief popover look native: macOS popover material, system type, native rows for Harness, Model and Effort. Screenshot attached. Open it as a draft PR when it's green; it gets reviewed in the morning.",
  },
];

const noop = () => {};

/** Where Chief's link sits in the window, so the cursor can go click it. */
function useLinkPoint(hostRef: RefObject<HTMLDivElement | null>, deps: unknown[]) {
  const [point, setPoint] = useState({ x: 700, y: 420 });
  useLayoutEffect(() => {
    const host = hostRef.current;
    const link = host?.querySelector<HTMLElement>(".cm-chief-link");
    const win = host?.querySelector<HTMLElement>(".cm-window");
    if (!link || !win) return;
    let x = link.offsetWidth / 2;
    let y = link.offsetHeight / 2;
    let node: HTMLElement | null = link;
    while (node && node !== win) {
      x += node.offsetLeft;
      y += node.offsetTop;
      node = node.offsetParent as HTMLElement | null;
    }
    setPoint({ x: Math.round(x), y: Math.round(y) });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, deps);
  return point;
}

export function ChiefScene({ label }: { label: string }) {
  const player = useScenePlayer(CHIEF_SCENE_SPEC);
  const frame = player.step.state;
  const hostRef = useRef<HTMLDivElement>(null);
  const link = useLinkPoint(hostRef, [frame.items.length, frame.view]);
  const workspaces = frame.spawned ? [SPAWNED_WS, ...BASE_WS] : BASE_WS;

  const handoff: ChatMessage[] = [
    ...HANDOFF,
    {
      id: "w-a1",
      role: "assistant",
      text: "",
      workingLabel: `Working for ${frame.sec}s`,
      workingActivity: "Locate repo, fetch base, view issue",
    },
  ];

  return (
    <Macro3DStage
      stageRef={player.stageRef}
      width={CHIEF_SCENE_SPEC.width}
      height={CHIEF_SCENE_SPEC.height}
      label={label}
      tone="dark"
      camera={frame.shot}
      paused={player.paused}
      onTogglePause={player.togglePause}
    >
      <div ref={hostRef} className="cmux-demo mc-real-host mc-chief-real-host" data-ready="1" inert>
        <div className="cm-window mc-real-win mc-chief-real-win">
          <InteractiveSidebar
            workspaces={workspaces}
            activeId={frame.view === "workspace" ? WS_ID : "chief"}
            monet={false}
            activeBrowserTab={null}
            showNewTabRow={false}
            onToggleSidebar={noop}
            onSelectChief={noop}
            onSelectWorkspace={noop}
            onOpenNewTab={noop}
            onOpenPalette={noop}
          />
          <div className="mc-real-chief-pane">
            {frame.view === "chief" ? (
              <ChiefPane
                items={frame.items}
                typing={frame.typing}
                draft={frame.draft}
                onDraftChange={noop}
                onSendMessage={noop}
                onJumpToWorkspace={noop}
                onUserInteract={noop}
              />
            ) : (
              <ChatPane
                tabTitle={WS_TITLE}
                messages={handoff}
                selectedModel={OPUS_MODEL}
                reasoning="Medium"
                fastMode={false}
                permissionMode="bypass"
                modelPickerOpen={false}
                showRightSplit={false}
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
            )}
          </div>
          {frame.view === "chief" && frame.spawned && (
            <CmuxKiteCursor
              x={frame.cursor === "link" ? link.x : link.x + 160}
              y={frame.cursor === "link" ? link.y : link.y + 110}
              z={24}
              pressing={frame.pressing}
              rippleKey={frame.rippleKey}
            />
          )}
        </div>
      </div>
    </Macro3DStage>
  );
}
