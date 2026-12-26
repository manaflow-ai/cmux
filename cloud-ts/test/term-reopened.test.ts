import { afterAll, beforeAll, expect, test } from "bun:test";
import type { FromControl } from "@cloud-ts/protocol";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A person comes back to a terminal whose old shell is still closing: the same id, a new shell. What they typed at once
// went into the old one, which did nothing with it any more. The real machine agent.

const dir = tempDir("term-reopened");
let app: Awaited<ReturnType<typeof start>>;
let machineId: string;
beforeAll(async () => {
  app = await start({ port: 0, dataDir: dir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, log: () => {} });
  machineId = (await app.control.createMachine({ size: "sm" })).id;
  await app.control.waitLink(machineId);
});
afterAll(() => {
  app.stop();
  removeDir(dir);
});

async function until(f: () => boolean, what: string, ms = 10_000) {
  const end = performance.now() + ms;
  while (!f()) {
    if (performance.now() > end) throw new Error(`timeout: ${what}`);
    await Bun.sleep(5);
  }
}

async function viewer(termId: string) {
  const t = { out: "", exits: 0, type: (s: string) => app.control.termInput(termId, Buffer.from(s).toString("base64")) };
  const sub = {
    principal: null,
    send(m: FromControl) {
      if (m.op === "term.data") t.out += Buffer.from(m.data, "base64").toString();
      if (m.op === "term.exit") t.exits++;
    },
  };
  await app.control.termOpen(machineId, termId, 200, 24, sub);
  return t;
}

const alive = (pid: number) => {
  try {
    return process.kill(pid, 0);
  } catch {
    return false;
  }
};

test("what is typed while the closed shell still ends goes to the new one, at the size it was given last", async () => {
  const first = await viewer("t2");
  // It does not mind the hangup: it is there until the agent kills it.
  first.type("trap '' HUP; echo pid-$$-\n");
  await until(() => /pid-\d+-/.test(first.out), "the first shell");
  const pid = Number(/pid-(\d+)-/.exec(first.out)![1]);
  app.control.termClose("t2");
  const second = await viewer("t2");
  app.control.termResize("t2", 133, 41);
  second.type("echo pid-$$-; stty size\n");
  await until(() => /pid-\d+-[^]*41 133/.test(second.out), "what was typed at once");
  expect(Number(/pid-(\d+)-/.exec(second.out)![1])).not.toBe(pid);
  expect([alive(pid), first.exits, second.exits]).toEqual([false, 0, 0]);
});
