"use client";

import type { ReactNode } from "react";
import { Macro3DStage, useScenePlayer, type MacroCamera, type SceneSpec } from "./scene-player";

/**
 * Tab groups, screens and rings as the real cmux NEXT window draws them,
 * matched to the app captures in public/next (groups-dark, screens-dark,
 * rings-dark): colored workspace groups in the sidebar, Dev and Review tab
 * groups in a pane's tab bar, a ring around the pane whose build finished,
 * and the screens strip that slides the window to another screen.
 */

type GroupsScreensFrame = {
  shot: MacroCamera;
  /** 0: server screen, 1: tests screen. */
  screen: number;
  buildDone: boolean;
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

export const GROUPS_SCREENS_SCENE_SPEC: SceneSpec<GroupsScreensFrame> = {
  id: "groups-screens",
  title: "Tab groups, screens, and rings",
  width: 1180,
  height: 680,
  staticStepIndex: 2,
  steps: [
    { id: "groups", durationMs: 2600, state: { shot: shot(430, 150, 1.35), screen: 0, buildDone: false } },
    { id: "building", durationMs: 1400, state: { shot: shot(960, 200, 1.3, 12), screen: 0, buildDone: false } },
    { id: "ring", durationMs: 2200, state: { shot: shot(960, 200, 1.3, 12), screen: 0, buildDone: true } },
    { id: "sidebar-dots", durationMs: 2000, state: { shot: shot(170, 220, 1.5, -2), screen: 0, buildDone: true } },
    { id: "switch-screen", durationMs: 1600, state: { shot: shot(600, 560, 1.3, 6), screen: 1, buildDone: true } },
    { id: "tests-screen", durationMs: 2800, state: { shot: shot(520, 260, 1.25, 4), screen: 1, buildDone: true } },
  ],
};

function Icon({ d, size = 16 }: { d: string; size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
      <path d={d} stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  );
}

const ICON = {
  sidebar: "M2.5 3.5h11v9h-11zM6.5 3.5v9",
  back: "M9.5 3.5 5 8l4.5 4.5",
  forward: "M6.5 3.5 11 8l-4.5 4.5",
  plus: "M8 3v10M3 8h10",
  home: "M3 7.5 8 3.5l5 4V13H3z",
  chevron: "M4.5 6.5 8 10l3.5-3.5",
  search: "M7 11.5a4.5 4.5 0 1 0 0-9 4.5 4.5 0 0 0 0 9zM10.5 10.5 13.5 13.5",
};

type Tab = { title: string; active?: boolean; dot?: boolean };
type TabGroup = { label: string; color: "dev" | "review"; tabs: Tab[] };

function TermTab({ title, active, dot }: Tab) {
  return (
    <span className={`mc-gs-tab${active ? " is-active" : ""}`}>
      <span className="mc-gs-tab-glyph">&gt;_</span>
      {title}
      {dot && <span className="mc-gs-dot" />}
    </span>
  );
}

/** A pane's tab bar: tab groups (a colored label, their tabs underlined) and loose tabs. */
function TabBar({ groups = [], tabs = [] }: { groups?: TabGroup[]; tabs?: Tab[] }) {
  return (
    <div className="mc-gs-tabbar">
      {groups.map((group) => (
        <span key={group.label} className={`mc-gs-group is-${group.color}`}>
          <span className="mc-gs-group-label">{group.label}</span>
          {group.tabs.map((tab) => (
            <TermTab key={tab.title} {...tab} />
          ))}
        </span>
      ))}
      {tabs.map((tab) => (
        <TermTab key={tab.title} {...tab} />
      ))}
      <span className="mc-gs-tabbar-plus">
        <Icon d={ICON.plus} size={14} />
      </span>
    </div>
  );
}

function Term({ lines, cursor = true }: { lines: ReactNode[]; cursor?: boolean }) {
  return (
    <div className="mc-gs-term">
      {lines.map((line, i) => (
        <div key={i}>{line === "" ? " " : line}</div>
      ))}
      {cursor && (
        <div className="mc-gs-prompt">
          $ <span className="mc-gs-cursor" />
        </div>
      )}
    </div>
  );
}

const dim = (text: string) => <span className="mc-gs-dim">{text}</span>;

const SERVER_LINES: ReactNode[] = [
  "$ bun run dev",
  "  ▲ Next.js 16.4.2 (Turbopack)",
  dim("  - Local:        http://localhost:3000"),
  dim("  - Network:      http://192.168.1.24:3000"),
  "",
  " ✓ Starting...",
  " ✓ Ready in 412ms",
  " ○ Compiling /next ...",
  " ✓ Compiled /next in 1.1s",
  " GET /next 200 in 1210ms",
  " GET /next/docs 200 in 84ms",
  " GET /api/health 200 in 3ms",
  " GET /next 200 in 41ms",
  " ○ Compiling /api/download/next ...",
  " ✓ Compiled /api/download/next in 220ms",
  " GET /api/download/next 302 in 236ms",
  " GET /next/docs/layout 200 in 66ms",
  " GET /next 200 in 38ms",
  " GET /api/health 200 in 2ms",
  " GET /next/changelog 200 in 71ms",
];

const BUILD_LINES = (done: boolean): ReactNode[] => [
  "$ bun run build",
  "build running",
  dim("  compiling 214 modules"),
  dim("  bundling web/app"),
  ...(done ? [dim("  42 routes, 1.8 MB"), "Build finished"] : []),
];

const TEST_LINES: ReactNode[] = [
  "$ bun test",
  "bun test v1.3.4",
  "",
  "tests/rate-limit.test.ts:",
  "(pass) atomic pipeline under 200 bursts [4.00ms]",
  "(pass) expires sliding keys cleanly [2.00ms]",
  "(pass) zero double-credits on replay [3.00ms]",
  "",
  "tests/webhooks.test.ts:",
  "(pass) replays a Stripe event once [6.00ms]",
  "(pass) rejects a stale signature [1.00ms]",
  "",
  "tests/invoices.test.ts:",
  "(pass) rounds VAT half to even [1.00ms]",
  "(pass) keeps cents exact across currencies [2.00ms]",
  "",
  " 42 pass",
  " 0 fail",
  " 118 expect() calls",
  "Ran 42 tests across 6 files. [38.00ms]",
];

const LOG_ENTRIES: [string, string][] = [
  ["17:12:04", "POST /v1/charge 200 41ms"],
  ["17:12:05", "GET  /v1/limits 200 3ms"],
  ["17:12:05", "POST /v1/webhook 200 12ms"],
  ["17:12:07", "GET  /v1/limits 200 2ms"],
  ["17:12:09", "POST /v1/charge 200 38ms"],
  ["17:12:10", "POST /v1/invoice 201 22ms"],
  ["17:12:12", "GET  /v1/limits 200 3ms"],
  ["17:12:14", "POST /v1/charge 200 40ms"],
  ["17:12:15", "GET  /v1/limits 200 2ms"],
];

const LOG_LINES: ReactNode[] = [
  "$ tail -f logs/api.log",
  ...LOG_ENTRIES.map(([time, entry]) => (
    <>
      {dim(time)} {entry}
    </>
  )),
];

function Sidebar({ ring }: { ring: boolean }) {
  return (
    <aside className="mc-gs-sidebar">
      <div className="mc-gs-chrome">
        <span className="mc-gs-lights">
          <i />
          <i />
          <i />
        </span>
        <Icon d={ICON.sidebar} />
        <Icon d={ICON.back} />
        <Icon d={ICON.forward} />
        <span className="mc-gs-chrome-plus">
          <Icon d={ICON.plus} />
        </span>
      </div>
      <div className="mc-gs-row mc-gs-chief">
        <Icon d={ICON.home} size={14} />
        Chief
      </div>
      <div className="mc-gs-head is-launch">
        Launch
        <Icon d={ICON.chevron} size={14} />
      </div>
      <div className="mc-gs-kids is-launch">
        <div className="mc-gs-row">release notes</div>
        <div className="mc-gs-row">docs</div>
      </div>
      <div className="mc-gs-head is-product">
        Product
        {ring ? <span className="mc-gs-dot" /> : <Icon d={ICON.chevron} size={14} />}
      </div>
      <div className="mc-gs-kids is-product">
        <div className="mc-gs-row is-active">
          web app
          {ring && <span className="mc-gs-dot" />}
        </div>
        <div className="mc-gs-row">
          api server
          <span className="mc-gs-dot" />
        </div>
      </div>
      <div className="mc-gs-row">workspace-1</div>
      <div className="mc-gs-foot">
        <span className="mc-gs-avatar">D</span>
        <Icon d={ICON.search} size={15} />
      </div>
    </aside>
  );
}

const SCREENS = ["server", "tests", "logs"];

export function GroupsScreensScene({ label }: { label: string }) {
  const player = useScenePlayer(GROUPS_SCREENS_SCENE_SPEC);
  const frame = player.step.state;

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
      <div className="mc-gs-win" inert>
        <Sidebar ring={frame.buildDone} />
        <div className="mc-gs-main">
          <div className="mc-gs-track" style={{ transform: `translateX(${-frame.screen * 100}%)` }}>
            {/* Screen 1: the dev server beside its build */}
            <div className="mc-gs-screen">
              <div className="mc-gs-pane is-wide">
                <TabBar
                  groups={[
                    { label: "Dev", color: "dev", tabs: [{ title: "server", active: true }, { title: "watch" }] },
                    { label: "Review", color: "review", tabs: [{ title: "tests" }] },
                  ]}
                />
                <Term lines={SERVER_LINES} />
              </div>
              <div className={`mc-gs-pane${frame.buildDone ? " has-ring" : ""}`}>
                <TabBar tabs={[{ title: "build", active: true, dot: frame.buildDone }]} />
                <Term lines={BUILD_LINES(frame.buildDone)} cursor={frame.buildDone} />
              </div>
            </div>
            {/* Screen 2: tests beside the API log */}
            <div className="mc-gs-screen">
              <div className="mc-gs-pane is-wide">
                <TabBar
                  groups={[{ label: "Review", color: "review", tabs: [{ title: "tests", active: true }] }]}
                  tabs={[{ title: "notes" }]}
                />
                <Term lines={TEST_LINES} />
              </div>
              <div className="mc-gs-pane">
                <TabBar tabs={[{ title: "logs", active: true }]} />
                <Term lines={LOG_LINES} />
              </div>
            </div>
          </div>
          <div className="mc-gs-screens">
            {SCREENS.map((name, i) => (
              <span key={name} className={`mc-gs-screen-tab${i === frame.screen ? " is-active" : ""}`}>
                {name}
              </span>
            ))}
            <span className="mc-gs-screens-plus">
              <Icon d={ICON.plus} size={14} />
            </span>
          </div>
        </div>
      </div>
    </Macro3DStage>
  );
}
