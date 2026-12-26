import { expect, test } from "bun:test";
import type { ToControl } from "@cloud-ts/protocol";
import { terminalArgv } from "../apps/cmux-bridge/src/config.ts";
import { TERM_GIVE_UP_MS, TERM_REJOIN_MS, TERM_REJOIN_QUIET_MS, TERM_WIPE, type TermIo, runTerm, termStatus } from "../apps/cmux-bridge/src/term.ts";

/** The numbering of what is typed, which goes with every open; under another terminal id it is a new one. */
const TYPED = { w: expect.any(String), from: 0 };
const RENAMED = { ...TYPED, instead: expect.any(String) };

const b64 = (s: string) => Buffer.from(s).toString("base64");

function harness(o: { tty?: boolean; state?: "paused" | "ready"; wipe?: boolean; run?: string; shown?: string } = {}) {
  const sent: ToControl[] = [];
  let screen = "";
  const errs: string[] = [];
  const exits: number[] = [];
  let size = { cols: 80, rows: 24 };
  let n = 0;
  const io: TermIo = { tty: o.tty ?? true, out: (d) => (screen += typeof d === "string" ? d : Buffer.from(d).toString()), err: (l) => errs.push(l), size: () => size, exit: (c) => exits.push(c) };
  const run = runTerm({ io, send: (m) => sent.push(m), machineId: "m_1", newTermId: () => `t_${++n}`, threadId: "th_1", state: o.state, wipe: o.wipe, run: o.run, shown: o.shown });
  return { run, sent, errs, exits, screen: () => screen, resizeTo: (cols: number, rows: number) => (size = { cols, rows }) };
}

test("the status line: nothing while it only connects, then waking with the seconds; a sleeping machine says so at once", () => {
  expect(termStatus("ready", 0)).toBeUndefined();
  expect(termStatus(undefined, 1400)).toBeUndefined();
  // Never "Connecting…": an awake machine answers before anything needs saying.
  expect(termStatus("ready", 3900)).toBeUndefined();
  expect(termStatus("ready", 4000)).toBe("Waking the Cloud machine…");
  // The machine list may call a paused machine ready: a long wait is a wake.
  expect(termStatus("ready", 9000)).toBe("Waking the Cloud machine… 9 s");
  expect(termStatus("paused", 0)).toBe("Waking the Cloud machine…");
  expect(termStatus("resuming", 61_000)).toBe("Waking the Cloud machine… 61 s");
  expect(termStatus("booting", 0)).toBe("Starting the Cloud machine…");
});

test("a waking machine: the status shows, typed keys wait, and the shell gets the size and the keys when it answers", () => {
  const h = harness({ state: "paused" });
  expect(h.sent).toEqual([{ op: "term.open", machineId: "m_1", termId: "t_1", cols: 80, rows: 24, threadId: "th_1", has: ["", 0], typed: TYPED }]);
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
    { op: "term.resize", termId: "t_1", cols: 101, rows: 40, wake: false },
    { op: "term.input", termId: "t_1", data: b64("\x0c"), wake: false },
    { op: "term.input", termId: "t_1", data: b64("ls\n") },
  ]);
  // The status line is erased, not left above the prompt.
  expect(h.screen().endsWith("\x1b[H\x1b[2J$ ")).toBe(true);
  h.run.tick(20_000);
  expect(h.screen().endsWith("$ ")).toBe(true);
  h.resizeTo(90, 30);
  h.run.resize();
  expect(h.sent.at(-1)).toEqual({ op: "term.resize", termId: "t_1", cols: 90, rows: 30, wake: false });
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

test("a socket that drops while the machine wakes opens the terminal again under a new id", () => {
  const h = harness({ state: "paused" });
  h.run.socket("open");
  h.run.socket("closed");
  h.run.socket("open");
  expect(h.sent.at(-1)).toEqual({ op: "term.open", machineId: "m_1", termId: "t_2", cols: 80, rows: 24, threadId: "th_1", has: ["", 0], typed: RENAMED });
  // The first open's shell, should it still answer, is not this terminal's.
  h.run.message({ op: "term.data", termId: "t_1", data: b64("old") });
  expect(h.screen()).not.toContain("old");
  h.run.message({ op: "term.data", termId: "t_2", data: b64("$ ") });
  expect(h.screen()).toContain("$ ");
});

