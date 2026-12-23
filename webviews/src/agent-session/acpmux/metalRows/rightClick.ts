// A right-click in the app's transcript (asked.ts `{menu}`), reported as one on the page's own row is
// (conversation/messageMenu.ts): the message, and the part of it the pointer is on, from what the row was drawn from.
import { useContext } from "react";
import { turnFiles } from "../diff";
import { useHelperLinks } from "../conversation/helperLinks";
import { ImageViewerContext } from "../conversation/imageViewerContext";
import type { MenuPart } from "../conversation/menuParts";
import { reportPointed, type Pointed } from "../conversation/messageMenu";
import { useTranscriptReadOnly } from "../conversation/readOnly";
import { agentRef, knownSessionRef } from "../conversation/sessionRefs";
import { useT } from "../i18n";
import type { AcpmuxRow } from "../model";
import { useStartedMentions } from "../started/startedSessionCardModel";
import { SubsessionContext } from "../subagents/subsessions";
import type { MenuAsk } from "./asked";
import { spotAt, type Stage } from "./face";
import { blockAt } from "./md/place";
import { openPicture, readPicture, type ReadPicture } from "./openPicture";
import type { Pictures } from "./pictures";
import { SENDER } from "./press";
import type { RowSource } from "./RowSource";
import type { MetalRow } from "./schema";

/** The card at `at` of what `drawn` draws, or the card it is. */
function cardPart(row: AcpmuxRow, drawn: MetalRow, at: string | undefined): MenuPart | undefined {
  const block = at ? blockAt(drawn.md, at) : undefined;
  // A chart is no code while its picture shows (conversation/DiagramBlock.tsx).
  if (block?.b === "c" && block.chart && !block.chart.code && !block.chart.error) return undefined;
  if (block?.b === "c") return { code: block.code, ...(block.lang && { codeLanguage: block.lang }) };
  if (block?.b === "peek" || block?.b === "hits") return { path: block.path };
  switch (drawn.k) {
    case "diff": {
      const file = turnFiles([row]).find(({ path }) => drawn.id.endsWith(`:${path}`));
      return file && { path: file.path };
    }
    case "result":
      return drawn.text === undefined ? undefined : { output: drawn.text };
    case "line": {
      const tool = row.items?.find((item) => item.tool?.id === drawn.id)?.tool;
      const command = tool?.command ?? drawn.cmd;
      if (command === undefined) return undefined;
      const output = tool?.output?.replace(/\n$/, "") ?? drawn.text;
      return { command, ...(output !== undefined && { output }) };
    }
    default:
      return undefined;
  }
}

/** A picture nowhere in the page, for the menu's actions on it; `open` is what a click on it does. */
function pictureAt({ src, alt, path }: ReadPicture, open?: () => void): Pointed {
  const picture = document.createElement("img");
  picture.alt = alt;
  picture.src = src;
  const frame = document.createElement("span");
  if (path) frame.dataset.imagePath = path;
  frame.append(picture);
  if (!open) return { picture };
  frame.addEventListener("click", open);
  return { picture, opens: frame };
}

/// Answers each right-click with a report, an empty one where the page would open no menu.
export function useRightClick(source: RowSource, pictures: Pictures, stage: Stage): (asked: MenuAsk) => void {
  const subsessions = useContext(SubsessionContext);
  const { mentions } = useStartedMentions();
  const helpers = useHelperLinks();
  const openImage = useContext(ImageViewerContext);
  const readOnly = useTranscriptReadOnly();
  const t = useT();

  const sessionPart = (session: string, link?: string): MenuPart => ({
    session,
    ...(subsessions?.openSender && { sender: true as const }),
    ...(link && { link }),
  });
  const pressPart = (drawn: MetalRow, press: string): MenuPart | undefined => {
    const spot = spotAt(press);
    if (spot !== undefined) return drawn.face && stage.spots(drawn.face)[spot]?.part;
    if (press === SENDER) return drawn.session ? { session: drawn.session, sender: true } : undefined;
    const [, kind = "", rest = ""] = /^(\w+):([\s\S]*)$/.exec(press) ?? [];
    switch (kind) {
      case "path":
        return { path: rest.slice(rest.indexOf(":") + 1) };
      case "link": {
        const query = agentRef(rest)?.query;
        const chat = query && (subsessions?.openSender ?? subsessions?.open) ? knownSessionRef(query) : undefined;
        if (chat) return sessionPart(chat.sessionId, rest);
        return /^https?:\/\//i.test(rest) ? { link: rest } : undefined;
      }
      case "session":
        return mentions.some(({ sessionId }) => sessionId === rest) ? { session: rest } : sessionPart(rest);
      case "helper":
        return helpers.targets.some(({ id, kind: of }) => id === rest && of === "subsession")
          ? { session: rest }
          : undefined;
      default:
        return undefined;
    }
  };
  const picturePart = async (press: string, drawn: MetalRow): Promise<Pointed | undefined> => {
    const [, kind, id = ""] = /^(pic|picture):([\s\S]*)$/.exec(press) ?? [];
    if (!kind) return undefined;
    const from = [drawn.md, drawn.pictures];
    const picture = await (kind === "pic" ? pictures.shown(id, t) : readPicture(id, from)).catch(() => undefined);
    if (!picture) return undefined;
    // A prompt's opens by its own click only.
    const prompts = kind === "pic" && !drawn.pictures?.some((one) => one.id === id);
    if (prompts || !openImage) return pictureAt(prompts ? { ...picture, path: undefined } : picture);
    return pictureAt(
      picture,
      () => void (kind === "pic" ? pictures.open(id, t, openImage) : openPicture(id, from, openImage)),
    );
  };

  return ({ id, at, press, selected }) => {
    const drawn = readOnly ? undefined : source.drawn(id);
    const row = drawn && source.rowOf(drawn);
    if (!drawn || !row) return reportPointed({});
    const pointed: Pointed = { rowId: row.id, selection: selected?.trim() || undefined };
    if (press && /^pic(ture)?:/.test(press))
      return void picturePart(press, drawn).then((picture) => reportPointed({ ...pointed, ...picture }));
    const part = (press ? pressPart(drawn, press) : undefined) ?? cardPart(row, drawn, at);
    reportPointed({ ...pointed, part });
  };
}
