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
    sessionId, resume, messages, hold, cwd, close, send: send!,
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
      m.send({ op: "ext", ns: "move", type: "release", id: "release", body: { sessionId: m.sessionId } });
      await until(() => m.messages.some((e) => e.op === "ext" && e.type === "release.result"));
      const ack = m.messages.find((e) => e.op === "ext" && e.type === "release.result");
      expect(ack?.op === "ext" && ack.body).toEqual({ ok: true });
      expect(m.saved()).toBeNull();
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
}
