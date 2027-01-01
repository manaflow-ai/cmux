import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import type { FromMachine, ToMachine } from "@cloud-ts/protocol";
import { removeDir, tempDir } from "./tmp.ts";

async function until(ready: () => boolean) {
  const end = Date.now() + 10_000;
  while (!ready()) {
    if (Date.now() > end) throw new Error("machine did not answer");
    await Bun.sleep(5);
  }
}

// A restarted machine, its local session index and the CLI's separate saved transcript.
async function machine(agent: "gemini" | "antigravity") {
  const home = tempDir("saved-session");
  const cwd = join(home, "project");
  const index = join(home, "chats", ".sessions.json");
  const log = join(home, "log");
  const hold = join(home, "hold");
  const holdNew = join(home, "hold-new");
  const sessionId = "s_saved";
  const resume = { agent, cwd, acpSessionId: "saved" };
  mkdirSync(cwd);
  mkdirSync(join(home, "chats"));
  writeFileSync(index, JSON.stringify({ [sessionId]: resume }));
  writeFileSync(join(home, "saved.json"), JSON.stringify({ cwd, profile: "owner", prompts: ["first"] }));
  const messages: FromMachine[] = [];
  let send: ((m: ToMachine) => void) | undefined;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch: (req, srv) => (srv.upgrade(req) ? undefined : new Response("no", { status: 400 })),
    websocket: {
      message(ws, data) {
        if (typeof data !== "string") return;
        const msg = JSON.parse(data) as FromMachine;
        if (msg.op === "hello") {
          send = (m) => ws.send(JSON.stringify(m));
          send({ op: "link.seq", seq: null });
        }
        messages.push(msg);
      },
    },
  });
  const fake = "bun " + resolve(import.meta.dir, "fake-acp.ts");
  const proc = Bun.spawn(["bun", resolve(import.meta.dir, "../apps/machine/src/main.ts")], {
    env: {
      PATH: process.env.PATH, HOME: home, CLOUD_TS_HOME: home, CLOUD_TS_LOCAL: "1", CLOUD_TS_WARM: "",
      CLOUD_TS_MACHINE_ID: "m_fixture", CLOUD_TS_MACHINE_TOKEN: "fixture", CLOUD_TS_CONTROL: `ws://127.0.0.1:${server.port}/v1/machine`,
      CLOUD_TS_GEMINI_ACP: fake, CLOUD_TS_ANTIGRAVITY_ACP: fake, FAKE_ACP_LOG: log, FAKE_ACP_STATE: home,
      FAKE_ACP_HELD_PID: join(home, "held.pid"), FAKE_ACP_HOLD_NEW: holdNew,
      FAKE_ACP_PROFILE: "owner", FAKE_ACP_HOLD_INIT: hold, FAKE_ACP_FLAGS: "ignoreterm",
    },
    stdout: "ignore", stderr: "ignore",
  });
  const close = async () => {
    proc.kill();
    await proc.exited;
    server.stop(true);
    removeDir(home);
  };
  try {
    await until(() => !!send);
  } catch (e) {
    await close();
    throw e;
  }
  return {
    sessionId, resume, messages, hold, holdNew, cwd, close, send: send!,
    texts: () => messages.flatMap((e) => e.op === "session.event" && e.ev.t === "text" ? [e.ev.text] : []),
    ended: (id: string) => messages.some((e) => e.op === "session.event" && e.ev.t === "turn_end" && e.ev.id === id),
    transcript: (id: string) => JSON.parse(readFileSync(join(home, id + ".json"), "utf8")).prompts,
    heldAdapterExited() {
      const file = join(home, "held.pid");
      if (!existsSync(file)) return false;
      const pid = Number(readFileSync(file, "utf8"));
      if (!Number.isInteger(pid) || pid < 1) return false;
      try {
        process.kill(pid, 0); // existence check only
        return false;
      } catch (e) {
        return (e as NodeJS.ErrnoException).code === "ESRCH";
      }
    },
    async release(clearThroughAck = false) {
      send!({ op: "ext", ns: "move", type: "release", id: "release", body: { sessionId } });
      await until(() => messages.some((e) => e.op === "ext" && e.type === "release.result"));
      const ack = messages.find((e) => e.op === "ext" && e.type === "release.result");
      expect(ack?.op === "ext" && ack.body).toEqual({ ok: true });
      expect(JSON.parse(readFileSync(index, "utf8"))[sessionId]).toBeNull();
      if (clearThroughAck && ack) messages.splice(0, messages.indexOf(ack) + 1);
    },
    saved: () => JSON.parse(readFileSync(index, "utf8"))[sessionId],
    methods: () => existsSync(log) ? readFileSync(log, "utf8").split("\n") : [],
    prompt: (mid: string, hint = resume) => send!({ op: "session.prompt", mid, promptId: mid, sessionId, text: "!previous", resume: hint }),
    finished: () => messages.some((m) => m.op === "session.event" && (m.ev.t === "turn_end" || m.ev.t === "error")),
  };
}