/** A terminal whose shell has answered. */
function running() {
  const h = harness();
  h.run.socket("open");
  h.run.message({ op: "term.data", termId: "t_1", data: b64("$ ") });
  h.sent.length = 0;
  return h;
}
const input = (termId: string, text: string) => ({ op: "term.input" as const, termId, data: b64(text) });

test("a socket that closes under a running terminal: the next one opens the same terminal again, and keys wait until it is back", () => {
  const h = running();
  h.run.tick(60_000);
  h.run.socket("closed");
  expect(h.screen()).not.toContain("Cloud terminal:");
  h.run.input(Buffer.from("ls\n"));
  h.run.resize();
  expect(h.sent).toEqual([]);
  h.run.socket("open");
  // The same id: the shell the machine still runs, not a new one.
  expect(h.sent).toEqual([{ op: "term.open", machineId: "m_1", termId: "t_1", cols: 80, rows: 24, threadId: "th_1", has: ["", 0], typed: TYPED }]);
  h.sent.length = 0;
  // Nothing says the terminal is back, so each tick changes the size and sets it back: the shell repaints.
  h.run.tick(60_500);
  expect(h.sent).toEqual([
    { op: "term.resize", termId: "t_1", cols: 80, rows: 23, wake: false },
    { op: "term.resize", termId: "t_1", cols: 80, rows: 24, wake: false },
  ]);
  h.sent.length = 0;
  h.run.message({ op: "term.data", termId: "t_1", data: b64("$ ") });
  expect(h.sent).toEqual([{ op: "term.resize", termId: "t_1", cols: 80, rows: 24, wake: false }, input("t_1", "ls\n")]);
  h.sent.length = 0;
  h.run.tick(61_000);
  h.run.input(Buffer.from("x"));
  expect(h.sent).toEqual([input("t_1", "x")]);
  expect(h.exits).toEqual([]);
});

test("back after a lost connection with nothing typed, it does not ask for its machine to be woken; the first key does", () => {
  const h = running();
  h.run.socket("closed");
  h.run.socket("open");
  h.run.tick(500);
  expect(h.sent.map((m) => [m.op, (m as { wake?: false }).wake])).toEqual([
    ["term.open", false],
    ["term.resize", false],
    ["term.resize", false],
  ]);
  h.sent.length = 0;
  h.run.input(Buffer.from("l"));
  h.run.input(Buffer.from("s"));
  expect(h.sent).toEqual([{ op: "term.open", machineId: "m_1", termId: "t_1", cols: 80, rows: 24, threadId: "th_1", has: ["", 0], typed: TYPED }]);
  h.sent.length = 0;
  h.run.message({ op: "term.data", termId: "t_1", data: b64("$ ") });
  expect(h.sent).toEqual([{ op: "term.resize", termId: "t_1", cols: 80, rows: 24, wake: false }, input("t_1", "l"), input("t_1", "s")]);
});

/** Output with its place, as a control plane sends it to a client that counts. */
const piece = (at: number, text: string, shell = "s1") => ({ op: "term.data" as const, termId: "t_1", data: b64(text), seq: [shell, at] as [string, number] });
function counting() {
  const h = harness();
  h.run.socket("open");
  h.run.message(piece(0, "$ "));
  h.sent.length = 0;
  return h;
}

