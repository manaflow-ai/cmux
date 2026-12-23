// The colours of an opened shell call's command, as its card has them (ShellBlock.tsx ShellCommand). They come with the row.
import { SHELL_ROLE_COLOR, shellTokens, type ShellRole } from "../conversation/shellHighlight";

/** A role's style: 1 + the slot of the terminal's palette, as a `MetalInk`'s. */
const styleOf = (role: ShellRole) => Number(/--agent-ansi-(\d+)/.exec(SHELL_ROLE_COLOR[role])?.[1] ?? -1) + 1;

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
