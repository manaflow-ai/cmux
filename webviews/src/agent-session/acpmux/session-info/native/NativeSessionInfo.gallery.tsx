// l10n-allow-file: gallery-only synthetic session and native model readout.
import { useEffect, useRef, useState } from "react";
import { componentEntry } from "../../../../gallery/format";
import type { Play } from "../../../../gallery/play";
import { setNativeHost } from "../../native";
import { runNativeSessionInfoAction } from "./host";
import { NativeSessionInfo, type NativeSessionInfoProps } from "./NativeSessionInfo";
import type { WorkflowAgent, WorkflowSummary } from "../../summary/workflow";
import type { NativeSessionInfo as NativeSessionInfoModel } from "./model";

const props: NativeSessionInfoProps = {
  shown: true,
  width: 320,
  top: 0,
  side: 0,
  label: "Session Info",
  summary: {
    sessionId: "gallery-native-session-info",
    cwd: "/tmp/atlas",
    usage: { used: 100, size: 1_000 },
    mcpServers: [{ name: "github", status: "connected" }],
  },
  links: [],
  artifacts: 0,
  documents: [],
  rows: [],
  agents: [],
  waiting: new Set(),
  statuses: {},
  processes: [],
  listed: true,
  transcriptTasks: [],
  sessions: [],
  workflows: [],
};

// An Antigravity `run_workflow` as acpmux folds its task log (task-109, 2026-12-17: 8 agents landing PRs),
// titled by its Description. Leo, of how it rendered before: "UHH THIS IS NOT RENDERED WELL".
const landAgent = (n: number, state: WorkflowAgent["state"], extra: Partial<WorkflowAgent> = {}): WorkflowAgent => ({
  id: `land-${n}`,
  index: n,
  name: `Land #8640${n}`,
  state,
  ...extra,
});
const NOT_FINISHED = "ended without calling finish";
const landPrs = (state: WorkflowSummary["state"], agents: WorkflowAgent[], end: Partial<WorkflowSummary> = {}) =>
  ({
    id: "wf_task-109",
    runId: "wf_task-109",
    title: "Land the 8 ready PRs",
    description: "Land the 8 ready PRs",
    state,
    phases: [{ id: "land", name: "Land PRs", state, agentIds: agents.map((agent) => agent.id) }],
    agents,
    elapsedMs: 754_000,
    ...end,
  }) satisfies WorkflowSummary;
const WORKFLOWS: Record<string, WorkflowSummary[]> = {
  running: [
    landPrs("running", [
      landAgent(1, "completed", { result: "merged" }),
      landAgent(2, "completed", { result: "merged" }),
      landAgent(3, "completed", { result: "merged" }),
      landAgent(4, "completed", { result: "merged" }),
      landAgent(5, "running", { doing: "Waiting for CI" }),
      landAgent(6, "running", { doing: "Resolving conflicts" }),
      landAgent(7, "running", { doing: "Waiting for CI" }),
      landAgent(8, "waiting"),
    ]),
  ],
  partial: [
    landPrs(
      "failed",
      [
        landAgent(1, "completed", { result: "merged" }),
        landAgent(2, "completed", { result: "merged" }),
        landAgent(3, "completed", { result: "merged" }),
        landAgent(4, "completed", { result: "merged" }),
        landAgent(5, "failed", { error: NOT_FINISHED }),
        landAgent(6, "failed", { error: NOT_FINISHED }),
        landAgent(7, "failed", { error: NOT_FINISHED }),
        landAgent(8, "running"),
      ],
      { error: `3 agents ${NOT_FINISHED}\nTraceback (most recent call last): ...` },
    ),
  ],
  finished: [
    {
      id: "wf_task-88",
      title: "Probe three agents",
      state: "completed",
      phases: [],
      agents: [landAgent(1, "completed"), landAgent(2, "completed"), landAgent(3, "completed")],
      elapsedMs: 41_000,
      lastMessage: "results ['ok1', 'ok2', 'ok3']",
    },
    {
      id: "wf_task-91",
      title: "Count the open PRs",
      description: "Count the open PRs",
      state: "failed",
      phases: [],
      agents: [],
      elapsedMs: 3_000,
      error: "NameError: name 'prs' is not defined\n  File \"<workflow>\", line 4",
    },
  ],
};