test("back after a lost connection it says how far it has the output, shows what follows once, and asks for no repaint", () => {
  const h = counting();
  h.run.message(piece(2, "one "));
  h.run.socket("closed");
  h.run.input(Buffer.from("x"));
  h.run.socket("open");
  expect(h.sent).toEqual([{ op: "term.open", machineId: "m_1", termId: "t_1", cols: 80, rows: 24, threadId: "th_1", has: ["s1", 6], typed: TYPED }]);
  h.run.tick(500);
  h.run.tick(1_000);
  expect(h.sent).toHaveLength(1);
  const before = h.screen();
  // It overlaps what is there already.
  h.run.message(piece(2, "one two "));
  h.run.message(piece(10, "three"));
  h.run.message(piece(15, ""));
  expect(h.screen().slice(before.length)).toBe("two three");
  expect(h.sent.slice(1)).toEqual([{ op: "term.resize", termId: "t_1", cols: 80, rows: 24, wake: false }, input("t_1", "x")]);
});

test("nothing was missing: the keys go at the word that says so, and the screen stays as it is", () => {
  const h = counting();
  const before = h.screen();
  h.run.socket("closed");
  h.run.socket("open");
  h.run.input(Buffer.from("x"));
  h.run.message(piece(2, ""));
  expect(h.screen()).toBe(before);
  expect(h.sent.at(-1)).toEqual(input("t_1", "x"));
});

test("some of it is gone for good: a clean screen and a repaint, not half of it", () => {
  const h = counting();
  h.run.socket("closed");
  h.run.socket("open");
  h.sent.length = 0;
  const before = h.screen();
  h.run.message(piece(3_000_000, ""));
  expect(h.screen().slice(before.length)).toBe("\x1b[H\x1b[2J");
  expect(h.sent.filter((m) => m.op === "term.resize").map((m) => (m as { rows: number }).rows)).toEqual([23, 24, 24]);
  h.run.message(piece(3_000_000, "$ "));
  expect(h.screen().slice(before.length)).toBe("\x1b[H\x1b[2J$ ");
  // A new shell counts from the start.
  h.run.message(piece(0, "new$ ", "s2"));
  expect(h.screen()).toEndWith("$ new$ ");
});

test("a terminal opened again under a program that prints nothing gets its keys after a while", () => {
  const h = running();
  h.run.tick(1000);
  h.run.socket("closed");
  h.run.socket("open");
  h.run.input(Buffer.from("q"));
  h.run.tick(1000 + TERM_REJOIN_QUIET_MS - 1);
  expect(h.sent).not.toContainEqual(input("t_1", "q"));
  h.run.tick(1000 + TERM_REJOIN_QUIET_MS);
  expect(h.sent.slice(-2)).toEqual([{ op: "term.resize", termId: "t_1", cols: 80, rows: 24, wake: false }, input("t_1", "q")]);
});

test("a socket that stays away ends the terminal, and one that closes twice opens it twice", () => {
  const h = running();
  h.run.tick(1000);
  h.run.socket("closed");
  h.run.socket("open");
  h.run.socket("closed");
  h.run.tick(2000);
  h.run.socket("open");
  expect(h.sent.filter((m) => m.op === "term.open").map((m) => (m as { termId: string }).termId)).toEqual(["t_1", "t_1"]);
  h.run.socket("closed");
  h.run.tick(2000 + TERM_REJOIN_MS - 1);
  expect(h.screen()).not.toContain("Cloud terminal:");
  h.run.tick(2000 + TERM_REJOIN_MS);
  expect(h.screen()).toContain("Cloud terminal: the connection to the Cloud machine was lost");
});

test("the socket that went still holds the id: the terminal opens under a new one; any other error ends it", () => {
  const h = running();
  h.run.socket("closed");
  h.run.socket("open");
  h.run.message({ op: "error", message: "terminal id taken" });
  expect(h.sent.at(-1)).toEqual({ op: "term.open", machineId: "m_1", termId: "t_2", cols: 80, rows: 24, threadId: "th_1", wake: false, has: ["", 0], typed: RENAMED });
  expect(h.screen()).not.toContain("Cloud terminal:");
  h.run.message({ op: "term.data", termId: "t_2", data: b64("new$ ") });
  expect(h.screen()).toContain("new$ ");
  h.run.message({ op: "error", message: "no machine" });
  expect(h.screen()).toContain("Cloud terminal: no machine");
});

