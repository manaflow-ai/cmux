"use client";

import {
  CmuxGroupedSidebar,
  CmuxScreenBar,
  CmuxTabGroupBar,
  type TabGroupSpec,
  type WorkspaceGroupSpec,
} from "./cmux-real-widgets";
import { Macro3DStage, useScenePlayer, type SceneSpec } from "./scene-player";

type GroupsScreensFrame = {
  activeScreen: "server" | "tests" | "logs";
  activeTab: "server" | "tests";
  buildFinished: boolean;
  activeSpaceIndex: number;
};

const SCREENS = [
  { id: "server", label: "server" },
  { id: "tests", label: "tests" },
  { id: "logs", label: "logs" },
] as const;

export const GROUPS_SCREENS_SCENE_SPEC: SceneSpec<GroupsScreensFrame> = {
  id: "groups-screens",
  title: "Tab groups, screens, and rings",
  width: 820,
  height: 510,
  staticStepIndex: 1,
  steps: [
    {
      id: "dev-running",
      durationMs: 2200,
      state: {
        activeScreen: "server",
        activeTab: "server",
        buildFinished: false,
        activeSpaceIndex: 0,
      },
    },
    {
      id: "ring-fires",
      durationMs: 2800,
      state: {
        activeScreen: "server",
        activeTab: "server",
        buildFinished: true,
        activeSpaceIndex: 0,
      },
    },
    {
      id: "switch-screen",
      durationMs: 2400,
      state: {
        activeScreen: "tests",
        activeTab: "tests",
        buildFinished: true,
        activeSpaceIndex: 0,
      },
    },
  ],
};

/**
 * 3D macro snippet pixel-matched to groups-dark.webp, screens-dark.webp,
 * rings-dark.webp, and spaces-dark.webp: colored tab groups, collapsible
 * workspace groups, horizontal screens, and pane notification rings.
 */
export function GroupsScreensScene({ label }: { label: string }) {
  const player = useScenePlayer(GROUPS_SCREENS_SCENE_SPEC);
  const frame = player.step.state;

  const sidebarGroups: WorkspaceGroupSpec[] = [
    {
      id: "launch",
      label: "Launch",
      color: "amber",
      rows: [
        { id: "release-notes", title: "release notes" },
        { id: "docs", title: "docs" },
      ],
    },
    {
      id: "product",
      label: "Product",
      color: "purple",
      unreadDot: frame.buildFinished,
      rows: [
        { id: "web-app", title: "web app", active: true, dot: frame.buildFinished },
        { id: "api-server", title: "api server", dot: true },
      ],
    },
  ];

  const tabGroups: TabGroupSpec[] = [
    {
      id: "dev",
      label: "Dev",
      color: "emerald",
      tabs: [
        { id: "server", title: "server", active: frame.activeTab === "server" },
        { id: "watch", title: "watch" },
      ],
    },
    {
      id: "review",
      label: "Review",
      color: "blue",
      tabs: [
        { id: "tests", title: "tests", active: frame.activeTab === "tests" },
      ],
    },
  ];

  return (
    <Macro3DStage
      stageRef={player.stageRef}
      width={GROUPS_SCREENS_SCENE_SPEC.width}
      height={GROUPS_SCREENS_SCENE_SPEC.height}
      label={label}
      tone="dark"
      focalPoint="50% 44%"
      camera={{
        perspective: 1180,
        rotateX: 10,
        rotateY: -8,
        rotateZ: 2,
        scale: 0.98,
        translateX: 4,
        translateY: -2,
      }}
      paused={player.paused}
      onTogglePause={player.togglePause}
    >
      <div className="cm-gs-host" inert>
        <div className="cm-gs-win">
          <CmuxGroupedSidebar
            groups={sidebarGroups}
            activeSpaceIndex={frame.activeSpaceIndex}
          />

          <div className="cm-gs-stage">
            <CmuxTabGroupBar
              groups={tabGroups}
              standaloneTabs={[
                { id: "build", title: "build", unreadDot: frame.buildFinished },
              ]}
            />

            <div className="cm-gs-columns">
              <div className="cm-gs-term">
                {frame.activeScreen === "server" ? (
                  <>
                    <div className="cm-t-line cm-t-dim">$ bun run dev</div>
                    <div className="cm-t-line">
                      <span className="cm-t-ok">ready</span> started on http://localhost:3000
                    </div>
                    <div className="cm-t-line cm-t-dim">watching 48 routes in web/app</div>
                    <div className="cm-t-gap" />
                    <div className="cm-t-line">
                      <span className="cm-t-cyan">GET</span> /next 200 in 14ms
                    </div>
                    <div className="cm-t-line">
                      <span className="cm-t-cyan">GET</span> /next/docs 200 in 8ms
                    </div>
                    <div className="cm-t-line cm-t-prompt">
                      $ <span className="cm-t-cursor" />
                    </div>
                  </>
                ) : (
                  <>
                    <div className="cm-t-line cm-t-dim">$ bun test tests/rate-limit.test.ts</div>
                    <div className="cm-t-line cm-t-ok">✓ atomic pipeline under 200 bursts (4ms)</div>
                    <div className="cm-t-line cm-t-ok">✓ expires sliding keys cleanly (2ms)</div>
                    <div className="cm-t-line cm-t-ok">✓ zero double-credits on replay (3ms)</div>
                    <div className="cm-t-gap" />
                    <div className="cm-t-line">42 pass, 0 fail [38ms]</div>
                    <div className="cm-t-line cm-t-prompt">
                      $ <span className="cm-t-cursor" />
                    </div>
                  </>
                )}
              </div>

              <div className={`cm-gs-ring-pane${frame.buildFinished ? " has-ring" : ""}`}>
                <div className="cm-gs-ring-tab">
                  <span className="cm-gs-ring-title">&gt;_ build</span>
                  {frame.buildFinished && <span className="cm-tg-dot" />}
                </div>
                <div className="cm-gs-term">
                  <div className="cm-t-line cm-t-dim">build running</div>
                  {frame.buildFinished && (
                    <div className="cm-t-line cm-t-ok">Build finished</div>
                  )}
                  <div className="cm-t-line cm-t-prompt">
                    $ <span className="cm-t-cursor is-hollow" />
                  </div>
                </div>
              </div>
            </div>

            <CmuxScreenBar screens={SCREENS} activeId={frame.activeScreen} />
          </div>
        </div>
      </div>
    </Macro3DStage>
  );
}
