// A prompt the Chief sent for the person, as ChiefPromptBubble.tsx draws it, for the app's rows: who sent it over its bubble,
// what the Chief showed its agent with it over that, and its words as they were written.
import { loadChiefFace } from "../chiefFace";
import type { chiefPrompt, ChiefEnvelope } from "../conversation/chiefEnvelope";
import {
  chiefContextKey,
  chiefName,
  COLLAPSED_LINES,
  isLongPrompt,
  promptFoldKey,
} from "../conversation/chiefPromptBubbleModel";
import { copyTextResult } from "../conversation/clipboard";
import { codeCacheKey } from "../conversation/codeCacheKey";
import { HUGE_PROMPT_HEAD_CHARS, isHugePrompt, promptHead } from "../conversation/promptCollapse";
import type { AcpmuxRow } from "../model";
import { Buttons, chiefButtons } from "./actions";
import { messageDisclosure, TOGGLE, type MetalEnv, type Press } from "./drawn";
import { pictureId, type SentPicture } from "./pictures";
import type { MetalRow } from "./schema";

/** The line's own row, over the prompt's. */
const contextOf = (rowId: string) => `${rowId}:context`;
/** From that line, or the box it opens to, to who sent the prompt (conversation.css `.cv-user__context`). */
const CONTEXT_GAP = 4;

/** The rows of a prompt the Chief sent, its bubble's the last, and what a press on each does; `date`: the line over all of it. */
export function chiefRows(
  row: AcpmuxRow,
  { task, envelope }: NonNullable<ReturnType<typeof chiefPrompt>>,
  env: MetalEnv,
  date: Pick<MetalRow, "date">,
): { rows: MetalRow[]; press: Map<string, Press> } {
  const { t } = env;
  const fold = messageDisclosure(row.id, promptFoldKey(row.id));
  const buttons = chiefButtons(row, task, env);
  const long = isLongPrompt(task);
  // A line break at the end of a text draws no line.
  const text = task.replace(/\n$/, "");
  const cut = long && !fold.open && isHugePrompt(text);
  const bubble: MetalRow = {
    id: row.id,
    v: 0,
    k: "prompt",
    text: cut ? promptHead(text, HUGE_PROMPT_HEAD_CHARS) : text,
    from: sender(env),
    ...(long && {
      fold: { more: t("message.more"), less: t("message.less"), head: true, rows: COLLAPSED_LINES },
      toggle: TOGGLE,
      ...(fold.open && { open: true }),
    }),
    buttons: buttons.list,
    at: row.at,
  };
  const press = new Map<string, Press>([
    [row.id, (action, from) => (action === TOGGLE && long ? fold.press(action) : buttons.press(action, from))],
  ]);
  if (!envelope) return { rows: [{ ...bubble, ...date }], press };
  const context = contextLine(row.id, envelope, env);
  press.set(context.row.id, context.press);
  return {
    rows: [
      { ...context.row, ...date },
      { ...bubble, above: CONTEXT_GAP },
    ],
    press,
  };
}

/** Who sent it: the Chief by its name, and its picture or its letters once the host said which. */
function sender({ t, readOnly, markdown, actions }: MetalEnv): MetalRow["from"] {
  const { id, face } = actions.chief;
  if (!face && !readOnly) void loadChiefFace(id);
  const label = t("transcript.sentFrom", { name: chiefName(face) });
  // The app asks for pictures only as it draws Markdown.
  if (!face?.src || !markdown) return { label, ...(face?.text && { text: face.text }) };
  const picture: SentPicture = { image: { id: codeCacheKey(face.src, "chief")!, mimeType: "", src: face.src } };
  markdown.env.pictures.look(picture);
  return { label, pic: pictureId(picture) };
}

/** What the Chief showed its agent with prompt `rowId`. */
function contextLine(rowId: string, { lines, context }: ChiefEnvelope, { t }: MetalEnv) {
  const { open, press } = messageDisclosure(rowId, chiefContextKey(rowId));
  const buttons = new Buttons();
  buttons.add({ id: "copy", icon: "action.copy", label: t("turn.copy") }, () => copyTextResult(context));
  const row: MetalRow = {
    id: contextOf(rowId),
    v: 0,
    k: "note",
    look: "context",
    label: t("transcript.chiefContext", { count: lines }),
    toggle: TOGGLE,
    ...(open && { open, text: context }),
    buttons: buttons.list,
  };
  const run: Press = (action, from) => (action === TOGGLE ? press(action) : buttons.press(action, from));
  return { row, press: run };
}
