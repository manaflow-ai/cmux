import type { Node as ProseNode } from "@milkdown/kit/prose/model";
import { Plugin, PluginKey } from "@milkdown/kit/prose/state";
import { Decoration, type DecorationSet } from "@milkdown/kit/prose/view";
import { textblockDecorations } from "./textblockDecorations";
import { deeplinks } from "./deeplinks";
import { toolWords } from "../toolMentions";

// cmux deeplinks in the draft (Leo, 2026-11-03: "hm i wonder if those should be rendered the
// deeplinks within the composer too..."): finds each cmux app link (`cmux://workspace/ws_…`,
// `cmux-nightly://agent/…`, in any build's scheme) or web deeplink (`https://cmux.com/deeplink/…`)
// as a decoration with no look of its own. The titles plugin (deeplinkTitles.ts) draws a known one
// as its chip; one nothing names stays plain text (Leo, 2026-11-08, of the chip with the
// workspace's title and a plain text fallback: "Yeah sure"). The draft's text stays the URL: send,
// copy and undo see exactly what was typed. An edit reads again only the textblocks it changed,
// never the whole prompt per key.

/// The class a web deeplink's text draws with inside markdown's autolink (markdownField.css).
export const WEB_DEEPLINK_CLASS = "acpmux-web-deeplink";

export const deeplinksKey = new PluginKey<DecorationSet>("acpmuxDeeplinks");
const key = deeplinksKey;

/// The decorations of the deeplinks in the textblock at `pos`, the old ones there taken out first.
function redecorate(set: DecorationSet, doc: ProseNode, block: ProseNode, pos: number) {
  const start = pos + 1;
  const end = start + block.content.size;
  const old = set.find(start, end);
  const next = old.length ? set.remove(old) : set;
  // A leaf (a line break, a placed attachment) is one position: one character that ends a link.
  const text = block.textBetween(0, block.content.size, undefined, "￼");
  const found = deeplinks(text);
  // `@computer-use` and `@browser-use` too: the titles plugin draws each as its tool's badge (toolMentions.ts).
  // Not in inline code, where the send reads it as literal text too (toolMentionsIn).
  const code = doc.type.schema.marks.inlineCode;
  // Read in the textblock itself, never from the document's root: a paste of many paragraphs stays linear.
  const tools = toolWords(text).filter((tool) => !code || !block.rangeHasMark(tool.start, tool.end, code));
  if (!found.length && !tools.length) return next;
  return next.add(doc, [
    ...tools.map((tool) => Decoration.inline(start + tool.start, start + tool.end, {}, { deeplink: tool.href })),
    ...found.map((link) =>
      Decoration.inline(
        start + link.start,
        start + link.end,
        // A web deeplink is also markdown's autolink: the class lets markdownField.css take the link's
        // underline off, so one nothing names reads as plain text like an app link (which no autolink takes).
        link.href.startsWith("https:") ? { class: WEB_DEEPLINK_CLASS } : {},
        // Read by the titles plugin (deeplinkTitles.ts), which draws a known link as what it names.
        { deeplink: link.href },
      ),
    ),
  ]);
}

/// Marks each cmux deeplink in the draft, drawing nothing itself.
export function deeplinkTokensPlugin(): Plugin {
  return new Plugin({
    key,
    state: textblockDecorations(redecorate),
    props: {
      decorations: (state) => key.getState(state),
    },
  });
}
