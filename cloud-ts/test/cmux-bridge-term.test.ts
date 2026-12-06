import { expect, test } from "bun:test";
import type { ToControl } from "@cloud-ts/protocol";
import { terminalArgv } from "../apps/cmux-bridge/src/config.ts";
import { TERM_GIVE_UP_MS, TERM_WIPE, type TermIo, runTerm, termStatus } from "../apps/cmux-bridge/src/term.ts";

const b64 = (s: string) => Buffer.from(s).toString("base64");

function harness(o: { tty?: boolean; state?: "paused" | "ready"; wipe?: boolean } = {}) {
  const sent: ToControl[] = [];
  let screen = "";
  const errs: string[] = [];
  const exits: number[] = [];
  let size = { cols: 80, rows: 24 };
  let n = 0;
  const io: TermIo = { tty: o.tty ?? true, out: (d) => (screen += typeof d === "string" ? d : Buffer.from(d).toString()), err: (l) => errs.push(l), size: () => size, exit: (c) => exits.push(c) };
  const run = runTerm({ io, send: (m) => sent.push(m), machineId: "m_1", newTermId: () => `t_${++n}`, threadId: "th_1", state: o.state, wipe: o.wipe });
  return { run, sent, errs, exits, screen: () => screen, resizeTo: (cols: number, rows: number) => (size = { cols, rows }) };
}

test("the status line: nothing at first, then connecting, then waking with the seconds; a sleeping machine says so at once", () => {
  expect(termStatus("ready", 0)).toBeUndefined();
  expect(termStatus(undefined, 1400)).toBeUndefined();
  expect(termStatus("ready", 2000)).toBe("Connecting to the Cloud machine…");
  // The machine list may call a paused machine ready: a long wait is a wake.
  expect(termStatus("ready", 9000)).toBe("Waking the Cloud machine… 9 s");
  expect(termStatus("paused", 0)).toBe("Waking the Cloud machine…");
  expect(termStatus("resuming", 61_000)).toBe("Waking the Cloud machine… 61 s");
  expect(termStatus("booting", 0)).toBe("Starting the Cloud machine…");
});

test("a waking machine: the status shows, typed keys wait, and the shell gets the size and the keys when it answers", () => {
  const h = harness({ state: "paused" });
  expect(h.sent).toEqual([{ op: "term.open", machineId: "m_1", termId: "t_1", cols: 80, rows: 24, threadId: "th_1" }]);
  expect(h.screen()).toContain("Waking the Cloud machine…");
  h.run.input(Buffer.from("ls\n"));
  // The split was laid out while the machine woke: a resize now would be dropped by the control plane, so none goes.
  h.resizeTo(101, 40);
  h.run.resize();
  expect(h.sent).toHaveLength(1);
  h.run.tick(12_000);
  expect(h.screen()).toContain("Waking the Cloud machine… 12 s");
  h.run.message({ op: "term.data", termId: "t_1", data: b64("$ ") });
  expect(h.sent.slice(1)).toEqual([
    { op: "term.resize", termId: "t_1", cols: 101, rows: 40 },
    { op: "term.input", termId: "t_1", data: b64("ls\n") },
  ]);
  // The status line is erased, not left above the prompt.
  expect(h.screen().endsWith("\r\x1b[2K$ ")).toBe(true);
  h.run.tick(20_000);
  expect(h.screen().endsWith("$ ")).toBe(true);
  h.resizeTo(90, 30);
  h.run.resize();
  expect(h.sent.at(-1)).toEqual({ op: "term.resize", termId: "t_1", cols: 90, rows: 30 });
  h.run.message({ op: "term.exit", termId: "t_1", code: 0 });
  expect(h.exits).toEqual([0]);
});

test("the machine's state learned after the open words the status line", () => {
  const h = harness();
  h.run.tick(600);
  expect(h.screen()).toBe("");
  h.run.machine("paused");
  h.run.tick(700);
  expect(h.screen()).toContain("Waking the Cloud machine…");
});

test("an awake machine that answers at once shows no status, and --clear wipes only before the first bytes", () => {
  const h = harness({ state: "ready", wipe: true });
  h.run.message({ op: "term.data", termId: "t_1", data: b64("$ ") });
  expect(h.screen()).toBe(`${TERM_WIPE}$ `);
});

test("an error stays on the screen until a key, also with --clear", () => {
  const h = harness({ state: "ready", wipe: true });
  h.run.message({ op: "error", message: "no machine" });
  expect(h.screen()).toContain("Cloud terminal: no machine");
  expect(h.screen()).toContain("Press any key to close.");
  expect(h.screen()).not.toContain(TERM_WIPE);
  expect(h.exits).toEqual([]);
  h.run.input(Buffer.from("q"));
  expect(h.exits).toEqual([1]);
});

test("piped: the status is one line on stderr per wording, and an error ends at once", () => {
  const h = harness({ tty: false, state: "paused" });
  h.run.tick(6000);
  h.run.tick(7000);
  expect(h.errs).toEqual(["Waking the Cloud machine…"]);
  expect(h.screen()).toBe("");
  h.run.message({ op: "error", message: "no machine" });
  expect(h.errs.at(-1)).toBe("Cloud terminal: no machine");
  expect(h.exits).toEqual([1]);
});

test("a machine that never answers is given up on, and Ctrl-C gives the wait up", () => {
  const h = harness({ state: "paused" });
  h.run.tick(TERM_GIVE_UP_MS);
  expect(h.screen()).toContain("Cloud terminal: the Cloud machine did not answer");
  const c = harness({ state: "paused" });
  c.run.input(Buffer.from([3]));
  expect(c.sent.at(-1)).toEqual({ op: "term.close", termId: "t_1" });
  expect(c.exits).toEqual([130]);
});

test("a socket that drops while the machine wakes opens the terminal again; one that drops later says the connection was lost", () => {
  const h = harness({ state: "paused" });
  h.run.socket("open");
  h.run.socket("closed");
  h.run.socket("open");
  expect(h.sent.at(-1)).toEqual({ op: "term.open", machineId: "m_1", termId: "t_2", cols: 80, rows: 24, threadId: "th_1" });
  // The first open's shell, should it still answer, is not this terminal's.
  h.run.message({ op: "term.data", termId: "t_1", data: b64("old") });
  expect(h.screen()).not.toContain("old");
  h.run.message({ op: "term.data", termId: "t_2", data: b64("$ ") });
  h.run.socket("closed");
  expect(h.screen()).toContain("Cloud terminal: the connection to the Cloud machine was lost");
});

test("the terminal as argv: env sets the settings unquoted, no --clear, and a command of the person's own has none", () => {
  const env = { CMUX_CLOUD_V2_URL: "https://api.example/v1/cloud/v2", CMUX_CLOUD_V2_TOKEN_COMMAND: `["/Apps/cmux DEV x.app/cmux","--json","auth","token"]`, CMUX_BUILD_SPACE: "dev:x" };
  expect(terminalArgv(env, "/tmp/none", "/Apps/cmux DEV x.app/bridge", true)).toEqual([
    "/usr/bin/env",
    "CMUX_CLOUD_V2_URL=https://api.example/v1/cloud/v2",
    `CMUX_CLOUD_V2_TOKEN_COMMAND=["/Apps/cmux DEV x.app/cmux","--json","auth","token"]`,
    "CMUX_BUILD_SPACE=dev:x",
    "BUN_OPTIONS=",
    "/Apps/cmux DEV x.app/bridge",
    "term",
  ]);
  expect(terminalArgv({ ...env, CMUX_CLOUD_V2_TERM_COMMAND: "my-term" }, "/tmp/none")).toBeUndefined();
});
