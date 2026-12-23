// A press in the app on something in a row's Markdown: the action each chip and block was sent with (md/chips.ts),
// run as its component runs it.
import { useContext } from "react";
import { revealAnnotation } from "../annotations/annotationActions";
import { sentAnnotation } from "../annotations/annotationModel";
import { callChipHost } from "../chips/host";
import { pathAnswer } from "../chips/linkStore";
import { copyTextResult } from "../conversation/clipboard";
import { ArtifactContext, artifactKind } from "../conversation/artifactPreview";
import { chartSourceLanguage } from "../conversation/diagramBlockModel";
import { useHelperLinks } from "../conversation/helperLinks";
import { ImageViewerContext } from "../conversation/imageViewerContext";
import { parseMarkdown, type MdBlock } from "../conversation/markdownModel";
import { agentRef, resolveSessionRef } from "../conversation/sessionRefs";
import { copyTable, tableMarkdown } from "../conversation/tableFormats";
import { TurnActionsContext } from "../conversation/turnActions";
import { useT } from "../i18n";
import { openAppLink } from "../links";
import { openNeedsYou } from "../needsYou/links";
import { useStartedMentions } from "../started/startedSessionCardModel";
import { SubsessionContext } from "../subagents/subsessions";
import type { Charts } from "./charts";
import type { Clips } from "./clips";
import type { Copying } from "./drawn";
import { blockAt } from "./md/place";
import type { Reply } from "./md/reply";
import type { MetalBlock } from "./md/schema";
import { openPicture } from "./openPicture";
import type { Pictures } from "./pictures";
import type { MetalRow } from "./schema";

type Fence = Extract<MetalBlock, { b: "c" }>;

type WordPress = (action: string, reply: Reply | undefined, drawn: MetalRow | undefined) => boolean | Copying;

/// Runs `action`, of the words `reply` or the pictures of the row `drawn`; false when it is no action of either.
export function useWordPress(pictures: Pictures, clips: Clips, charts: Charts): WordPress {
  const subsessions = useContext(SubsessionContext);
  const mentions = useStartedMentions();
  const helpers = useHelperLinks();
  const openArtifact = useContext(ArtifactContext);
  const openImage = useContext(ImageViewerContext);
  const { showCall } = useContext(TurnActionsContext);
  const t = useT();
  const openChat = subsessions?.openSender ?? subsessions?.open;
  return (action, reply, drawn) => {
    // A card's corner Copy: its message as it was written. A prompt's own is in its row of buttons (actions.ts).
    if (action === "copy" && reply?.words && !reply.words.content) return copyTextResult(reply.words.text);
    const [, kind = "", rest = ""] = /^(\w+):([\s\S]*)$/.exec(action) ?? [];
    switch (kind) {
      case "path": {
        const [, line, path = ""] = /^(\d*):([\s\S]*)$/.exec(rest) ?? [];
        void callChipHost("link.openPath", line ? { path, line: Number(line) } : { path });
        return true;
      }
      case "link": {
        const query = agentRef(rest)?.query;
        // Not the reader's chat: its web page opens, as the page's own link does.
        void (query ? resolveSessionRef(query) : Promise.resolve(null)).then((found) =>
          found && openChat ? openChat(found.sessionId) : openAppLink(rest),
        );
        return true;
      }
      case "session":
        if (mentions.mentions.some(({ sessionId }) => sessionId === rest)) mentions.open(rest);
        else openChat?.(rest);
        return true;
      case "helper":
        (helpers.targets.find(({ id }) => id === rest) ?? helpers.resolveConversation?.(rest))?.open();
        return true;
      case "ask":
        openNeedsYou(rest);
        return true;
      case "annotation": {
        const [, number, id] = /^(\d+):(.*)$/.exec(rest) ?? [];
        const annotation = sentAnnotation(Number(number), id || undefined);
        if (annotation) revealAnnotation(annotation);
        return true;
      }
      case "call":
        showCall?.(rest);
        return true;
      case "picture":
        if (openImage) void openPicture(rest, [reply?.md, drawn?.pictures], openImage);
        return true;
      case "pic":
        if (openImage) void pictures.open(rest, t, openImage);
        return true;
      case "clip":
        void clips.play(rest);
        return true;
      case "again":
        pictures.retry(rest);
        return true;
      case "block": {
        const [place = "", what, index = ""] = rest.split(":");
        const block = reply && blockAt(reply.md, place);
        if ((block?.b === "c" || block?.b === "peek") && what === "copy") return copyTextResult(block.code);
        if (block?.b === "peek" && what === "open") openFile(block.path, block.from);
        if (block?.b === "hits" && what === "open") openFile(block.path, block.lines[Number(index || NaN)]?.n);
        if (block?.b === "c" && what === "panel") openArtifact?.(artifactOf(block));
        else if (block?.b === "c" && block.chart && what) charts.press(block.chart.pic, what);
        const table = block?.b === "t" && reply ? tableOf(reply, block) : undefined;
        if (table && what === "copy") return copyTable(table, copyTextResult);
        if (table && what === "panel")
          openArtifact?.({ kind: "markdown", lang: "markdown", code: tableMarkdown(table), table: true });
        return true;
      }
      default:
        return false;
    }
  };
}

/// Opens a file of a call's card, as its button does (FileResultCard.tsx).
function openFile(path: string, line: number | undefined): void {
  const at = line && pathAnswer(path).policy.supportsFileLine ? { path, line } : { path };
  void callChipHost("link.openPath", at);
}

function artifactOf({ lang: tag, code, chart }: Fence) {
  const lang = chart ? chartSourceLanguage(tag) : tag;
  return { kind: artifactKind(lang, code)!, lang, code };
}

const childrenOf = (block: MetalBlock): readonly MetalBlock[] =>
  block.b === "q" ? block.c : block.b === "l" ? block.items.flatMap((item) => item.c ?? []) : [];

/// The table `drawn` was read from, whose cells keep their source: the same one in the same order.
function tableOf({ words }: Reply, drawn: MetalBlock) {
  if (!words) return undefined;
  const shown: MetalBlock[] = [];
  const show = (block: MetalBlock) => (block.b === "t" ? void shown.push(block) : childrenOf(block).forEach(show));
  words.md.forEach(show);
  const written: Extract<MdBlock, { type: "table" }>[] = [];
  const read = (block: MdBlock) => {
    if (block.type === "table") written.push(block);
    else if (block.type === "blockquote") block.children.forEach(read);
    else if (block.type === "list") for (const item of block.items) item.children.forEach(read);
  };
  const { text, content, messageAt, options } = words;
  const markdown = content ? content.flatMap((part) => (part.type === "markdown" ? [part.text] : [])) : [text];
  for (const one of markdown) parseMarkdown(one, { messageAt, commonmark: options.commonmark }).forEach(read);
  return written[shown.indexOf(drawn)];
}
