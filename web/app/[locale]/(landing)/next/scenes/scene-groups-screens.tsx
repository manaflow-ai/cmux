"use client";

import { useLayoutEffect, useRef } from "react";
import { ClaudeMark, OpenAIMark } from "../live-demo/brand-marks";
import { INITIAL_WORKSPACES, type DemoWorkspace, type DiffLine } from "../live-demo/interactive-data";
import { InteractiveSidebar } from "../live-demo/interactive-sidebar";
import { Macro3DStage, useScenePlayer, type MacroCamera, type SceneSpec } from "./scene-player";

/**
 * Notification rings and the sidebar, in the real cmux NEXT window's own
 * markup: Claude Code and Codex run as agent TUIs in two Ghostty panes of
 * one workspace. When Claude Code finishes, its pane gets the white
 * attention ring, the workspace gets the blue dot and moves to the top of
 * the sidebar, and a notification lands in the panel; then Codex finishes
 * in the pane below and the ring and a second notification follow it.
 */

type Agent = "claude" | "codex";

type GroupsScreensFrame = {
  shot: MacroCamera;
  /** Claude Code in the top pane has finished. */
  claudeDone: boolean;
  /** Codex in the bottom pane has finished. */
  codexDone: boolean;
};

const FLAT: MacroCamera = { scale: 1 };

export const GROUPS_SCREENS_SCENE_SPEC: SceneSpec<GroupsScreensFrame> = {
  id: "groups-screens",
  title: "Notification rings and the sidebar",
  width: 820,
  height: 640,
  staticStepIndex: 2,
  steps: [
    { id: "working", durationMs: 2600, state: { shot: FLAT, claudeDone: false, codexDone: false } },
    { id: "claude-done", durationMs: 3000, state: { shot: FLAT, claudeDone: true, codexDone: false } },
    { id: "codex-done", durationMs: 3400, state: { shot: FLAT, claudeDone: true, codexDone: true } },
  ],
};

const OWN_ID = "gs-web";
const OWN_TITLE = "Ship the pricing page";
const noop = () => {};

const line = (text: string, kind: DiffLine["kind"] = "ctx"): DiffLine => ({ kind, text });

// Claude Code's TUI: the task, its tool calls, then its answer once it is done.
const CLAUDE_LINES = (done: boolean): DiffLine[] => [
  line("> match the pricing page to the Figma and keep the build green", "meta"),
  line(""),
  line("⏺ Update(app/pricing/page.tsx)"),
  line("  ⎿  Updated with 48 additions and 19 removals", "meta"),
  line("⏺ Bash(bun run build)"),
  line("  ⎿  42 routes, 1.8 MB", "meta"),
  ...(done
    ? [
        line(""),
        line("⏺ Done. The pricing tiers match the Figma and the build passes.", "add"),
      ]
    : [line(""), line("✻ Building… (38s · esc to interrupt)", "meta")]),
];

// Codex's TUI: the task, what it ran, then its summary once it is done.
const CODEX_LINES = (done: boolean): DiffLine[] => [
  line("› add idempotency keys to the Stripe webhook handler", "meta"),
  line(""),
  line("• Edited app/api/stripe/route.ts (+31 -6)"),
  line("• Ran bun test webhooks", "meta"),
  line("  └ 18 pass, 0 fail", "meta"),
  ...(done
    ? [line(""), line("• Duplicate events are skipped by event id. Tests pass.", "add")]
    : [line(""), line("• Working (1m 12s • esc to interrupt)", "meta")]),
];

const NOTIFICATIONS: { agent: Agent; title: string; body: string }[] = [
  { agent: "claude", title: "Claude Code", body: "Done. The pricing tiers match the Figma and the build passes." },
  { agent: "codex", title: "Codex", body: "Duplicate events are skipped by event id. Tests pass." },
];

function workspaces(frame: GroupsScreensFrame): DemoWorkspace[] {
  const others = INITIAL_WORKSPACES.filter((ws) => ws.id !== "workspace-22").map((ws) => ({
    ...ws,
    status: undefined,
  }));
  const own: DemoWorkspace = {
    id: OWN_ID,
    title: OWN_TITLE,
    sidebarIcon: "terminal",
    status: frame.claudeDone ? "dot" : "spinner",
    kind: "split",
    chatTabTitle: "pricing",
    browserTab: "github-pr",
    diffTitle: "git diff",
    diffLines: [],
    messages: [],
  };
  // Latest activity first: the workspace whose agent just finished moves to
  // the top.
  return frame.claudeDone ? [own, ...others] : [...others.slice(0, 3), own, ...others.slice(3)];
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

function AgentPane({
  agent,
  lines,
  ring,
}: {
  agent: Agent;
  lines: DiffLine[];
  ring?: boolean;
}) {
  const Mark = agent === "claude" ? ClaudeMark : OpenAIMark;
  return (
    <section className={`cm-pane cm-term-pane${ring ? " has-attention" : ""}`}>
      <div className="cm-tabbar">
        <div className="cm-tab on">
          <span className="cm-tab-icbox">
            <Mark size={13} className="cm-tab-ic" />
          </span>
          <span className="cm-tab-title">{agent}</span>
        </div>
      </div>
      <div className="cm-pane-body">
        <div className="cm-term-body mc-gs-tui">
          <div className="cm-term-lines">
            {lines.map((l, i) => (
              <div key={i} className={`cm-term-line cm-diff-${l.kind}`}>
                {l.text || " "}
              </div>
            ))}
          </div>
          <div className="mc-gs-tui-input">
            {agent === "claude" ? "> " : "› "}
            <span className="mc-gs-tui-hint">
              {agent === "claude" ? "Try \"fix the failing test\"" : "Ask Codex to do anything"}
            </span>
          </div>
        </div>
      </div>
    </section>
  );
}

/** cmux's notifications panel: one entry per agent that finished, newest first. */
function NotificationsPanel({ count }: { count: number }) {
  if (count === 0) return null;
  const shown = NOTIFICATIONS.slice(0, count).reverse();
  return (
    <aside className="mc-gs-notes" aria-label="Notifications">
      <div className="mc-gs-notes-head">Notifications</div>
      {shown.map((note) => {
        const Mark = note.agent === "claude" ? ClaudeMark : OpenAIMark;
        return (
          <div key={note.agent} className="mc-gs-note">
            <span className="mc-gs-note-ic">
              <Mark size={14} />
            </span>
            <span className="mc-gs-note-text">
              <span className="mc-gs-note-top">
                <strong>{note.title}</strong>
                <span>now</span>
              </span>
              <span className="mc-gs-note-ws">{OWN_TITLE}</span>
              <span className="mc-gs-note-body">{note.body}</span>
            </span>
          </div>
        );
      })}
    </aside>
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
            <AgentPane
              agent="claude"
              lines={CLAUDE_LINES(frame.claudeDone)}
              ring={frame.claudeDone && !frame.codexDone}
            />
            <AgentPane agent="codex" lines={CODEX_LINES(frame.codexDone)} ring={frame.codexDone} />
          </div>
          <NotificationsPanel count={Number(frame.claudeDone) + Number(frame.codexDone)} />
        </div>
      </div>
    </Macro3DStage>
  );
}
