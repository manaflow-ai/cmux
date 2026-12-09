"use client";

import { ClaudeMark } from "../live-demo/brand-marks";
import { CmuxDiffViewer, CmuxEditedFileCard, type DiffRowSpec } from "./cmux-real-widgets";
import { Macro3DStage, useScenePlayer, type SceneSpec } from "./scene-player";

type DiffSceneFrame = {
  scopeLabel: string;
  totalAdd: number;
  totalDel: number;
  filePath: string;
  fileAdd: number;
  fileDel: number;
  cardLit: boolean;
  rows: readonly DiffRowSpec[];
};

const RATE_LIMIT_ROWS: DiffRowSpec[] = [
  { kind: "fold", label: "6 unmodified lines" },
  { kind: "ctx", lineNum: 18, code: "export async function checkQuota(key: string) {" },
  { kind: "ctx", lineNum: 19, code: "  const now = Date.now();" },
  { kind: "del", lineNum: 20, code: "  const count = await redis.zcount(key, start, now);" },
  { kind: "del", lineNum: 21, code: "  await redis.zadd(key, now, crypto.randomUUID());" },
  { kind: "add", lineNum: 20, code: "  const [count] = await redis.multi()" },
  { kind: "add", lineNum: 21, code: "    .zremrangebyscore(key, 0, now - WINDOW_MS)" },
  { kind: "add", lineNum: 22, code: "    .zcard(key)" },
  { kind: "add", lineNum: 23, code: "    .zadd(key, now, `${now}:${crypto.randomUUID()}`)" },
  { kind: "add", lineNum: 24, code: "    .pexpire(key, WINDOW_MS)" },
  { kind: "add", lineNum: 25, code: "    .exec();" },
  { kind: "fold", label: "5 unmodified lines" },
  { kind: "ctx", lineNum: 31, code: "  return { allowed: Number(count) < MAX_REQUESTS };" },
  { kind: "ctx", lineNum: 32, code: "}" },
];

const HANDOFF_ROWS: DiffRowSpec[] = [
  { kind: "fold", label: "8 unmodified lines" },
  { kind: "ctx", lineNum: 22, code: "extension DaemonConnection {" },
  { kind: "add", lineNum: 23, code: "  @TaskLocal static var passesHandoffHold = false" },
  { kind: "add", lineNum: 24, code: "  static let handoffQuietHoldLimit: Duration = .seconds(5)" },
  { kind: "ctx", lineNum: 25, code: "  public func quietHandoff(_ handoff: () async -> Bool) {" },
  { kind: "fold", label: "4 unmodified lines" },
  { kind: "del", lineNum: 34, code: "    if inFlight > 0 { await waitForAll() }" },
  { kind: "add", lineNum: 34, code: "    if inFlight > 0 { await waitForQuiet() }" },
  { kind: "add", lineNum: 35, code: "    let result = await Self.$passesHandoffHold.withValue(true) {" },
  { kind: "add", lineNum: 36, code: "      await handoff()" },
  { kind: "add", lineNum: 37, code: "    }" },
  { kind: "ctx", lineNum: 38, code: "    return result" },
  { kind: "ctx", lineNum: 39, code: "  }" },
];

export const DIFF_VIEWER_SCENE_SPEC: SceneSpec<DiffSceneFrame> = {
  id: "diff-viewer",
  title: "Built-in diff viewer",
  width: 820,
  height: 510,
  staticStepIndex: 0,
  steps: [
    {
      id: "rate-limit-turn",
      durationMs: 3200,
      state: {
        scopeLabel: "Last Turn",
        totalAdd: 18,
        totalDel: 4,
        filePath: "…/middleware/rate-limit.ts",
        fileAdd: 18,
        fileDel: 4,
        cardLit: true,
        rows: RATE_LIMIT_ROWS,
      },
    },
    {
      id: "handoff-all",
      durationMs: 3200,
      state: {
        scopeLabel: "All Changes",
        totalAdd: 114,
        totalDel: 3,
        filePath: "…/Connection/DaemonConnection+QuietHandoff.swift",
        fileAdd: 38,
        fileDel: 3,
        cardLit: false,
        rows: HANDOFF_ROWS,
      },
    },
  ],
};

/**
 * 3D macro snippet pixel-matched to diff-dark.webp:
 * inline Edited file card inside Agent Chat beside the built-in cmux NEXT Diff Viewer.
 */
export function DiffViewerScene({ label }: { label: string }) {
  const player = useScenePlayer(DIFF_VIEWER_SCENE_SPEC);
  const frame = player.step.state;

  return (
    <Macro3DStage
      stageRef={player.stageRef}
      width={DIFF_VIEWER_SCENE_SPEC.width}
      height={DIFF_VIEWER_SCENE_SPEC.height}
      label={label}
      tone="dark"
      focalPoint="56% 50%"
      camera={{
        perspective: 1180,
        rotateX: 10,
        rotateY: 8,
        rotateZ: -2,
        scale: 0.98,
        translateX: 4,
        translateY: -2,
      }}
      paused={player.paused}
      onTogglePause={player.togglePause}
    >
      <div className="cm-dv-host" inert>
        <div className="cm-dv-win">
          <div className="cm-dv-art" aria-hidden="true" />

          <div className="cm-dv-chat-col">
            <div className="cm-dv-tabbar">
              <span className="cm-dv-tab is-active">
                <ClaudeMark size={11.5} fill="currentColor" />
                <span>Fix rate limiter</span>
              </span>
            </div>
            <div className="cm-dv-chat-body">
              <div className="cm-dv-worked">Worked for 4s</div>
              <p className="cm-dv-prose">
                Moved quota check and insert into one Redis multi pipeline so concurrent bursts
                never race.
              </p>
              <CmuxEditedFileCard
                fileName="rate-limit.ts"
                additions={18}
                deletions={4}
                highlighted={frame.cardLit}
              />
              <CmuxEditedFileCard
                fileName="QuietHandoff.swift"
                additions={38}
                deletions={3}
                highlighted={!frame.cardLit}
              />
            </div>
          </div>

          <div className="cm-dv-vdiv" />

          <div className="cm-dv-viewer-col">
            <CmuxDiffViewer
              scopeLabel={frame.scopeLabel}
              totalAdd={frame.totalAdd}
              totalDel={frame.totalDel}
              filePath={frame.filePath}
              fileAdd={frame.fileAdd}
              fileDel={frame.fileDel}
              rows={frame.rows}
            />
          </div>
        </div>
      </div>
    </Macro3DStage>
  );
}
