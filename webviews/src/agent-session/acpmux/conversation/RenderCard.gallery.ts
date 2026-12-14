// l10n-allow-file: gallery fixtures (sample prompts, replies and render HTML), not shipped UI.
// One render card above a turn's answer (RenderCard.tsx): the agent's HTML live in the render
// frame (renderFrame.html, which the gallery serves beside its stage), sized to its content up to
// a cap that Expand lifts.
import { agentPaneEntry } from "../../../gallery/format";
import { activity, assistant, chat, summary, user } from "../../../gallery/fixtures/acpmux";
import { latencyChart, plainReport, pricingCard, renderTool } from "../../../gallery/fixtures/renders";

const turn = (prompt: string, render: Parameters<typeof renderTool>[0], answer: string) =>
  chat([
    user(prompt, 6),
    activity([renderTool(render)], 5.5),
    assistant(answer, 5),
    summary(5, { status: "completed", toolCount: 1, durationMs: 38_000 }),
  ]);

export default agentPaneEntry({
  id: "agent-pane.render-card",
  title: "Render card",
  area: "Agent pane",
  covers: ["agent-session/acpmux/conversation/RenderCard.tsx"],
  // The composer and the header stay put while the card loads and sizes.
  anchors: [{ selector: ".acpmux-composer" }, { selector: ".acpmux-header" }],
  variants: {
    replay: {
      note: "An interactive example at its starting point. In chat, Replay resets the demo to this state.",
      snapshot: turn(
        "Show me how Stop & Send handles a queued message",
        {
          title: "Queued message demo",
          html: `<style>
            body { padding: 16px }
            p { color: var(--cmux-muted); margin: 0 0 12px }
            summary { cursor: pointer; font-weight: 600 }
            details[open] + p { display: none }
            details:not([open]) + p { margin: 12px 0 0 }
          </style>
          <p>Queued message</p>
          <h2>Include the screenshots too.</h2>
          <details><summary>Stop &amp; Send</summary>Current reply stopped. Message sent.</details>
          <p>Waiting for the current reply to finish</p>`,
        },
        "Try Stop & Send to see the message go through immediately.",
      ),
    },
    chart: {
      note: "A chart the agent rendered, above its answer.",
      snapshot: turn(
        "Chart typing latency per split layout",
        { html: latencyChart(), title: "Keystroke to paint, ms" },
        "Latency stays under 9 ms up to 8 splits; this branch matches main within 0.3 ms.",
      ),
    },
    plain: {
      note: "A page with no CSS of its own: the base stylesheet gives it the chat's type, tables and controls.",
      snapshot: turn(
        "Summarize build times per lane",
        { html: plainReport(), title: "Build report" },
        "The fast lane holds at 4.2 s; the full lane is 11.8 s.",
      ),
    },
    tall: {
      note: "A page taller than the cap: the card offers Expand.",
      snapshot: turn(
        "Mock the Pro plan card with every feature",
        { html: pricingCard("Pro", "$20/mo", "#3b82f6", 30), title: "Pro plan" },
        "The card lists all 30 features; the button keeps the accent.",
      ),
    },
    untitled: {
      note: "A render without a title reads Preview.",
      snapshot: turn("Mock the Team plan card", { html: pricingCard("Team", "$40/mo", "#8b5cf6") }, "Here it is."),
    },
  },
});
