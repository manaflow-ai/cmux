// One Cloud chat as the Mac app's own Cloud chat page wants it (webviews/src/pages/cloud-studio,
// state.ts `StudioState`): its log, what the person picked, and the message on its way. The rules are
// the Mac's (CmuxNextCloudUI/WorkspaceDevice: StudioChatReact, StudioConversation), so a chat acts the
// same in both. No I/O of its own (cloudChat.test.mjs).
import { AGENTS, newKey } from "./cloudState.mjs";

const NAMES = { codex: "Codex", claude: "Claude Code", opencode: "OpenCode", pi: "Pi", agy: "Antigravity" };
const AGENT_LIST = AGENTS.map((id) => ({ id, name: NAMES[id] }));
// Only Codex takes a reasoning level and a permission mode from the Cloud helper.
const EFFORTS = ["low", "medium", "high", "xhigh"];
const MODES = ["read-only", "ask", "deny", "workspace"];
const MODEL = /^[a-zA-Z0-9][a-zA-Z0-9_./:+@-]{0,159}$/;
const LINK = { up: "online", connecting: "starting", down: "offline", signin: "signin" };
const BUSY = ["starting", "running", "waiting", "stopping"];
const PAGE = 160;
const TEXT_BYTES = 256 << 10;
const DRAFT_LENGTH = 1 << 20;

const text = (value, max) => (typeof value === "string" && value.length <= max ? value : "");
const one = (value, list) => (list.includes(value) ? value : "");

/** What is kept of a chat between pages, with anything unreadable left out. */
export function readChat(value) {
  const { agent, model, effort, mode, draft, pending, sent } = value ?? {};
  const id = one(agent, AGENTS) || AGENTS[0];
  const codex = id === "codex";
  const waits = /^[0-9a-f]{32}$/.test(pending?.id ?? "") && text(pending.text, DRAFT_LENGTH);
  return {
    agent: id,
    model: MODEL.test(model ?? "") ? model : "",
    effort: codex ? one(effort, EFFORTS) : "",
    mode: codex ? one(mode, MODES) : "",
    draft: text(draft, DRAFT_LENGTH),
    // A message keeps what it was sent with, so trying again sends the same one.
    pending: waits
      ? { ...readChat({ ...pending, pending: null, draft: "" }), id: pending.id, text: pending.text }
      : null,
    sent: sent === true,
  };
}

/** Whether there is anything the host does not already know. */
export const worthKeeping = ({ model, effort, mode, draft, pending, sent }) =>
  Boolean(model || effort || mode || draft || pending) || !sent;

const row = ({ seq, at, kind, turn, id, label, text: body, choices }) => ({
  seq,
  at: Number.isSafeInteger(at) ? at : 0,
  kind: String(kind ?? ""),
  turn: String(turn ?? ""),
  id: String(id ?? ""),
  label: String(label ?? ""),
  text: String(body ?? ""),
  choices: Array.isArray(choices) ? choices.map(String) : [],
});

/** The newest question or approval of this turn that nobody answered. */
export function unanswered(rows, turn) {
  const answered = new Set();
  for (const entry of rows.toReversed()) {
    if (entry.turn !== turn) continue;
    if (entry.kind === "answer") answered.add(entry.id);
    if (["approval", "question"].includes(entry.kind) && !answered.has(entry.id)) return entry.id ? entry : null;
  }
  return null;
}

export class CloudChat {
  #rows = new Map();
  #through = 0;
  #more = false;
  #problem = "";
  #retryable = false;
  #withdraws = false;
  #sending = false;
  #answering = false;
  #epoch = 0;
  /** Each page that shows it, with the rows it holds. */
  #pages = new Map();
  #timer = null;

  /** `request(op, fields)` asks the host about this chat; `now()` is what the rest of the link knows:
   * `{link, notice, thread, name}`; `keep(saved)` stores; `defer(then)` runs a moment later, once. */
  constructor({ saved, request, now, keep, defer }) {
    this.saved = readChat(saved);
    Object.assign(this, { request, now, keep, defer });
  }

