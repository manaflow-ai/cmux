// l10n-allow-file: a generated agent chat for a DEV check, not shipped UI.
// Writes the bench`s agy-shaped chat (godFixture.ts `gemini` shape) as an acpmux session bundle (`acpmux.bundle.v1`:
// session.json, manifest.json, events/000001.ndjson), for `acpmux session import DIR` into a DEV build`s daemon: the
// chat the scroll-up bench reads, drawn by the real app. Usage: bun bench/agyBundle.ts OUT_DIR [TURNS]
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { godLog } from "./godFixture";

const out = process.argv[2]!;
const turns = Number(process.argv[3] ?? 100);
const log = godLog("small", { turns, shape: "gemini" });
const id = "01a25f00-0000-7000-8000-00000000a6e1";
const agentSession = "agy-scroll-up-fixture";
const dir = join(out, id);
mkdirSync(join(dir, "events"), { recursive: true });
const lines = log.events.map((record, index) => {
  const { sessionId: _drop, ...rest } = record as Record<string, unknown>;
  const msg = rest.msg as { params?: { sessionId?: string } } | undefined;
  if (msg?.params && "sessionId" in msg.params) msg.params.sessionId = agentSession;
  return JSON.stringify({ ...rest, seq: index + 1 });
});
writeFileSync(join(dir, "events", "000001.ndjson"), `${lines.join("\n")}\n`);
const at = (log.events.at(-1) as { at: number }).at;
const prompts = log.events.filter((record) => (record as { kind: string }).kind === "user_message").length;
writeFileSync(
  join(dir, "session.json"),
  JSON.stringify(
    {
      schema: "acpmux.session.v1",
      id,
      name: "agy-scroll-up",
      nameGiven: true,
      title: "agy scroll-up fixture",
      harness: "agy",
      family: "antigravity",
      agentSessionFamily: "non-claude",
      agentSessionId: agentSession,
      agentInfo: { name: "antigravity", title: "Antigravity", version: "1.0.0" },
      cwd: "/tmp",
      status: "closed",
      createdAt: (log.events[0] as { at: number }).at,
      updatedAt: at,
      eventCount: lines.length,
      lastSeq: lines.length,
      turnCount: prompts,
    },
    null,
    2,
  ),
);
writeFileSync(
  join(dir, "manifest.json"),
  JSON.stringify(
    { schema: "acpmux.bundle.v1", id, harness: null, eventCount: lines.length, lastSeq: lines.length, native: [] },
    null,
    2,
  ),
);
console.log(`${dir} ${lines.length} records, ${prompts} prompts`);
