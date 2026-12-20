// l10n-allow-file: gallery fixtures and experiment controls, not shipped UI.
import { agentPaneEntry } from "../../gallery/format";
import { activity, assistant, chat, summary, tool, user } from "../../gallery/fixtures/acpmux";
import { transcriptColorLook } from "./transcriptColor.experiment";

const denseReply = [
  "### Summary of transcript & steer fixes",
  "",
  "Three adjustments landed across the turn loop and pane stylesheet:",
  "",
  "1. **Wrap-up steer gating** — `code_mode.rs` now routes `WRAP_UP_STEER` through the same queue boundary as ordinary follow-ups, preventing duplicate flushes when a reply closes under `224px` split panes.",
  "2. **Inline code & link contrast** — Scoped token mixes in `conversation.css` use CSS [`color-mix()`](https://developer.mozilla.org/en-US/docs/Web/CSS/color_value/color-mix) over `--ds-surface-inset`, keeping inline identifiers distinct from prose and hyperlinks on [CSS Color 5](https://www.w3.org/TR/css-color-5/) glass surfaces.",
  "3. **Scroll stability under live updates** — Removed the extra `224px` fallback clamp inside `measureRowHeight()` so long tool summaries and nested lists hold their baseline without layout jitter.",
  "",
  "> Next step: verify `WRAP_UP_STEER` replay timing in `code_mode.rs` before lifting the experiment flag.",
].join("\n");

const snapshot = chat(
  [
    user("Summarize the wrap-up steer and transcript layout fixes.", 4),
    activity(
      [
        tool("Read src/code_mode.rs", "read", "completed", {
          output: 'pub const WRAP_UP_STEER: &str = "wrap_up_steer";',
        }),
        tool("Search WRAP_UP_STEER", "search", "completed"),
        tool("Check conversation.css layout", "read", "completed"),
      ],
      3.9,
    ),
    assistant(denseReply, 3.8),
    summary(3.8, { status: "completed", durationMs: 21_000, toolCount: 3 }),
  ],
  { title: "Transcript & steer layout audit" },
);

export default agentPaneEntry({
  id: "agent-pane.transcript-semantic-color",
  title: "Transcript semantic color",
  area: "Agent pane",
  experimental: true,
  height: 700,
  covers: [
    "agent-session/acpmux/chatDisplay.ts",
    "agent-session/acpmux/transcriptColor.experiment.ts",
    "agent-session/acpmux/conversation/conversation.css",
  ],
  variants: {
    "dense-reply": {
      snapshot,
      display: {},
      note: "Default setting off (monochrome); use Compare arms to compare Baseline against Variants A, B, and C.",
    },
    "setting-enabled": {
      snapshot,
      display: {
        "agentPane.display.code.harmonizedColor": true,
      },
      note: "Settings > Chat > Chat Text > Harmonized Code Color enabled (activates Variant B: Theme-Accent Harmonized).",
    },
  },
  experiment: {
    definition: transcriptColorLook,
    script: [
      {
        name: "Expand Worked for 21s",
        run: async (ctx) => {
          const folded = ".cv-worked.is-toggle[aria-expanded=false]";
          if (ctx.document.querySelector(folded)) await ctx.click({ selector: folded });
        },
      },
    ],
  },
});