  get watched() {
    return this.#pages.size > 0;
  }
  shows(page) {
    return this.#pages.has(page);
  }
  get #online() {
    return this.now().link === "up";
  }
  get #busy() {
    return BUSY.includes(this.now().thread?.state);
  }
  #sorted() {
    return [...this.#rows.values()].sort((a, b) => a.seq - b.seq);
  }
  #change(patch) {
    this.saved = { ...this.saved, ...patch };
    this.keep(this.saved);
    this.publish();
  }

  open(page, push) {
    this.#pages.set(page, { push, first: 0, last: 0, count: 0 });
    this.#tell(this.#pages.get(page));
    void this.#watch();
    if (this.saved.pending) void this.#reconcile();
  }
  /** True when that was its last page. */
  leave(page) {
    if (!this.#pages.delete(page) || this.watched) return false;
    this.#rows.clear();
    this.#through = 0;
    this.#more = false;
    return true;
  }

  publish() {
    if (!this.watched || this.#timer) return;
    // One state for a burst of reply chunks, as on the Mac.
    this.#timer = true;
    this.defer(() => {
      this.#timer = null;
      for (const page of this.#pages.values()) this.#tell(page);
    });
  }
  /** Only the rows this page lacks. Older history, a filled gap or a new log send all again. */
  #tell(page) {
    const all = this.#sorted();
    const fresh = all.filter(({ seq }) => seq > page.last);
    const extends_ = page.count > 0 && all[0]?.seq === page.first && all.length === page.count + fresh.length;
    const after = extends_ ? page.last : 0;
    Object.assign(page, { first: all[0]?.seq ?? 0, last: all.at(-1)?.seq ?? 0, count: all.length });
    page.push(this.state(after, extends_ ? fresh : all));
  }

  state(after = 0, rows = this.#sorted()) {
    const { link, notice, thread, name } = this.now();
    const { agent, model, effort, mode, draft, pending, sent } = this.saved;
    const online = link === "up";
    const question = online && thread?.state === "waiting" ? unanswered(this.#sorted(), thread.turn) : null;
    return {
      workspace: name,
      agent,
      agents: AGENT_LIST,
      model,
      effort,
      mode,
      efforts: agent === "codex" ? EFFORTS : [],
      modes: agent === "codex" ? MODES : [],
      draft,
      draftEpoch: this.#epoch,
      after,
      rows,
      more: this.#more,
      ...(pending ? { pending: { id: pending.id, text: pending.text } } : {}),
      sent: sent || pending !== null,
      busy: this.#busy || (pending !== null && !this.#retryable),
      stopping: thread?.state === "stopping" || this.#withdraws,
      link: LINK[link] ?? "offline",
      notice: (online ? "" : notice) || this.#problem,
      retryable: this.#retryable,
      ...(question ? { question } : {}),
    };
  }

  /** The host's news about this chat. */
  entry(entry) {
    if (!this.watched) return;
    this.#merge([entry]);
    this.publish();
  }
  thread(thread) {
    if (!this.saved.sent) this.#change({ sent: true, agent: one(thread.agent, AGENTS) || this.saved.agent });
    if (thread.turn && thread.turn === this.saved.pending?.id) this.#accepted(thread.turn);
    this.publish();
  }
  /** The link came or went. */
  linked() {
    this.publish();
    if (!this.#online) return;
    if (this.watched) void this.#watch();
    if (this.saved.pending) void this.#reconcile();
  }

  #merge(entries, whole = false) {
    const rows = entries.filter(({ seq }) => Number.isSafeInteger(seq) && seq > 0).map(row);
    if (!rows.length) return;
    if (whole) this.#through = rows[0].seq - 1;
    for (const entry of rows) this.#rows.set(entry.seq, entry);
    while (this.#rows.has(this.#through + 1)) this.#through += 1;
  }
  async #read(op, fields) {
    const answer = await this.request(op, { limit: PAGE, ...fields }).catch(() => null);
    return answer?.type === "error" || !this.watched ? null : answer;
  }
  async #watch() {
    if (!this.#online || !this.now().thread) return;
    const after = this.#through;
    const page = await this.#read("watch", { after, before: 0 });
    if (!page) return;
    if (after === 0) this.#more = page.more === true;
    this.#merge(page.entries ?? [], after === 0);
    this.publish();
    if (after > 0 && page.more === true && this.#through > after) await this.#watch();
  }
  async #older() {
    const first = this.#sorted()[0]?.seq;
    if (!this.#more || !first || !this.#online) return;
    const page = await this.#read("history", { after: 0, before: first });
    if (!page) return;
    this.#more = page.more === true;
    this.#merge(page.entries ?? []);
    this.publish();
  }

  #say(problem) {
    this.#problem = String(problem).slice(0, 1024);
    this.publish();
  }
  #accepted(id) {
    if (this.saved.pending?.id !== id) return;
    const stops = this.#withdraws;
    this.#retryable = false;
    this.#withdraws = false;
    this.#problem = "";
    this.#change({ pending: null, sent: true });
    if (stops) this.#cancel();
    else void this.#watch();
  }
  #backToDraft() {
    const { pending, draft } = this.saved;
    if (!pending) return;
    this.#retryable = false;
    this.#withdraws = false;
    this.#problem = "";
    // The page takes a draft it did not type only when this moves.
    this.#epoch += 1;
    this.#change({ draft: pending.text + (draft ? `\n${draft}` : ""), pending: null });
  }

  #submit(words) {
    this.saved = { ...this.saved, draft: words };
    const refuse = (problem) => {
      this.#epoch += 1;
      this.#problem = problem;
      this.#change({});
    };
    if (!words.trim()) return;
    if (!this.#online || this.saved.pending || this.#busy) return refuse(this.#problem);
    if (Buffer.byteLength(words) > TEXT_BYTES) return refuse("@tooLong");
    const { agent, model, effort, mode } = this.saved;
    this.#problem = "";
    this.#change({ pending: { id: newKey(), text: words, agent, model, effort, mode }, draft: "" });
    void this.#deliver();
  }
  async #deliver() {
    const { pending } = this.saved;
    if (!pending || !this.#online || this.#sending) return;
    this.#sending = true;
    this.#retryable = false;
    this.publish();
    const { id, text: words, agent, model, effort, mode } = pending;
    const answer = await this.request("send", { id, agent, model, effort, mode, text: words }).catch(() => null);
    this.#sending = false;
    if (this.saved.pending?.id !== id) return;
    if (answer?.type === "accepted") return this.#accepted(id);
    if (answer?.type === "error") {
      this.#backToDraft();
      return this.#say(answer.text || "@sendFailed");
    }
    // No answer: it may have gone. Ask before anything is sent again.
    this.#say("@waiting");
    await this.#reconcile();
  }
  /** Asks what became of the message on its way, or takes it back. */
  async #reconcile() {
    const { pending } = this.saved;
    if (!pending || !this.#online || (this.#sending && !this.#withdraws)) return;
    const op = this.#withdraws ? "withdraw" : "delivery";
    const answer = await this.request(op, { id: pending.id }).catch(() => null);
    if (this.saved.pending?.id !== pending.id) return;
    if (answer?.type === "accepted") return this.#accepted(pending.id);
    if (answer?.type === "withdrawn") return this.#backToDraft();
    this.#retryable = answer?.type === "unknown";
    this.#withdraws = false;
    this.#say(this.#retryable ? "@noReceipt" : "@noCheck");
  }
  #cancel() {
    if (!this.#online) return;
    if (this.saved.pending) {
      this.#withdraws = true;
      this.publish();
      void this.#reconcile();
    } else if (this.#busy) void this.request("cancel", { id: this.now().thread.turn }).catch(() => undefined);
  }
  async #answer(id, words) {
    const asked = this.state().question?.id;
    if (!this.#online || this.#answering || !words || id !== asked) return;
    this.#answering = true;
    const answer = await this.request("answer", { id, text: words }).catch(() => ({ type: "error" }));
    this.#answering = false;
    if (answer.type === "error") this.#say(answer.text || "@answerFailed");
  }

  /** One call of the page. Anything it may not do now changes nothing; the page is told the state. */
  perform(op, params) {
    const { agent, pending, sent } = this.saved;
    const open = !this.#busy && !pending;
    const given = params ?? {};
    switch (op) {
      case "draft":
        if (typeof given.text === "string" && given.text.length <= DRAFT_LENGTH) {
          this.saved = { ...this.saved, draft: given.text };
          this.keep(this.saved);
        }
        return;
      case "submit":
        return this.#submit(text(given.text, DRAFT_LENGTH));
      case "cancel":
        return this.#cancel();
      case "retry":
        return void (this.#retryable && this.#deliver());
      case "answer":
        return void this.#answer(given.id, text(given.text, 32 << 10));
      case "history":
        return void this.#older();
      case "agent":
        // The first message fixes the agent on the host.
        if (!sent && !pending && given.agent !== agent && AGENTS.includes(given.agent))
          this.#change({ agent: given.agent, model: "", effort: "", mode: "" });
        return this.publish();
      case "configure":
        if (agent === "codex" && open) {
          const { effort, mode } = given;
          this.#change({
            ...(effort === "" || EFFORTS.includes(effort) ? { effort } : {}),
            ...(mode === "" || MODES.includes(mode) ? { mode } : {}),
          });
        }
        return this.publish();
      case "model": {
        const model = typeof given.model === "string" ? given.model.trim() : null;
        if (model === null || !open) return this.publish();
        if (model && !MODEL.test(model)) return this.#say("@badModel");
        this.#problem = "";
        return this.#change({ model });
      }
    }
  }
}
