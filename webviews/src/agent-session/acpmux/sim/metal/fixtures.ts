// l10n-allow-file: made-up chat text for the Metal transcript's differential check, not shipped UI.
// The differential check's fixed chats (sim/metal/README.md): two invented Codex chats in the shapes of the dogfood
// chat the Metal half broke on (a reply the person wrote into mid-sentence, the reply going on under the same
// message after the agent read it, then parallel shell calls whose commands are long heredocs, some failed, their
// output streamed), one still running and one cancelled; the committed shrunk failures; and the chat simulator's
// scenarios and recorded chats, each as records.
import { existsSync, readdirSync, readFileSync } from "node:fs";
import type { EventRecord } from "../../eventRecord";
import { SCENARIOS } from "../scenarios";
import { type Chat, type Step, records } from "./streams";

// Every word, command and path below is invented for this check (a seed library's inventory); only the shapes
// follow the chat the Metal half broke on.
const REPORT =
  "# Spring inventory of the Alder Street seed library\n\nThe library holds 412 jars across six shelves. Beans and " +
  "squash fill the lower two, the herbs sit by the window, and the rare tomatoes live in the cold drawer. Volunteers " +
  "logged 37 jars borrowed since March, and 29 came back with seed saved from the harvest. Germination tests on the " +
  "returned lots ran at **81%**, close to last year. The weakest shelf is the brassicas: three of its jars are";
const AFTER = " *\u201Cunlabeled since the move\u201D*, so their ages are a guess.\n\nA";
/** Where the person's message lands: mid-word inside an italic quote (open), or at a space, so the words after the
 *  read start with one (stopped). */
const split = (end: "open" | "cancelled") =>
  end === "open"
    ? { before: `${REPORT} *\u201Cunlab`, after: AFTER.slice(" *\u201Cunlab".length) }
    : { before: REPORT, after: AFTER };

const cutsOf = (text: string, every: number) => {
  const out: number[] = [];
  let at = 0;
  for (const codePoint of text) {
    at += codePoint.length;
    if (at % every === 0 && at < text.length) out.push(at);
  }
  return out;
};

const script = (name: string, count: number, wide: boolean) =>
  [`tee /tmp/seedlib/${name} > /dev/null <<'PY'`,
    ...Array.from({ length: count }, (_, index) =>
      wide && index % 9 === 4
        ? `SHELF_${index} = "${"=".repeat(160)}"  # jar row ${index}`
        : `tally(jars, ${index}, age=${index % 7})  # lot ${index}`),
    "PY", `python3 /tmp/seedlib/${name} --check`].join("\n");

const lines = (count: number, prefix: string) =>
  Array.from({ length: count }, (_, index) => `${prefix} ${index}: ok`).join("\n");

/** The broken chat's shapes: `end` decides whether the turn is still running (no turn result) or was stopped. */
function steeredHeredoc(end: "open" | "cancelled"): Chat {
  const shell = (input: string, output: string, failed: boolean, parallel: boolean): Step => ({
    k: "tool", tool: "execute", input, output, failed, parallel,
    deltas: output ? output.split("\n").map((line) => `${line}\n`).slice(0, 12) : undefined,
  });
  const { before, after } = split(end);
  return {
    name: `steered-heredoc-${end}`,
    family: "codex",
    turns: [
      { opener: { k: "prompt", text: "how many jars does the seed library hold?" }, end: { k: "completed" },
        steps: [{ k: "say", text: "412, on six shelves.", cuts: [], message: 1 }] },
      {
        opener: { k: "prompt", text: "write up the spring inventory for the newsletter" },
        end: { k: end },
        steps: [
          { k: "think", text: "Group the jars by shelf first.", cuts: [5] },
          { k: "say", text: before, cuts: cutsOf(before, 23), message: 2 },
          { k: "steer", text: "also flag every jar older than five years", read: true },
          { k: "say", text: after, cuts: cutsOf(after, 11), message: 2 },
          { k: "say", text: "I\u2019ll tally the jar ages with a short script and list the old ones.", cuts: [9, 30], message: 3 },
          shell(script("tally.py", 300, true), lines(40, "tallied shelf"), false, true),
          shell(script("ages.py", 110, false), "tee: /tmp/seedlib/ages.py: Permission denied", true, false),
          shell("ls -l /tmp/seedlib", lines(6, "-rw-r--r--  1 volunteer  wheel"), false, false),
          shell(`python3 -c "${"import json; json.load(open('/tmp/seedlib/jars.json')); ".repeat(24)}"`, "", true, false),
          shell(script("flags.py", 60, false), "", false, false),
        ],
      },
    ],
  };
}

export type Fixture = { name: string; family: string; sessionId: string; records: EventRecord[]; chat?: Chat };

const CAP = 400;

const fromChat = (chat: Chat): Fixture => {
  const out = records(chat);
  return { name: chat.name, family: chat.family, sessionId: out[0]?.sessionId ?? "", records: out, chat };
};

const fromRecords = (name: string, list: EventRecord[]): Fixture => {
  const created = list.find((record) => record.kind === "created")?.msg as { harness?: string } | undefined;
  const capped = list.slice(0, CAP);
  return { name, family: created?.harness ?? "claude", sessionId: capped[0]?.sessionId ?? "", records: capped };
};

const here = new URL("../../../../../test/fixtures/", import.meta.url);

const ndjson = (path: string) =>
  readFileSync(new URL(path, here), "utf8").split("\n").filter((line) => line.trim()).map((line) => JSON.parse(line) as EventRecord);

/** Every fixed chat, in a stable order. */
export function fixtures(): Fixture[] {
  const out: Fixture[] = [fromChat(steeredHeredoc("open")), fromChat(steeredHeredoc("cancelled"))];
  const shrunk = new URL("metal-diff/", here);
  for (const file of (existsSync(shrunk) ? readdirSync(shrunk) : []).filter((name) => name.endsWith(".json")).sort()) {
    const saved = JSON.parse(readFileSync(new URL(file, shrunk), "utf8")) as { chat: Chat };
    out.push(fromChat({ ...saved.chat, name: `min/${file.replace(/\.json$/, "")}` }));
  }
  for (const scenarioName of Object.keys(SCENARIOS).sort()) {
    const scenario = SCENARIOS[scenarioName]!();
    out.push({ ...fromRecords(`scenario/${scenarioName}`, scenario.events), family: scenario.family ?? "claude", sessionId: scenario.sessionId });
  }
  for (const path of ["chat-sim/steer-messages.ndjson", "chat-sim/ask74-opencode-probe.ndjson", "claude-turn-groups.ndjson",
    "chat-sim/leo-0522-midturn-inbox.ndjson", "chat-sim/replay-lane-session.ndjson"])
    out.push(fromRecords(`recorded/${path}`, ndjson(path)));
  out.push(fromRecords("recorded/adopted-codex-turn", JSON.parse(readFileSync(new URL("adopted-codex-turn.events.json", here), "utf8"))));
  return out;
}
