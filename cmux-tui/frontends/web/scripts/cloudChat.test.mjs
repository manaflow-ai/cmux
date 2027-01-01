import { describe, expect, it } from "vitest";
import { CloudChat, readChat, unanswered, worthKeeping } from "./cloudChat.mjs";

const settle = () => new Promise((resolve) => setTimeout(resolve));
const entry = (seq, kind = "text", extra = {}) => ({ seq, kind, turn: "t", text: `r${seq}`, ...extra });

/** A chat over a host that answers as `answers[op]` says. */
function rig(saved = {}, answers = {}) {
  const asked = [];
  const kept = [];
  const world = { link: "up", notice: "", thread: undefined, name: "Site" };
  const chat = new CloudChat({
    saved,
    request: async (op, fields) => {
      asked.push({ op, ...fields });
      const answer = answers[op];
      const given = typeof answer === "function" ? await answer(fields) : answer;
      if (!given) throw new Error("cmux Cloud is not connected");
      return given;
    },
    now: () => world,
    keep: (value) => kept.push(value),
    defer: (then) => then(),
  });
  const states = [];
  const page = {};
  return { chat, world, asked, kept, states, page, open: () => chat.open(page, (state) => states.push(state)) };
}

describe("sending", () => {
  it("sends once with what was picked, and fixes the agent", async () => {
    const { chat, asked, open } = rig({ agent: "codex" }, { send: { type: "accepted" } });
    open();
    chat.perform("configure", { effort: "high", mode: "ask" });
    chat.perform("model", { model: "gpt-x" });
    chat.perform("submit", { text: "Hi" });
    chat.perform("submit", { text: "Again" });
    expect(chat.state()).toMatchObject({ busy: true, sent: true, pending: { text: "Hi" }, draft: "Again" });
    await settle();
    const sends = asked.filter(({ op }) => op === "send");
    expect(sends).toHaveLength(1);
    expect(sends[0]).toMatchObject({ agent: "codex", model: "gpt-x", effort: "high", mode: "ask", text: "Hi" });
    expect(chat.state().pending).toBeUndefined();
    chat.perform("agent", { agent: "claude" });
    expect(chat.state().agent).toBe("codex");
  });
  it("gives a refused message back as the draft", async () => {
    const { chat, open } = rig({}, { send: { type: "error", text: "No credit" } });
    open();
    const { draftEpoch } = chat.state();
    chat.perform("submit", { text: "Hi" });
    chat.perform("draft", { text: "more" });
    await settle();
    expect(chat.state()).toMatchObject({ draft: "Hi\nmore", notice: "No credit", busy: false, sent: false });
    expect(chat.state().draftEpoch).toBeGreaterThan(draftEpoch);
  });
  it("asks what became of a lost message, and tries again under the same id", async () => {
    let lost = true;
    const answers = { send: () => (lost ? null : { type: "accepted" }), delivery: { type: "unknown" } };
    const { chat, asked, open } = rig({}, answers);
    open();
    chat.perform("submit", { text: "Hi" });
    await settle();
    expect(chat.state()).toMatchObject({ retryable: true, busy: false, pending: { text: "Hi" } });
    lost = false;
    chat.perform("retry");
    await settle();
    const ids = asked.filter(({ op }) => op !== "watch").map(({ op, id }) => [op, id]);
    expect(ids.map(([op]) => op)).toEqual(["send", "delivery", "send"]);
    expect(new Set(ids.map(([, id]) => id)).size).toBe(1);
    expect(chat.state().pending).toBeUndefined();
  });
  it("follows a message that was on its way when the bridge stopped", async () => {
    const pending = { id: "0".repeat(32), text: "Hi", agent: "claude" };
    const { chat, asked, open } = rig({ agent: "claude", pending }, { delivery: { type: "accepted" } });
    open();
    await settle();
    expect(asked[0]).toMatchObject({ op: "delivery", id: pending.id });
    expect(chat.state()).toMatchObject({ sent: true, agent: "claude" });
  });
  it("sends nothing while Cloud is away, and keeps the words", async () => {
    const { chat, world, asked, open } = rig();
    world.link = "down";
    open();
    chat.perform("submit", { text: "Hi" });
    await settle();
    expect(asked).toEqual([]);
    expect(chat.state()).toMatchObject({ link: "offline", draft: "Hi" });
  });
});

