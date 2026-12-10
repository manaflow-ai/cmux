"use client";

import type { ReactNode } from "react";
import { ClaudeMark } from "../live-demo/brand-marks";
import { Macro3DStage, useScenePlayer, type MacroCamera, type SceneSpec } from "./scene-player";
import { SceneSidebar } from "./scene-sidebar";

/**
 * The agent chat and its Changes view as cmux NEXT draws them (the team's
 * capture public/next/diff-dark.webp and, on feat-cmux-next,
 * webviews/src/agent-session/acpmux: conversation/EditedFilesCard.tsx and
 * changes/): a turn ends with one "Edited N files" card (counts, Undo, its
 * files, each with Open in Changes), and Changes beside the chat shows that
 * turn's diff: the "Last turn" scope with its totals, Create PR, one header per
 * file, folded unmodified lines and thin change bars in the gutter.
 */

type Row =
  | { kind: "fold"; lines: number }
  | { kind: "ctx" | "add" | "del"; n: number; code: string };

type DiffFile = { dir: string; name: string; add: number; del: number; rows: Row[] };

type DiffFrame = {
  shot: MacroCamera;
  /** How far the diff has scrolled, in px. */
  scroll: number;
};

const FILES: DiffFile[] = [
  {
    dir: "src/middleware/",
    name: "rate-limit.ts",
    add: 7,
    del: 2,
    rows: [
      { kind: "fold", lines: 17 },
      { kind: "ctx", n: 18, code: "export async function checkQuota(key: string) {" },
      { kind: "ctx", n: 19, code: "  const now = Date.now();" },
      { kind: "del", n: 20, code: "  const count = await redis.zcount(key, now - WINDOW_MS, now);" },
      { kind: "del", n: 21, code: "  await redis.zadd(key, now, crypto.randomUUID());" },
      { kind: "add", n: 20, code: "  const [, [, count]] = await redis" },
      { kind: "add", n: 21, code: "    .multi()" },
      { kind: "add", n: 22, code: "    .zremrangebyscore(key, 0, now - WINDOW_MS)" },
      { kind: "add", n: 23, code: "    .zcard(key)" },
      { kind: "add", n: 24, code: "    .zadd(key, now, `${now}:${crypto.randomUUID()}`)" },
      { kind: "add", n: 25, code: "    .pexpire(key, WINDOW_MS)" },
      { kind: "add", n: 26, code: "    .exec();" },
      { kind: "fold", lines: 4 },
      { kind: "ctx", n: 31, code: "  return { allowed: Number(count) < MAX_REQUESTS };" },
      { kind: "ctx", n: 32, code: "}" },
    ],
  },
  {
    dir: "tests/",
    name: "rate-limit.test.ts",
    add: 14,
    del: 0,
    rows: [
      { kind: "add", n: 1, code: 'import { describe, expect, test } from "bun:test";' },
      { kind: "add", n: 2, code: 'import { checkQuota } from "../src/middleware/rate-limit";' },
      { kind: "add", n: 3, code: "" },
      { kind: "add", n: 4, code: 'describe("checkQuota", () => {' },
      { kind: "add", n: 5, code: '  test("200 concurrent bursts never double-count", async () => {' },
      { kind: "add", n: 6, code: "    const results = await Promise.all(" },
      { kind: "add", n: 7, code: '      Array.from({ length: 200 }, () => checkQuota("ip:1")),' },
      { kind: "add", n: 8, code: "    );" },
      { kind: "add", n: 9, code: "    const allowed = results.filter((r) => r.allowed);" },
      { kind: "add", n: 10, code: "    expect(allowed).toHaveLength(MAX_REQUESTS);" },
    ],
  },
];

const TOTAL_ADD = FILES.reduce((n, f) => n + f.add, 0);
const TOTAL_DEL = FILES.reduce((n, f) => n + f.del, 0);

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

