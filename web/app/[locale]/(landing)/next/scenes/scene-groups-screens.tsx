"use client";

import { useLayoutEffect, useRef } from "react";
import { TerminalGlyph } from "../live-demo/brand-marks";
import { INITIAL_WORKSPACES, type DemoWorkspace, type DiffLine } from "../live-demo/interactive-data";
import { InteractiveSidebar } from "../live-demo/interactive-sidebar";
import { Macro3DStage, useScenePlayer, type MacroCamera, type SceneSpec } from "./scene-player";

/**
 * Notification rings and the sidebar, in the real cmux NEXT window's own
 * markup: a build finishes in the pane below, that pane gets the white
 * attention ring, its workspace gets the blue dot and moves to the top of
 * the sidebar; then an agent in another workspace finishes and its
 * workspace jumps above it.
 */

type GroupsScreensFrame = {
  shot: MacroCamera;
  /** The build in the lower pane has finished (ring, dot, moved up). */
  buildDone: boolean;
  /** The background agent in "Fix rate limiter race" has finished. */
  agentDone: boolean;
};

const FLAT: MacroCamera = { scale: 1 };

export const GROUPS_SCREENS_SCENE_SPEC: SceneSpec<GroupsScreensFrame> = {
  id: "groups-screens",
  title: "Notification rings and the sidebar",
  width: 820,
  height: 640,
  staticStepIndex: 2,
  steps: [
    { id: "building", durationMs: 2600, state: { shot: FLAT, buildDone: false, agentDone: false } },
    { id: "build-done", durationMs: 2800, state: { shot: FLAT, buildDone: true, agentDone: false } },
    { id: "agent-done", durationMs: 3200, state: { shot: FLAT, buildDone: true, agentDone: true } },
  ],
};

const OWN_ID = "gs-web";
const AGENT_ID = "greeting"; // "Fix rate limiter race"
const noop = () => {};

const line = (text: string, kind: DiffLine["kind"] = "ctx"): DiffLine => ({ kind, text });

const SERVER_LINES: DiffLine[] = [
  line("$ bun run dev"),
  line("  ▲ Next.js 16.4.2 (Turbopack)"),
  line("  - Local:   http://localhost:3000", "meta"),
  line(""),
  line(" ✓ Ready in 412ms"),
  line(" GET /pricing 200 in 84ms"),
  line(" GET /api/health 200 in 3ms"),
  line(" GET /pricing 200 in 41ms"),
];

const BUILD_LINES = (done: boolean): DiffLine[] => [
  line("$ bun run build"),
  line("  compiling 214 modules", "meta"),
  line("  bundling web/app", "meta"),
  ...(done ? [line("  42 routes, 1.8 MB", "meta"), line("✓ Build finished in 38s", "add")] : []),
];

function workspaces(frame: GroupsScreensFrame): DemoWorkspace[] {
  const others = INITIAL_WORKSPACES.filter((ws) => ws.id !== "workspace-22");
  const agent = others.find((ws) => ws.id === AGENT_ID);
  const rest = others
    .filter((ws) => ws.id !== AGENT_ID)
    .map((ws) => ({ ...ws, status: undefined }));
  const own: DemoWorkspace = {
    id: OWN_ID,
    title: "Ship the pricing page",
    sidebarIcon: "terminal",
    status: frame.buildDone ? "dot" : "spinner",
    kind: "split",
    chatTabTitle: "pricing",
    browserTab: "github-pr",
    diffTitle: "git diff",
    diffLines: [],
    messages: [],
  };
  const agentRow = agent && {
    ...agent,
    status: frame.agentDone ? ("dot" as const) : ("spinner" as const),
  };
  // Latest activity first: whatever just finished moves to the top.
  const list = [...rest.slice(0, 2), ...(agentRow ? [agentRow] : []), own, ...rest.slice(2)];
  const lift = (id: string) => {
    const i = list.findIndex((ws) => ws.id === id);
    if (i > 0) list.unshift(...list.splice(i, 1));
  };
  if (frame.buildDone) lift(OWN_ID);
  if (frame.agentDone) lift(AGENT_ID);
  return list;
}

/** Rows slide to their new place when the order changes (FLIP). */
function useRowSlide(host: React.RefObject<HTMLDivElement | null>, key: string) {
  const tops = useRef(new Map<string, number>());
  useLayoutEffect(() => {
    const rows = host.current?.querySelectorAll<HTMLElement>(".cm-sb-row[data-tour]") ?? [];
    const next = new Map<string, number>();
    rows.forEach((row) => {
      const id = row.dataset.tour ?? "";
      const top = row.offsetTop;
      next.set(id, top);
      const before = tops.current.get(id);
      if (before === undefined || before === top) return;
      row.animate(
        [{ transform: `translateY(${before - top}px)` }, { transform: "none" }],
        { duration: 520, easing: "cubic-bezier(0.2, 0.8, 0.2, 1)" },
      );
    });
    tops.current = next;
  }, [host, key]);
}

function TermPane({
  title,
  lines,
  ring,
}: {
  title: string;
  lines: DiffLine[];
  ring?: boolean;
}) {
  return (
    <section className={`cm-pane cm-term-pane${ring ? " has-attention" : ""}`}>
      <div className="cm-tabbar">
        <div className="cm-tab on">
          <span className="cm-tab-icbox">
            <TerminalGlyph size={13} className="cm-tab-ic" />
          </span>
          <span className="cm-tab-title">{title}</span>
        </div>
      </div>
      <div className="cm-pane-body">
        <div className="cm-term-body">
          <div className="cm-term-lines">
            {lines.map((l, i) => (
              <div key={i} className={`cm-term-line cm-diff-${l.kind}`}>
                {l.text || " "}
              </div>
            ))}
          </div>
        </div>
      </div>
    </section>
  );
}

export function GroupsScreensScene({ label }: { label: string }) {
  const player = useScenePlayer(GROUPS_SCREENS_SCENE_SPEC);
  const frame = player.step.state;
  const hostRef = useRef<HTMLDivElement>(null);
  useRowSlide(hostRef, player.step.id);

  return (
    <Macro3DStage
      stageRef={player.stageRef}
      width={GROUPS_SCREENS_SCENE_SPEC.width}
      height={GROUPS_SCREENS_SCENE_SPEC.height}
      label={label}
      tone="dark"
      camera={frame.shot}
      paused={player.paused}
      onTogglePause={player.togglePause}
    >
      <div ref={hostRef} className="cmux-demo mc-real-host mc-gs-host" data-ready="1" inert>
        <div className="cm-window mc-real-win has-sidebar mc-gs-real-win">
          <InteractiveSidebar
            workspaces={workspaces(frame)}
            activeId={OWN_ID}
            monet={false}
            activeBrowserTab={null}
            showNewTabRow={false}
            onToggleSidebar={noop}
            onSelectChief={noop}
            onSelectWorkspace={noop}
            onOpenNewTab={noop}
            onOpenPalette={noop}
          />
          <div className="mc-gs-stack">
            <TermPane title="server" lines={SERVER_LINES} />
            <TermPane title="build" lines={BUILD_LINES(frame.buildDone)} ring={frame.buildDone} />
          </div>
        </div>
      </div>
    </Macro3DStage>
  );
}
