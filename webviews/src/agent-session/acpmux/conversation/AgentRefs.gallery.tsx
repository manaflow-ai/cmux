// l10n-allow-file: deterministic gallery fixtures, not shipped UI.
// Helper and chat references in a reply (Leo, 2026-12-12: "why are you labelling your helpers like
// that? can we have a more canonical representation/reference schema for helpers and such in
// acpmux/cmux so it's less weird in conjunction with the gihub linking?").
import { componentEntry } from "../../../gallery/format";
import { AgentRefsContext, NO_AGENT_REFS, agentRefs } from "./agentRefsModel";
import { Markdown } from "./Markdown";

const HELPERS = [
  {
    id: "t1",
    name: "Restore lane capacity",
    task: "Restore lane capacity",
    agentId: "012cdce4f9b3a8e21",
  },
  { id: "t2", name: "Fix CI routing", task: "Fix CI routing", agentId: "af6ac0a5d2e7b1c90" },
];
const STARTED = [{ sessionId: "5d1e0c3a-77f2-4b8e-9a61-2f0e8c4d9b17", title: "Release notes", subsession: false }];

const REPLY = [
  "Helpers 012cdce and af6ac0a5 are still running.",
  "",
  "helper:restore-lane-capacity reported back; helper:fix-ci-routing is on its second pass.",
  "",
  "session:release-notes has the draft. bg:nightly-sweep is unknown here, so it stays text.",
  "",
  "Merged as 3f2a9c1d; the revert of 9e8d7c6b landed in o/r#2563 (db0677c6).",
].join("\n");

type Mode = "resolved" | "unknown" | "quiet";

function AgentRefsGallery({ mode }: { mode: Mode }) {
  const refs =
    mode === "unknown"
      ? NO_AGENT_REFS
      : agentRefs(HELPERS, STARTED, { helper: () => undefined, session: () => undefined });
  return (
    <AgentRefsContext.Provider value={refs}>
      <div className="acpmux-shell" style={{ padding: 16, background: "var(--agent-page-bg)" }}>
        <Markdown githubRepository="o/r" {...(mode === "quiet" && { commits: "quiet" as const })}>
          {REPLY}
        </Markdown>
      </div>
    </AgentRefsContext.Provider>
  );
}

export default componentEntry<{ mode: Mode }>({
  id: "agent-pane.agent-refs",
  title: "Helper and chat references",
  area: "Agent pane",
  pane: true,
  height: 300,
  widths: { narrow: 360, normal: 720, wide: 1040 },
  keywords: ["helper", "subagent", "agent id", "session ref", "commit sha", "github link"],
  covers: [
    "agent-session/acpmux/conversation/AgentRefChip.tsx#AgentRefChip",
    "agent-session/acpmux/conversation/AgentRefChip.tsx#HexId",
  ],
  styles: () => import("../styles.css"),
  load: async () => AgentRefsGallery,
  variants: {
    resolved: {
      props: { mode: "resolved" },
      note: "This chat's helpers and started chats: helper:/session: refs and bare helper ids are chips that open the helper or chat. Hex in commit wording still links to GitHub.",
    },
    unknown: {
      props: { mode: "unknown" },
      note: "No helper here has these names: refs and bare ids stay quiet mono text, never a GitHub link.",
    },
    quiet: {
      props: { mode: "quiet" },
      note: "Another agent's message (quiet commits): a known helper id is still a chip; commit-context SHAs are quiet links.",
    },
  },
});