test("--run: the command is typed once the shell answers, after the keys that waited, and never again", () => {
  const h = harness({ run: "ls -la" });
  h.run.socket("open");
  h.run.input(Buffer.from("a"));
  h.run.message({ op: "term.data", termId: "t_1", data: b64("$ ") });
  // No resize: the shell started at this size.
  expect(h.sent.slice(1)).toEqual([input("t_1", "a"), input("t_1", "ls -la\n")]);
  h.sent.length = 0;
  h.run.message({ op: "term.data", termId: "t_1", data: b64("out") });
  h.run.socket("closed");
  h.run.socket("open");
  h.run.message({ op: "term.data", termId: "t_1", data: b64("$ ") });
  expect(h.sent).not.toContainEqual(input("t_1", "ls -la\n"));
});

test("a status line drawn before the terminal started is erased by the shell's first bytes", () => {
  const h = harness({ shown: "Waking the Cloud machine…" });
  h.run.socket("open");
  h.run.message({ op: "term.data", termId: "t_1", data: b64("$ ") });
  // The whole screen, not one row: a pane that got narrower wrapped the line onto two.
  expect(h.screen()).toBe("\x1b[H\x1b[2J$ ");
});

test("the size the open carried is not sent again when the shell answers; another size is, with one redraw before the keys typed ahead", () => {
  const same = harness();
  same.run.socket("open");
  same.run.message({ op: "term.data", termId: "t_1", data: b64("$ ") });
  // The shell started at this size: a second resize to it would only make bash draw its prompt again.
  expect(same.sent.filter((m) => m.op === "term.resize")).toEqual([]);
  // Laid out between the open and the answer (the bug: the prompt twice in a pane 52 wide): the new size, then
  // a redraw, then what was typed meanwhile.
  const moved = harness();
  moved.run.socket("open");
  moved.run.input(Buffer.from("ls\n"));
  moved.resizeTo(52, 30);
  moved.run.message({ op: "term.data", termId: "t_1", data: b64("$ ") });
  expect(moved.sent.slice(1)).toEqual([
    { op: "term.resize", termId: "t_1", cols: 52, rows: 30, wake: false },
    { op: "term.input", termId: "t_1", data: b64("\x0c"), wake: false },
    { op: "term.input", termId: "t_1", data: b64("ls\n") },
  ]);
  // Typed ahead: the screen is the person's from then on.
  moved.resizeTo(40, 30);
  moved.run.resize();
  expect(moved.sent.at(-1)).toEqual({ op: "term.resize", termId: "t_1", cols: 40, rows: 30, wake: false });
});

test("a shell nobody typed into is asked to redraw after a resize, however late; never after a key or with --run", () => {
  const redraw = (h: ReturnType<typeof harness>) => h.sent.filter((m) => m.op === "term.input" && Buffer.from((m as { data: string }).data, "base64").toString() === "\x0c").length;
  const fresh = harness();
  fresh.run.socket("open");
  fresh.run.message({ op: "term.data", termId: "t_1", data: b64("$ ") });
  fresh.resizeTo(40, 24);
  fresh.run.resize();
  expect(redraw(fresh)).toBe(1);
  // After a key the screen is the person's.
  fresh.run.input(Buffer.from("l"));
  fresh.run.resize();
  expect(redraw(fresh)).toBe(1);
  // However late: a tab moved into a split seconds after it opened, or a pane narrowed by a split beside it.
  const late = harness();
  late.run.socket("open");
  late.run.message({ op: "term.data", termId: "t_1", data: b64("$ ") });
  late.run.tick(60_000);
  late.resizeTo(52, 24);
  late.run.resize();
  expect(redraw(late)).toBe(1);
  // `--run`: the command's output is on the screen.
  const ran = harness({ run: "pwd" });
  ran.run.socket("open");
  ran.run.message({ op: "term.data", termId: "t_1", data: b64("$ ") });
  ran.run.resize();
  expect(redraw(ran)).toBe(0);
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
