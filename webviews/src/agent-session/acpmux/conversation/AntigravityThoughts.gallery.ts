// l10n-allow-file: gallery fixtures (sample prompts and thoughts), not shipped UI.
// An Antigravity chat at the Normal level keeps its thinking as tool calls arrive, as a Gemini chat does
// (#81268, Leo 2026-12-12: "keep Gemini thinking open in tool runs"). Antigravity has its own brand
// since #81247, and chatDetail.ts isGeminiThoughtSession counts it.
import { agentPaneEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import { activity, chat, thought, tool, user } from "../../../gallery/fixtures/acpmux";

const PROMPT = "Find every retry loop and give them one capped backoff";
const HEADING = "**Checking the retry helpers**";
const PLAN = [
  "**Finding the loops**",
  "The fetch client retries in `request()`, with its own sleep doubling each time and no cap.",
  "The socket reconnect keeps a timer of its own, reset on every open.",
].join("\n\n");
const search = (n: number) => tool(`Search pattern${n}`, "search", "completed");
const read = (n: number) =>
  tool(`Read file${n}.ts`, "read", "completed", { locations: [{ path: `/Users/you/src/atlas-web/file${n}.ts` }] });
/// An Antigravity chat whose model id carries no provider mark, so its harness decides.
const antigravity = (items: Parameters<typeof activity>[0]) =>
  chat([user(PROMPT, 2), activity(items, 1.5)], { harness: "antigravity", model: "", isWorking: true });

/// Opens the "Working for" fold, so the turn's thoughts and calls draw (a folded turn hides both, and the
/// picture could not tell a kept thought from a dropped one).
const openWorking: Play = async (ctx) => {
  const closed = ctx.document.querySelector<HTMLElement>(".cv-worked[aria-expanded='false']");
  if (!closed) return;
  closed.click();
  await ctx.waitFor(() => closed.getAttribute("aria-expanded") === "true", { capMs: 10_000 });
};

export default agentPaneEntry({
  id: "agent-pane.antigravity-thoughts",
  title: "Antigravity thinking in tool runs",
  area: "Agent pane",
  height: 420,
  covers: ["agent-session/acpmux/chatDetail.ts", "agent-session/acpmux/conversation/thoughts.ts"],
  variants: {
    "tool-run": {
      note: "Normal level: thoughts stay between the calls of a working Antigravity turn.",
      play: openWorking,
      snapshot: antigravity([
        thought(HEADING, { startedAt: 0, endedAt: 0 }),
        read(0),
        thought(PLAN, { startedAt: 0, endedAt: 4_000 }),
        search(0),
        search(1),
      ]),
    },
  },
});
