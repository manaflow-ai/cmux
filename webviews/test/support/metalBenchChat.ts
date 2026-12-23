// l10n-allow-file: bench fixture prompts and replies, not shipped UI.
// A long chat whose replies are written in Markdown, and a reply of many kinds of block to stream into it, for the
// benches of the app's Metal rows.
import { longRun } from "../../src/agent-session/acpmux/sim/scenarios";
import type { SimScenario } from "../../src/agent-session/acpmux/sim/script";

const FENCE = "```";

/** One turn's reply: a heading, words with chips, a list, a table and a fence. */
const reply = (turn: number) => `## Part ${turn}

The **north** bed is planted, see \`/garden/beds/part-${turn}.md\` and [the almanac](https://example.com/almanac/${turn}).

- dug \`bed-${turn % 9}\` and *watered* it
- planted ${turn % 30} oaks, as in #${turn + 1}
  1. in two rows
  2. an arm apart

| Bed | Plants |
| --- | ---: |
| north | ${turn % 12} |
| south | ${turn % 7} |

${FENCE}swift
let beds = ${turn % 9}
let paths = beds + 1
${FENCE}

`;

type Chunk = { params?: { update?: { sessionUpdate?: string; content?: { text?: string } } } };

/** `longRun`, each turn's last reply `reply` over its own words. */
export function gardenRun(turns: number): SimScenario {
  const scenario = longRun(turns);
  for (const { msg } of scenario.events) {
    const update = (msg as Chunk | undefined)?.params?.update;
    const content = update?.sessionUpdate === "agent_message_chunk" ? update.content : undefined;
    const turn = /^Turn (\d+)/.exec(content?.text ?? "")?.[1];
    if (content && turn) content.text = reply(Number(turn)) + content.text;
  }
  return scenario;
}

/** Chunk `at` of the reply that streams: paragraphs, a list every 40 chunks and a fence of 20 lines. */
export function gardenChunk(at: number): string {
  const step = at % 100;
  if (step === 60) return `\n\n${FENCE}swift\n`;
  if (step > 60 && step < 80) return `let bed${step} = ${at}\n`;
  if (step === 80) return `${FENCE}\n\n`;
  if (step >= 40 && step < 50) return `${step === 40 ? "\n\n" : ""}- item ${at} of \`/garden/beds/${step}.md\`\n`;
  if (step === 50) return "\n\n";
  if (step % 20 === 19) return `word ${at}.\n\n`;
  return step % 7 === 3 ? `**word ${at}**, and ` : `word ${at}, and `;
}