export const DIFF_VIEWER_SCENE_SPEC: SceneSpec<DiffFrame> = {
  id: "diff-viewer",
  title: "Diff viewer",
  width: 1230,
  height: 560,
  staticStepIndex: 1,
  steps: [
    { id: "turn-done", durationMs: 2600, state: { shot: shot(230, 330, 1.45), scroll: 0 } },
    { id: "last-turn", durationMs: 2800, state: { shot: shot(690, 200, 1.4, 12), scroll: 0 } },
    { id: "next-file", durationMs: 2600, state: { shot: shot(690, 330, 1.4, 12), scroll: 250 } },
    { id: "pull-back", durationMs: 2600, state: { shot: shot(500, 290, 1.02, 6), scroll: 250 } },
  ],
};

const KEYWORDS =
  /^(?:export|async|function|const|let|await|return|import|from|new|true|false|null|undefined)$/;

/** A small highlighter for the TypeScript in this scene, colored like the capture. */
function highlight(code: string): ReactNode[] {
  const out: ReactNode[] = [];
  const re = /(`[^`]*`|"[^"]*")|(\b\d+\b)|(\.[A-Za-z_]\w*)|([A-Za-z_]\w*)|(\s+|[^\sA-Za-z_\d"`.]+|\.)/g;
  let match: RegExpExecArray | null;
  let i = 0;
  while ((match = re.exec(code))) {
    const [token, str, num, member, word] = match;
    const key = i++;
    if (str) out.push(<span key={key} className="mc-dvr-str">{token}</span>);
    else if (num) out.push(<span key={key} className="mc-dvr-num">{token}</span>);
    else if (member) out.push(<span key={key}>.<span className="mc-dvr-fn">{token.slice(1)}</span></span>);
    else if (word && KEYWORDS.test(word)) out.push(<span key={key} className="mc-dvr-kw">{token}</span>);
    else if (word && /^[A-Z]/.test(word)) out.push(<span key={key} className="mc-dvr-type">{token}</span>);
    else out.push(token);
  }
  return out;
}

function Chevron() {
  return (
    <svg width="9" height="9" viewBox="0 0 10 10" fill="none" stroke="currentColor" strokeWidth="1.4" aria-hidden="true">
      <path d="m2.5 3.8 2.5 2.5 2.5-2.5" strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  );
}

function FileGlyph() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.3" aria-hidden="true">
      <rect x="2.5" y="2.5" width="11" height="11" rx="2.6" />
      <path d="M8 5.3v5.4M5.3 8h5.4" strokeLinecap="round" />
    </svg>
  );
}

/** The turn's "Edited N files" card, opened to its files, as in the agent chat. */
function EditedFilesCard() {
  return (
    <div className="mc-dvr-edited">
      <div className="mc-dvr-edited-head">
        <span className="mc-dvr-edited-ic">
          <FileGlyph />
        </span>
        <span className="mc-dvr-edited-name">Edited {FILES.length} files</span>
        <span className="mc-dvr-counts">
          <span className="is-add">+{TOTAL_ADD}</span> <span className="is-del">-{TOTAL_DEL}</span>
        </span>
        <span className="mc-dvr-edited-undo">
          Undo
          <svg width="10" height="10" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" aria-hidden="true">
            <path d="M5.5 4 2.5 7l3 3M3 7h6.5a4 4 0 0 1 0 8H7" strokeLinecap="round" strokeLinejoin="round" />
          </svg>
        </span>
        <span className="mc-dvr-edited-more is-open">
          <Chevron />
        </span>
      </div>
      {FILES.map((file) => (
        <div key={file.name} className="mc-dvr-edited-file">
          <span className="mc-dvr-edited-path">
            <span className="mc-dvr-dir">{file.dir}</span>
            {file.name}
          </span>
          <span className="mc-dvr-counts">
            <span className="is-add">+{file.add}</span> <span className="is-del">-{file.del}</span>
          </span>
          <span className="mc-dvr-open" title="Open in Changes" aria-hidden="true">
            <svg width="11" height="11" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5">
              <path d="M6 3.5h6.5V10M12.5 3.5 4 12" strokeLinecap="round" strokeLinejoin="round" />
            </svg>
          </span>
        </div>
      ))}
    </div>
  );
}

