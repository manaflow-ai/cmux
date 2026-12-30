/** A Chief subagent's first message (optchat-chief `prompt::subagent_blocks`): the Chief's view,
 * `<chat>` … `</chat>`, then `Your task:` and the task. The pane shows the view as one collapsed
 * line and only the task as the message (no "Your task:" label); the session keeps the whole
 * text (the agent read it all). */
export type ChiefEnvelope = {
  /** The view as the agent got it, `<chat>` to `</chat>`. */
  context: string;
  /** Its lines, without the `<chat>` markers. */
  lines: number;
  /** The task itself, after the `Your task:` label and its blank line. */
  task: string;
};

const OPEN = "<chat>";
const CLOSE = "</chat>";
const TASK = "Your task:";
const NON_WS_RE = /\S/;

/** The envelope of `text`, or undefined when it is not one: it starts with the view's `<chat>`
 * marker and `Your task:` follows its `</chat>` (only whitespace between). */
export function chiefEnvelope(text: string | undefined): ChiefEnvelope | undefined {
  if (!text?.startsWith(OPEN)) return undefined;
  const close = text.indexOf(`\n${CLOSE}`);
  if (close < 0) return undefined;
  const end = close + 1 + CLOSE.length;
  const rest = text.slice(end);
  const start = rest.search(NON_WS_RE);
  if (start < 0 || !rest.startsWith(TASK, start)) return undefined;
  const context = text.slice(0, end);
  let lines = 0;
  let pos = 0;
  while (pos <= context.length) {
    const nl = context.indexOf("\n", pos);
    const line = nl === -1 ? context.slice(pos) : context.slice(pos, nl);
    if (line !== OPEN && line !== CLOSE && line.trim() !== "") lines += 1;
    if (nl === -1) break;
    pos = nl + 1;
  }
  return { context, lines, task: rest.slice(start + TASK.length).trim() };
}
