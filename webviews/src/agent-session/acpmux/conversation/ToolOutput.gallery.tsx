// l10n-allow-file: public-safe sample tool results, never a capture or transcript from a real chat.
import { componentEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";

/// `mcp`: the same result as an opened MCP call's response (McpCallRows.tsx), which reads in the
/// same body as every other tool output.
type Props = { output: string; kind?: string; title?: string; mcp?: boolean };
const summary = [
  "## Network map: summary",
  "",
  "**What it is:** A sample service map used to document a demo project.",
  "",
  "### How the pieces connect",
  "- **Reader:** receives the page and keeps the original source.",
  "- **Viewer:** shows headings, lists, and emphasis in a readable layout.",
  "",
  ...Array.from(
    { length: 18 },
    (_, n) => `### Section ${n + 1}\n\nThe reader can inspect every line in section ${n + 1}.`,
  ),
  "",
  "**End of the complete result.**",
].join("\n");
const props: Props = { kind: "fetch", title: "Fetch https://example.test/network-map", output: summary };
const open: Play = async (ctx) => {
  await ctx.click({ selector: "button.cv-tool" });
  await ctx.waitFor(() => ctx.document.querySelector(".cv-tool-output-card"));
};
/// Opens the call and scrolls its rendered result to the end of its box: the last line shows whole
/// and the bottom fade is gone (moreBelow.ts). Past eight lines a result scrolls in its box, with no
/// Show all row under it.
const scrolled: Play = async (ctx) => {
  await open(ctx);
  const body = ctx.document.querySelector<HTMLElement>(".cv-tool-output__markdown")!;
  body.scrollTop = body.scrollHeight;
  await ctx.waitFor(() => !body.hasAttribute("data-more-below"));
};
/// Opens the call with its output's long lines folded back under their start. Output opens aligned
/// (blockWrap.ts), so a state about a wrapped line turns Wrap lines on itself instead of leaning on
/// the default: the one long line wraps past the viewport and scrolls in its eight-row box.
const openWrapped: Play = async (ctx) => {
  await open(ctx);
  const body = () => ctx.document.querySelector(".cv-tool-output");
  if (body()?.getAttribute("data-wrap") !== "true")
    await ctx.click({ selector: '.cv-tool-output__actions button[aria-label="Wrap lines"]' });
  await ctx.waitFor(() => body()?.getAttribute("data-wrap") === "true");
};

export default componentEntry<Props>({
  id: "agent-pane.tool-output-full-read",
  title: "Tool output, full result",
  area: "Agent pane",
  pane: true,
  covers: [
    "agent-session/acpmux/conversation/ToolRow.tsx#ToolRow",
    "agent-session/acpmux/conversation/McpCallRows.tsx#McpCallDetails",
  ],
  load: async () => {
    const [{ ToolRow }, { McpCallDetails }] = await Promise.all([import("../../../chat/transcript/conversation/ToolRow"), import("../../../chat/transcript/conversation/McpCallRows")]);
    return function GalleryToolOutput({ output, kind = "other", title = "Tool result", mcp }: Props) {
      if (mcp)
        return (
          <div style={{ padding: 16 }}>
            <McpCallDetails
              id="gallery-mcp-output"
              call={{ server: "docs", tool: "web_read", args: { url: "https://example.test/network-map" } }}
              raw="mcp__docs__web_read"
              output={JSON.stringify({ content: [{ type: "text", text: output }] })}
              strip={false}
              reveal={0}
            />
          </div>
        );
      return (
        <div style={{ padding: 16 }}>
          <ToolRow
            item={{
              kind: "tool",
              text: title,
              tool: { id: "gallery-full-output", title, kind, output, status: "completed" },
            }}
          />
        </div>
      );
    };
  },
  styles: () => Promise.all([import("../styles.css"), import("../../../chat/transcript/conversation/conversation.css"), import("../../../chat/transcript/chips/chips.css")]),
  widths: { narrow: 420, normal: 720, wide: 960 },
  height: 760,
  variants: {
    collapsed: { props, note: "The tool row at rest. Public-safe sample data." },
    compact: { props, play: open, note: "Rendered Markdown in the compact viewport, scrolling in its box." },
    scrolled: {
      props,
      play: scrolled,
      note: "The rendered result scrolled to the end of its box: its last line whole, the bottom edge hard.",
    },
    raw: {
      props,
      play: async (ctx) => {
        await open(ctx);
        await ctx.click({ selector: ".cv-tool-output__raw" });
      },
      note: "The same complete result as monospace source.",
    },
    "mcp-markdown": {
      props: { ...props, mcp: true },
      note: "An opened MCP call whose response is Markdown: the same rendered body, scrolling in its box, with Raw.",
    },
    json: {
      props: { output: JSON.stringify({ ok: true, nodes: ["reader", "viewer"], count: 2 }), kind: "fetch" },
      play: open,
    },
    log: {
      props: { kind: "fetch", output: Array.from({ length: 60 }, (_, n) => `[INFO] row ${n}: processed`).join("\n") },
      play: open,
    },
    "wrapped-line": {
      props: { output: "Long result: ".repeat(180) },
      play: openWrapped,
      note: "One source line, Wrap lines on, wraps past eight rows; it scrolls in its box, with no Show all row.",
    },
  },
});