function DiffFileView({ file }: { file: DiffFile }) {
  return (
    <div className="mc-dvr-file">
      <div className="mc-dvr-file-head">
        <span className="mc-dvr-file-ic" aria-hidden="true">
          <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.3">
            <path d="M4 1.8h5.2L12.5 5v9.2H4z" strokeLinejoin="round" />
            <path d="M9 1.8V5h3.5" strokeLinejoin="round" />
          </svg>
        </span>
        <span className="mc-dvr-path">
          <span className="mc-dvr-dir">{file.dir}</span>
          {file.name}
        </span>
        <Chevron />
        <span className="mc-dvr-counts mc-dvr-file-counts">
          <span className="is-add">+{file.add}</span> <span className="is-del">-{file.del}</span>
        </span>
      </div>
      {file.rows.map((row, i) =>
        row.kind === "fold" ? (
          <div key={i} className="mc-dvr-fold">
            {row.lines} unmodified lines
          </div>
        ) : (
          <div key={i} className={`mc-dvr-row is-${row.kind}`}>
            <span className="mc-dvr-ln">{row.n}</span>
            <code className="mc-dvr-code">{highlight(row.code)}</code>
          </div>
        ),
      )}
    </div>
  );
}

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
      camera={frame.shot}
      paused={player.paused}
      onTogglePause={player.togglePause}
    >
      <div className="cmux-demo mc-real-host mc-dvr-host" data-ready="1" inert>
        <div className="cm-window mc-real-win has-sidebar mc-dvr-win">
          <SceneSidebar id="dv-rate" title="Atomic rate limiter" status="dot" />
          {/* The agent chat, in the live window's own markup and styles. */}
          <section className="cm-pane cm-chat-pane mc-dvr-chat">
            <div className="cm-tabbar">
              <div className="cm-tab on">
                <ClaudeMark size={12} fill="currentColor" className="cm-tab-ic cm-tab-spark" />
                <span className="cm-tab-title">Atomic rate limiter</span>
              </div>
            </div>
            <div className="cm-chat-scroll">
              <div className="cm-msg-user-row">
                <div className="cm-msg-user-bubble">make the rate limiter atomic under concurrent bursts</div>
              </div>
              <div className="cm-msg-assistant">
                <div className="cm-worked-wrap">
                  <div className="cm-worked-rule">
                    <span className="cm-worked-btn">
                      <span>Worked for 48s</span>
                    </span>
                  </div>
                </div>
                <p className="cm-msg-text">
                  Moved the count and the insert into one Redis pipeline, so concurrent bursts can&apos;t
                  race between them, and added a test that fires 200 at once.
                </p>
                <EditedFilesCard />
                <div className="mc-dvr-when">just now</div>
              </div>
            </div>
            <div className="cm-chat-composer-wrap">
              <div className="cm-chat-pill">
                <span className="cm-pill-ic-btn" aria-hidden="true">
                  <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.25" strokeLinecap="round">
                    <path d="M8 1.9v12.2M1.9 8h12.2" />
                  </svg>
                </span>
                <span className="cm-chat-input mc-dvr-placeholder">Type / for commands</span>
              </div>
            </div>
          </section>

          <div className="cm-vdivider" />

          {/* The diff viewer beside it. */}
          <section className="mc-dvr-viewer">
            <div className="mc-dvr-toolbar">
              <span className="mc-dvr-scope">
                Last turn
                <Chevron />
              </span>
              <span className="mc-dvr-counts">
                <span className="is-add">+{TOTAL_ADD}</span> <span className="is-del">-{TOTAL_DEL}</span>
              </span>
              <span className="mc-dvr-pr">Create PR</span>
            </div>
            <div className="mc-dvr-body">
              <div className="mc-dvr-scroll" style={{ transform: `translateY(${-frame.scroll}px)` }}>
                {FILES.map((file) => (
                  <DiffFileView key={file.name} file={file} />
                ))}
              </div>
            </div>
          </section>
        </div>
      </div>
    </Macro3DStage>
  );
}