for (const agent of ["gemini", "antigravity"] as const) {
  const other = agent === "gemini" ? "antigravity" : "gemini";
  for (const fault of ["other harness", "missing folder"]) {
    test(`${agent}: reject ${fault} on restart, then retry the saved chat`, async () => {
      const m = await machine(agent);
      try {
        if (fault === "missing folder") renameSync(m.cwd, m.cwd + ".away");
        m.prompt("blocked", fault === "other harness" ? { ...m.resume, agent: other } : m.resume);
        await until(m.finished);
        expect(m.messages.some((e) => e.op === "session.event" && e.ev.t === "error")).toBe(true);
        expect(m.saved()).toEqual(m.resume);
        expect(m.methods()).toEqual([]);
        if (fault === "missing folder") {
          expect(existsSync(m.cwd)).toBe(false);
          renameSync(m.cwd + ".away", m.cwd);
        } else {
          m.messages.length = 0;
          m.send({ op: "session.start", sessionId: m.sessionId, agent: other, resume: { ...m.resume, agent: other }, prompt: "blocked" });
          await until(m.finished);
          expect(m.messages.some((e) => e.op === "session.event" && e.ev.t === "error")).toBe(true);
          expect(m.saved()).toEqual(m.resume);
          expect(m.methods()).toEqual([]);
        }
        m.messages.length = 0;
        m.prompt("retry");
        await until(m.finished);
        expect(m.messages.some((e) => e.op === "session.event" && e.ev.t === "text" && e.ev.text === "first")).toBe(true);
        expect(m.methods().filter((s) => s.startsWith("session/"))).toEqual(["session/load", "session/prompt"]);
        expect(m.saved().acpSessionId).toBe("saved");
        m.messages.length = 0;
        m.prompt("wrong-live", { ...m.resume, agent: other });
        await until(m.finished);
        expect(m.messages.some((e) => e.op === "session.event" && e.ev.t === "error")).toBe(true);
        expect(m.methods().filter((s) => s === "session/prompt")).toHaveLength(1);
      } finally {
        await m.close();
      }
    }, 25_000);
  }

  test(`${agent}: cancelling a recovering prompt leaves the original session available`, async () => {
    const m = await machine(agent);
    try {
      writeFileSync(m.hold, "");
      m.prompt("cancelled");
      await until(() => m.methods().includes("initialize"));
      m.send({ op: "session.cancel", sessionId: m.sessionId, mid: "cancel" });
      await until(() => m.messages.some((e) => e.op === "session.got" && e.mid === "cancel"));
      unlinkSync(m.hold);
      await until(m.finished);
      expect(m.messages.some((e) => e.op === "session.event" && e.ev.t === "turn_end" && e.ev.stop === "cancelled")).toBe(true);
      expect(m.methods()).not.toContain("session/prompt");
      expect(m.saved().acpSessionId).toBe("saved");
      m.messages.length = 0;
      m.prompt("retry");
      await until(m.finished);
      expect(m.methods().filter((s) => s === "session/prompt")).toHaveLength(1);
    } finally {
      await m.close();
    }
  }, 25_000);

  test(`${agent}: release during initialization cannot restore the session or run its waiting prompt`, async () => {
    const m = await machine(agent);
    try {
      writeFileSync(m.hold, "");
      m.prompt("stale");
      await until(() => m.methods().includes("initialize"));
      await m.release();
      unlinkSync(m.hold);
      // This second prompt must observe the release even if the first is still waiting for initialize.
      m.prompt("late");
      await until(m.finished);
      expect(m.saved()).toBeNull();
      expect(m.methods().filter((s) => s.startsWith("session/"))).toEqual([]);
      expect(m.messages.some((e) => e.op === "session.ready")).toBe(false);
      m.messages.length = 0;
      m.send({ op: "session.start", sessionId: m.sessionId, agent, prompt: "fresh", promptId: "new" });
      await until(m.finished);
      expect(m.methods().filter((s) => s.startsWith("session/"))).toEqual(["session/new", "session/prompt"]);
      expect(m.saved().acpSessionId).not.toBe("saved");
    } finally {
      await m.close();
    }
  }, 25_000);

  test(`${agent}: an old prompt cannot join a replacement while opening or live`, async () => {
    const m = await machine(agent);
    try {
      m.prompt("first");
      await until(() => m.ended("first"));
      await m.release(true);
      writeFileSync(m.hold, "");
      m.send({ op: "session.start", sessionId: m.sessionId, agent, prompt: "fresh", promptId: "new" });
      await until(() => m.methods().filter((s) => s === "initialize").length === 2);
      m.prompt("old-opening");
      await until(() => m.messages.some((e) => e.op === "session.got" && e.mid === "old-opening"));
      unlinkSync(m.hold);
      await until(() => m.ended("new"));
      const replacement = m.saved();
      expect(replacement.acpSessionId).not.toBe("saved");
      m.prompt("old-live");
      m.prompt("valid", replacement);
      m.prompt("valid", replacement); // transport retry
      await until(() => m.ended("valid"));
      expect(m.transcript(replacement.acpSessionId)).toEqual(["fresh", "!previous"]);
      expect(m.texts()).toEqual(["fresh", "fresh"]);
      expect(m.messages.filter((e) => e.op === "session.event" && e.ev.t === "error")).toHaveLength(2);
      expect(m.saved()).toEqual(replacement);
    } finally {
      await m.close();
    }
  }, 25_000);

  test(`${agent}: release stops a replacement waiting for session/new`, async () => {
    const m = await machine(agent);
    try {
      await m.release(true);
      writeFileSync(m.holdNew, "");
      m.send({ op: "session.start", sessionId: m.sessionId, agent, prompt: "blocked", promptId: "new" });
      await until(() => m.methods().includes("session/new"));
      await m.release(true);
      await until(m.heldAdapterExited);
      expect(m.saved()).toBeNull();
      expect(m.methods()).not.toContain("session/prompt");
      expect(m.messages.some((e) => e.op === "session.ready")).toBe(false);
    } finally {
      await m.close();
    }
  }, 25_000);

  test(`${agent}: release silences and reaps a live adapter that ignores SIGTERM`, async () => {
    const m = await machine(agent);
    try {
      writeFileSync(m.hold, ""); // the held process installs the ignoreterm handler
      m.send({ op: "session.prompt", sessionId: m.sessionId, resume: m.resume, text: "!slow 800", mid: "old", promptId: "old" });
      await until(() => m.methods().includes("initialize"));
      unlinkSync(m.hold);
      await until(() => m.texts().includes("tick0 "));
      await m.release(true);
      m.send({ op: "session.start", sessionId: m.sessionId, agent, prompt: "fresh", promptId: "new" });
      await until(() => m.ended("new") && m.methods().includes("SIGTERM"));
      expect(m.texts()).toEqual(["fresh"]);
      await until(m.heldAdapterExited);
      const replacement = m.saved();
      m.prompt("next", replacement);
      await until(() => m.ended("next"));
      expect(m.texts()).toEqual(["fresh", "fresh"]);
      expect(m.ended("old")).toBe(false);
      expect(m.messages.some((e) => e.op === "session.event" && e.ev.t === "error")).toBe(false);
    } finally {
      await m.close();
    }
  }, 25_000);

  test(`${agent}: losing the project during initialize blocks load until an explicit retry`, async () => {
    const m = await machine(agent);
    try {
      writeFileSync(m.hold, "");
      m.prompt("blocked");
      await until(() => m.methods().includes("initialize"));
      renameSync(m.cwd, m.cwd + ".away");
      unlinkSync(m.hold);
      await until(m.finished);
      expect(m.methods().filter((s) => s.startsWith("session/"))).toEqual([]);
      expect(m.messages.some((e) => e.op === "session.event" && e.ev.t === "error")).toBe(true);
      expect(m.saved()).toEqual(m.resume);
      expect(existsSync(m.cwd)).toBe(false);
      renameSync(m.cwd + ".away", m.cwd);
      m.prompt("retry");
      await until(() => m.ended("retry"));
      expect(m.texts()).toEqual(["first"]);
      expect(m.methods().filter((s) => s.startsWith("session/"))).toEqual(["session/load", "session/prompt"]);
      renameSync(m.cwd, m.cwd + ".away");
      m.prompt("missing-live");
      await until(() => m.ended("missing-live"));
      expect(m.transcript("saved")).toEqual(["first", "!previous"]);
    } finally {
      await m.close();
    }
  }, 25_000);
}