describe("the page's calls", () => {
  it("takes only known agents, levels, permissions and model names", () => {
    const { chat, open } = rig();
    open();
    chat.perform("agent", { agent: "sh" });
    chat.perform("configure", { effort: "max", mode: "root" });
    chat.perform("model", { model: "a b; rm" });
    chat.perform("constructor", {});
    chat.perform("draft", { text: 4 });
    expect(chat.state()).toMatchObject({
      agent: "codex",
      effort: "",
      mode: "",
      model: "",
      draft: "",
      notice: "@badModel",
    });
    chat.perform("agent", { agent: "claude" });
    expect(chat.state()).toMatchObject({ agent: "claude", efforts: [], modes: [] });
    chat.perform("configure", { effort: "high" });
    expect(chat.state().effort).toBe("");
  });
  it("answers only the question that is open", async () => {
    const { chat, world, asked, open } = rig({ sent: true }, { answer: { type: "ok" }, watch: { entries: [] } });
    world.thread = { state: "waiting", turn: "t" };
    open();
    await settle();
    chat.entry(entry(1, "question", { id: "q1" }));
    expect(chat.state().question).toMatchObject({ id: "q1" });
    chat.perform("answer", { id: "other", text: "yes" });
    chat.perform("answer", { id: "q1", text: "yes" });
    await settle();
    expect(asked.filter(({ op }) => op === "answer")).toEqual([{ op: "answer", id: "q1", text: "yes" }]);
  });
  it("finds the newest question with no answer in this turn", () => {
    const ask = (seq, id, turn = "t") => entry(seq, "approval", { id, turn });
    expect(unanswered([ask(1, "a", "old"), ask(2, "b"), entry(3, "answer", { id: "b" })], "t")).toBeNull();
    expect(unanswered([ask(2, "b"), ask(3, "c"), entry(4, "answer", { id: "c" })], "t")).toMatchObject({ id: "b" });
  });
});

describe("the log", () => {
  it("sends a page only the rows it lacks, and all again when older ones came", async () => {
    const answers = {
      watch: { entries: [entry(5), entry(6)], more: true },
      history: { entries: [entry(3), entry(4)], more: false },
    };
    const { chat, world, states, open } = rig({ sent: true }, answers);
    world.thread = { state: "idle", turn: "t" };
    open();
    await settle();
    expect(states.at(-1)).toMatchObject({ after: 0, more: true });
    chat.entry(entry(7));
    expect(states.at(-1)).toMatchObject({ after: 6, rows: [{ seq: 7 }] });
    chat.perform("history");
    await settle();
    expect(states.at(-1).rows.map(({ seq }) => seq)).toEqual([3, 4, 5, 6, 7]);
    expect(states.at(-1)).toMatchObject({ after: 0, more: false });
  });
  it("stops with its last page", () => {
    const { chat, page, open } = rig();
    open();
    expect(chat.leave({})).toBe(false);
    expect(chat.leave(page)).toBe(true);
    expect(chat.watched).toBe(false);
  });
});

it("reads what it kept with care, and keeps only what the host does not know", () => {
  expect(readChat(null)).toMatchObject({ agent: "codex", pending: null, sent: false });
  const odd = readChat({
    agent: "claude",
    effort: "high",
    model: "$(x)",
    pending: { id: "../x", text: "a" },
    draft: 7,
  });
  expect(odd).toMatchObject({ agent: "claude", effort: "", model: "", pending: null, draft: "" });
  expect(worthKeeping(readChat({ sent: true }))).toBe(false);
  expect(worthKeeping(readChat({ sent: true, draft: "x" }))).toBe(true);
});
