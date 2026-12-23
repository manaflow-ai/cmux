// The colours of an opened call's command, as its card has them (ShellBlock.tsx ShellCommand), and of the parts of an opened
// script (McpCallRows.tsx). They come with the row.
import { CODE_ROLE_COLOR, type CodeRole } from "../conversation/jsHighlight";
import { SHELL_ROLE_COLOR, shellTokens, type ShellRole } from "../conversation/shellHighlight";

/** A role's style: 1 + the slot of the terminal's palette its colour names, as a `MetalInk`'s. */
const slotOf = (color: string) => Number(/--agent-ansi-(\d+)/.exec(color)?.[1] ?? -1) + 1;
const styleOf = (role: ShellRole) => slotOf(SHELL_ROLE_COLOR[role]);

/** The style of words that say what failed, which have an ink of their own. */
const FAILED = 16;

/** The commands read last: a running one's row is made again for each piece of its output. */
const KEPT = 16;
const kept = new Map<string, number[]>();

/** `cmd`'s stretches, each one's length and style; without the plain one at its end, so none for a plain command. */
export function cmdInk(cmd: string): number[] {
  let ink = kept.get(cmd);
  if (ink) return ink;
  ink = [];
  for (const { text, role } of shellTokens(cmd)) {
    const style = role ? styleOf(role) : 0;
    if (ink.at(-1) === style) ink[ink.length - 2]! += text.length;
    else ink.push(text.length, style);
  }
  if (ink.at(-1) === 0) ink.length -= 2;
  if (kept.size >= KEPT) kept.delete(kept.keys().next().value!);
  kept.set(cmd, ink);
  return ink;
}

/** A row's fields for the command `cmd` of its opened card. */
export function commandWords(cmd: string): { cmd: string; cmdInk?: number[] } {
  const ink = cmdInk(cmd);
  return { cmd, ...(ink.length > 0 && { cmdInk: ink }) };
}

type Stretch = [length: number, style: number];

/** Lines as a `MetalInk` has them, without the plain stretch at a line's end; none when all of them are plain. */
function linesInk(lines: Stretch[][]): { textInk?: number[] } {
  for (const line of lines) if (line.at(-1)?.[1] === 0) line.pop();
  return lines.some((line) => line.length > 0)
    ? { textInk: lines.flatMap((line) => [line.length, ...line.flat()]) }
    : {};
}

/** The colours of a script, or of a value as a tree: each token of one names its role. */
export function tokensInk(code: Element): { textInk?: number[] } {
  const lines: Stretch[][] = [[]];
  const visit = (node: Node, style: number) => {
    if (node.nodeType !== 3) {
      const role = node instanceof Element ? node.getAttribute("data-role") : null;
      const own = role === null ? style : slotOf(CODE_ROLE_COLOR[role as CodeRole] ?? "");
      node.childNodes.forEach((child) => visit(child, own));
      return;
    }
    (node.textContent ?? "").split("\n").forEach((piece, at) => {
      if (at > 0) lines.push([]);
      const line = lines.at(-1)!;
      const last = line.at(-1);
      if (!piece) return;
      if (last?.[1] === style) last[0] += piece.length;
      else line.push([piece.length, style]);
    });
  };
  visit(code, 0);
  return linesInk(lines);
}

/** The colours of the calls a script made, a line each: how many of them failed, at its end, is in the ink of a failure. */
export const callsInk = (calls: readonly (readonly [line: string, failed: string])[]) =>
  linesInk(
    calls.map(([line, failed]): Stretch[] =>
      failed
        ? [
            [line.length - failed.length, 0],
            [failed.length, FAILED],
          ]
        : [],
    ),
  );
