"use client";

import { ChiefPane, type ChiefItem } from "../live-demo/chief-pane";
import { INITIAL_WORKSPACES, PRIME_DIFF_LINES, type DemoWorkspace } from "../live-demo/interactive-data";
import { InteractiveSidebar } from "../live-demo/interactive-sidebar";
import { Macro3DStage, useScenePlayer, type SceneSpec } from "./scene-player";

type ChiefRealFrame = {
  workspaces: DemoWorkspace[];
  items: ChiefItem[];
  typing: boolean;
  draft: string;
};

const BASE_WS: DemoWorkspace[] = INITIAL_WORKSPACES.filter((ws) => ws.id !== "workspace-22");

const SPAWNED_WS_WORKING: DemoWorkspace = {
  id: "fix-next-contrast",
  title: "Fix /next contrast",
  status: "spinner",
  kind: "split",
  chatTabTitle: "Fix /next contrast",
  modelId: "opus-5.5",
  reasoning: "Medium",
  browserTab: "github-pr",
  diffTitle: "git diff",
  diffLines: PRIME_DIFF_LINES,
  messages: [],
};

const SPAWNED_WS_READY: DemoWorkspace = {
  ...SPAWNED_WS_WORKING,
  status: "dot",
  glow: "unread",
};

const BASE_MESSAGES: ChiefItem[] = [
  { id: "t1", kind: "timestamp", label: "Today 5:18 PM" },
  {
    id: "u1",
    kind: "outgoing",
    text: "what landed on main today?",
    receipt: "Read 5:18 PM",
  },
  {
    id: "a1",
    kind: "incoming",
    avatar: "CH",
    hideAvatar: true,
    noTail: true,
    text: "3 PRs ready for review. All CI checks are green.",
  },
  {
    id: "a2",
    kind: "incoming",
    avatar: "CH",
    table: {
      headers: ["PR", "Merged", "Title"],
      rows: [
        ["#418", "17:12", "Fix rate limiter race in Redis pipeline"],
        ["#415", "16:28", "Idempotent Stripe webhook replay"],
        ["#412", "14:54", "Banker's rounding for VAT invoices"],
      ],
    },
  },
];

const USER_DELEGATE: ChiefItem = {
  id: "u2",
  kind: "outgoing",
  text: "send claude to tighten dark-mode contrast on /next",
  receipt: "Read 5:19 PM",
};

const CHIEF_SPAWNED: ChiefItem = {
  id: "a3",
  kind: "incoming",
  avatar: "CH",
  text: "Started Opus 5.5 in ",
  linkText: "Fix /next contrast",
  linkTargetWs: "fix-next-contrast",
  afterLink: ". Running visual checks now.",
};

const CHIEF_DONE: ChiefItem = {
  id: "a4",
  kind: "incoming",
  avatar: "CH",
  text: "Done in ",
  linkText: "Fix /next contrast",
  linkTargetWs: "fix-next-contrast",
  afterLink: ". 42/42 checks green and ready to review.",
};

export const CHIEF_SCENE_SPEC: SceneSpec<ChiefRealFrame> = {
  id: "chief",
  title: "Delegate to Chief",
  width: 1160,
  height: 500,
  staticStepIndex: 3,
  steps: [
    {
      id: "status-table",
      durationMs: 2100,
      state: {
        workspaces: BASE_WS,
        items: BASE_MESSAGES,
        typing: false,
        draft: "send claude to tighten dark-mode contrast on /next",
      },
    },
    {
      id: "typing",
      durationMs: 1100,
      state: {
        workspaces: BASE_WS,
        items: [...BASE_MESSAGES, USER_DELEGATE],
        typing: true,
        draft: "",
      },
    },
    {
      id: "spawned",
      durationMs: 2300,
      state: {
        workspaces: [SPAWNED_WS_WORKING, ...BASE_WS],
        items: [...BASE_MESSAGES, USER_DELEGATE, CHIEF_SPAWNED],
        typing: false,
        draft: "",
      },
    },
    {
      id: "done",
      durationMs: 3600,
      state: {
        workspaces: [SPAWNED_WS_READY, ...BASE_WS],
        items: [...BASE_MESSAGES, USER_DELEGATE, CHIEF_SPAWNED, CHIEF_DONE],
        typing: false,
        draft: "",
      },
    },
  ],
};

const noop = () => {};

/**
 * Flagship full-width 3D macro snippet using the real cmux NEXT InteractiveSidebar
 * and ChiefPane components from live-demo/.
 */
export function ChiefScene({ label }: { label: string }) {
  const player = useScenePlayer(CHIEF_SCENE_SPEC);
  const frame = player.step.state;

  return (
    <Macro3DStage
      stageRef={player.stageRef}
      width={CHIEF_SCENE_SPEC.width}
      height={CHIEF_SCENE_SPEC.height}
      label={label}
      tone="dark"
      focalPoint="46% 52%"
      camera={{
        perspective: 1220,
        rotateX: 15,
        rotateY: -9,
        rotateZ: -7.5,
        scale: 1.09,
        translateX: 12,
        translateY: 20,
      }}
      paused={player.paused}
      onTogglePause={player.togglePause}
    >
      <div className="cmux-demo mc-real-host mc-chief-real-host" data-ready="1" inert>
        <div className="cm-window mc-real-win mc-chief-real-win">
          <InteractiveSidebar
            workspaces={frame.workspaces}
            activeId="chief"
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
            <ChiefPane
              items={frame.items}
              typing={frame.typing}
              draft={frame.draft}
              onDraftChange={noop}
              onSendMessage={noop}
              onJumpToWorkspace={noop}
              onUserInteract={noop}
            />
          </div>
        </div>
      </div>
    </Macro3DStage>
  );
}