type GalleryProps = { workflows?: keyof typeof WORKFLOWS };

const shows =
  (text: string): Play =>
  async (ctx) => {
    await ctx.waitFor(() => !!ctx.document.querySelector('[data-testid="native-model"]')?.textContent?.includes(text));
  };

function GalleryNativeSessionInfo({ workflows }: GalleryProps) {
  const [ready, setReady] = useState(false);
  const [model, setModel] = useState<NativeSessionInfoModel>();
  // A finished workflow sits in the "N finished" fold: click it open once, as the App's panel would.
  const unfolded = useRef(!workflows || workflows === "running");
  useEffect(() => {
    setNativeHost(async (method, params) => {
      if (method !== "pane.sessionInfo" || !params.info) return null;
      const info = params.info as NativeSessionInfoModel;
      setModel(info);
      const fold = info.sections.find((section) => section.id === "tasks")?.rows.find((row) => row.id === "finished");
      if (!unfolded.current && fold?.action) {
        unfolded.current = true;
        const action = fold.action;
        setTimeout(() => runNativeSessionInfoAction(action), 0);
      }
      return null;
    });
    // Mount the producer only after the host can capture its first model.
    setReady(true);
    return () => setNativeHost(undefined);
  }, []);
  return (
    <div className="acpmux-shell" style={{ padding: "var(--ds-space-5)" }}>
      {ready ? <NativeSessionInfo {...props} workflows={workflows ? WORKFLOWS[workflows] : []} /> : null}
      <h3>Native Session Info model</h3>
      <p>The real adapter emits these sections and rows to the app.</p>
      <pre data-testid="native-model" style={{ whiteSpace: "pre-wrap" }}>
        {model
          ? model.sections
              .map((section) =>
                [
                  `${section.id}: ${section.title}${section.meta ? ` · ${section.meta}` : ""}`,
                  ...section.rows.flatMap((row) => {
                    const pad = "  ".repeat(1 + (row.indent ?? 0));
                    const line = `${pad}${row.title}${row.trailing ? ` · ${row.trailing}` : ""}`;
                    return row.subtitle ? [line, `${pad}  ${row.subtitle}`] : [line];
                  }),
                ].join("\n"),
              )
              .join("\n\n")
          : "Waiting for pane.sessionInfo…"}
      </pre>
    </div>
  );
}

export default componentEntry({
  id: "agent-pane.native-session-info-model",
  title: "Native Session Info model",
  area: "Agent pane",
  pane: true,
  height: 600,
  widths: { normal: 420 },
  covers: [
    "agent-session/acpmux/session-info/native/NativeSessionInfo.tsx",
    "agent-session/acpmux/session-info/native/tasks.ts",
  ],
  load: async () => GalleryNativeSessionInfo,
  variants: {
    connectors: {
      note: "The real NativeSessionInfo adapter emits its synthetic GitHub connector through pane.sessionInfo; the captured model is shown as plain text.",
      props: {},
      play: async (ctx) => {
        await ctx.waitFor(() => {
          const text = ctx.document.querySelector('[data-testid="native-model"]')?.textContent;
          return !!text?.includes("connectors:") && text.includes("github");
        });
      },
    },
    "workflow-running": {
      note: "An Antigravity workflow running: one row (title, counts, time), its phase open on its agents.",
      props: { workflows: "running" },
      play: shows("Land #86405"),
    },
    "workflow-partial": {
      note: "The real task-109 end: 4 done, 3 ended without calling finish. One row in the finished fold, its error in one line.",
      props: { workflows: "partial" },
      play: shows("3 agents ended without calling finish"),
    },
    "workflows-finished": {
      note: "Two finished workflows in the single finished fold; the failed one's description (its title) is not repeated.",
      props: { workflows: "finished" },
      play: shows("NameError"),
    },
  },
});
