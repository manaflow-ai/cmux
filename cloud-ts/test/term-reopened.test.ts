import { afterAll, beforeAll, expect, test } from "bun:test";
import type { FromControl, FromMachine } from "@cloud-ts/protocol";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A person comes back to a terminal whose old shell the control plane is just closing: the same id, a new shell. The old
// shell's end, heard after they came back, was taken for the new one's: the terminal showed nothing and typed nothing
// from then on. The real machine agent; what it says of an end is held back until the person is there again.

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

test("the end of a shell that was closed does not end the terminal its person has opened again meanwhile", async () => {
  const c = app.control;
  const heard = c.onMachineMessage.bind(c);
  const late: (() => void)[] = [];
  c.onMachineMessage = (id, link, m: FromMachine) => void (m.op === "term.exit" ? late.push(() => heard(id, link, m)) : heard(id, link, m));
  const first = await viewer("t1");
  first.type("echo pid-$$-\n");
  await until(() => /pid-\d+-/.test(first.out), "the first shell");
  const pid = Number(/pid-(\d+)-/.exec(first.out)![1]);
  c.termClose("t1");
  await until(() => !alive(pid), "the end of the first shell");
  const second = await viewer("t1");
  await until(() => second.out.length > 0, "the second shell");
  for (const say of late.splice(0)) say();
  second.type("echo pid-$$-\n");
  await until(() => /pid-\d+-/.test(second.out), "what was typed after coming back");
  expect(Number(/pid-(\d+)-/.exec(second.out)![1])).not.toBe(pid);
  // A shell that ends by itself still says so.
  second.type("exit 3\n");
  await until(() => late.length === 1, "the end of the second shell");
  late[0]!();
  expect([first.exits, second.exits]).toEqual([0, 1]);
});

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
