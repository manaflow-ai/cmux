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
    // Leo, 2026-12-16: "we need to have those generated interacctive things to be able to pair up as
    // either those actual display things or as screenshots/vids and for you to be able to just in a snap
    // render it in this chat". `render({ pair })` puts two live pages side by side in one card.
    "pair-before-after": {
      note: "A paired render: Before and After pages side by side in one card, each in its own sandboxed frame.",
      snapshot: turn(
        "Show the Pro plan card before and after the accent change",
        {
          pair: [
            { html: pricingCard("Pro", "$20/mo", "#3b82f6"), label: "Before" },
            { html: pricingCard("Pro", "$20/mo", "#8b5cf6"), label: "After" },
          ],
        },
        "Left is main, right is this branch: only the accent changes.",
      ),
    },
    "pair-titled": {
      note: "A paired render with its own title: two different pages compared, labels over each pane.",
      snapshot: turn(
        "Put the latency chart next to the build report",
        {
          pair: [
            { html: latencyChart(), label: "Latency" },
            { html: plainReport(), label: "Builds" },
          ],
          title: "Lane health",
        },
        "Latency on the left, build times on the right.",
      ),
    },
    "pair-unlabeled": {
      note: "A paired render with no labels and no title: the panes draw without captions and the card reads Preview.",
      snapshot: turn(
        "Compare the Team and Pro cards",
        {
          pair: [{ html: pricingCard("Team", "$40/mo", "#8b5cf6") }, { html: pricingCard("Pro", "$20/mo", "#3b82f6") }],
        },
        "Team on the left, Pro on the right.",
      ),
    },
    untitled: {
      note: "A render without a title reads Preview.",
      snapshot: turn("Mock the Team plan card", { html: pricingCard("Team", "$40/mo", "#8b5cf6") }, "Here it is."),
    },
  },
});
