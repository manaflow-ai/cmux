// The bridge's link to cmux Cloud: one run of this Mac's Cloud helper (`studio stream`, JSON lines
// both ways, the Mac's own pairing and sign-in) while a page is open, and the web's own layout file.
// Opening a terminal or sending a message is what makes a workspace on the host; a closed page only
// stops watching, and nothing here deletes anything there.
import { spawn } from "node:child_process";
import { mkdirSync, readdirSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { CloudChat, worthKeeping } from "./cloudChat.mjs";
import {
  cloudCommand,
  emptyWeb,
  handle,
  inputBytes,
  mergeWorks,
  newKey,
  projectCloud,
  readMac,
  readWeb,
  signInUrl,
} from "./cloudState.mjs";

const REQUEST_MS = 90_000;
const SIGN_IN_MS = 10 * 60_000;
const INPUT_BYTES = 32_768;
const HELD_BYTES = 1 << 20;
const KEEP_MS = 400;
const between = (low, value, high) => Math.min(high, Math.max(low, Math.trunc(value) || 0));

export class CloudLink {
  link = { state: "connecting" };
  workspaces = [];
  #works = [];
  #web = emptyWeb();
  #mac = readMac("");
  #macSeen = "";
  #team = null;
  #host = { works: new Map(), threads: new Map(), shells: new Map() };
  #child = null;
  #wanted = false;
  #retry = null;
  #delay = 1000;
  #waiting = new Map();
  /** Open terminals: key to who watches it and what was typed before its shell answered. */
  #shells = new Map();
  /** Chats a page showed, or whose message is on its way (cloudChat.mjs). */
  #chats = new Map();
  #keepSoon = null;
  #login = null;

  /** `helper` is the program, `stateDir` this service's own folder, `macDir` where the Mac app keeps
   * its Cloud layout (read only), `changed` is called when the sidebar may differ. */
  constructor({ helper, stateDir, macDir, changed }) {
    Object.assign(this, { helper, stateDir, macDir, changed });
  }

  start() {
    this.#wanted = true;
    if (this.#child) return;
    clearTimeout(this.#retry);
    const child = this.#run(["studio", "stream"]);
    this.#child = child;
    let held = "";
    let complaint = "";
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (data) => {
      const lines = (held + data).split("\n");
      held = lines.pop();
      for (const line of lines) if (line) this.#receive(JSON.parse(line));
    });
    child.stderr.on("data", (data) => (complaint = `${complaint}${data}`.slice(-2000)));
    child.stdin.on("error", () => undefined);
    const ended = () => {
      if (this.#child !== child) return;
      this.#child = null;
      const lost = new Error("cmux Cloud is not connected");
      for (const { reject } of this.#waiting.values()) reject(lost);
      for (const [tab, { watcher }] of this.#shells)
        watcher.push({ t: "fail", surface: handle(tab), code: "cloud-lost" });
      this.#shells.clear();
      if (!this.#wanted) return;
      this.#say({ state: /sign in/i.test(complaint) ? "signin" : "down" });
      this.#retry = setTimeout(() => this.start(), this.#delay);
      this.#delay = Math.min(30_000, this.#delay * 2);
    };
    child.on("error", ended);
    child.on("close", ended);
  }

  stop() {
    this.#wanted = false;
    clearTimeout(this.#retry);
    this.link = { state: "connecting" };
    if (this.#keepSoon) this.#keep(this.#web);
    // A sign-in goes on: confirming it in another tab is what hid the page.
    this.#child?.kill();
  }

  #run(args) {
    return spawn(this.helper, args, {
      env: { HOME: homedir(), PATH: "/usr/bin:/bin:/usr/sbin:/sbin" },
      stdio: ["pipe", "pipe", "pipe"],
    });
  }

  #say(link) {
    this.link = link;
    for (const chat of this.#chats.values()) chat.linked();
    this.changed();
  }

  #send(packet) {
    if (!this.#child?.stdin.writable) throw new Error("cmux Cloud is not connected");
    this.#child.stdin.write(`${JSON.stringify(packet)}\n`);
  }

  #request(packet) {
    const request = newKey();
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => settle(reject)(new Error("cmux Cloud did not answer")), REQUEST_MS);
      const settle = (then) => (value) => {
        clearTimeout(timer);
        this.#waiting.delete(request);
        then(value);
      };
      this.#waiting.set(request, { resolve: settle(resolve), reject: settle(reject) });
      try {
        this.#send({ ...packet, request });
      } catch (error) {
        settle(reject)(error);
      }
    });
  }

  #file() {
    return join(this.stateDir, `cloud-${this.#team}.json`);
  }

  #keep(web) {
    this.#web = web;
    clearTimeout(this.#keepSoon);
    this.#keepSoon = null;
    if (!this.#team) return;
    mkdirSync(this.stateDir, { recursive: true, mode: 0o700 });
    writeFileSync(`${this.#file()}.new`, JSON.stringify(web), { mode: 0o600 });
    renameSync(`${this.#file()}.new`, this.#file());
  }

  /** The Mac app's layout, read again only when it saved a new one. */
  #readMac() {
    try {
      const files = readdirSync(this.macDir)
        .filter((name) => /^lark-[0-9a-f]{32}-desktop\.json$/.test(name))
        .map((name) => ({ path: join(this.macDir, name), at: statSync(join(this.macDir, name)).mtimeMs }))
        .sort((a, b) => b.at - a.at);
      const seen = files[0] ? `${files[0].path}:${files[0].at}` : "";
      if (seen === this.#macSeen) return;
      this.#macSeen = seen;
      this.#mac = readMac(files[0] ? readFileSync(files[0].path, "utf8") : "");
    } catch {
      // No Mac layout to show: the web's own and the host's chats still do.
    }
  }

  /** Brings `workspaces` up to date with the host, the Mac and the web. */
  refresh() {
    this.#readMac();
    this.#works = mergeWorks(this.#mac, this.#web, this.#host);
    this.workspaces = projectCloud(this.#works, this.#host, this.#web);
  }

  /** How many times `cloud-reopen` can bring something back. */
  get closed() {
    return this.#web.closed.length;
  }

  async command(cmd, args) {
    if (cmd === "cloud-sign-in") return { url: await this.#signIn() };
    if (cmd === "cloud-retry") {
      if (!this.#child) this.start();
      return {};
    }
    if (cmd === "cloud-warm") {
      // The person opened the menu: the host readies one shell, as it does for the Mac app.
      if (this.link.state === "up") void this.#request({ op: "warm", shell: true, limit: 1 }).catch(() => undefined);
      return {};
    }
    this.refresh();
    const plan = cloudCommand(cmd, args, { works: this.#works, web: this.#web, host: this.#host });
    if (!plan) throw new Error("this command is not available for Cloud");
    if (cmd !== "first-message" && plan.surface !== undefined && this.link.state !== "up")
      throw new Error("cmux Cloud is not connected");
    if (plan.send) await this.#ask(plan.send);
    // A chat may have kept something while the host answered.
    if (plan.web) this.#keep({ ...plan.web, chats: this.#web.chats });
    this.changed();
    return { surface: plan.surface };
  }

  async #ask(packet) {
    const answer = await this.#request(packet);
    if (answer.type === "error") throw new Error(answer.text || "cmux Cloud refused");
    return answer;
  }

  /** The address where the person confirms this Mac's Cloud sign-in; the helper then waits for it. */
  #signIn() {
    this.#login?.kill();
    const child = this.#run(["studio", "login", "--no-open"]);
    this.#login = child;
    const limit = setTimeout(() => child.kill(), SIGN_IN_MS);
    return new Promise((resolve, reject) => {
      let output = "";
      child.stderr.on("data", (data) => {
        output = `${output}${data}`.slice(-4000);
        const url = signInUrl(output);
        if (url) resolve(url);
      });
      child.on("error", reject);
      child.on("close", (code) => {
        clearTimeout(limit);
        if (this.#login === child) this.#login = null;
        reject(new Error("cmux Cloud sign-in did not start"));
        if (code !== 0 || !this.#wanted) return;
        this.#delay = 1000;
        this.start();
      });
    });
  }

  #find(surface) {
    for (const work of this.#works)
      for (const pane of work.panes)
        for (const tab of pane.tabs)
          if (handle(tab.id) === surface) return { work: work.id, tab: tab.id, kind: tab.kind, set: tab };
    return null;
  }

  /** One page's message about one Cloud surface; `watcher.push` answers it. */
  async receive(watcher, message) {
    const { t, surface } = message;
    const place = this.#find(surface);
    if (!place) return watcher.push({ t: "fail", surface, code: "cloud-lost" });
    const { tab } = place;
    try {
      if (t === "open") return this.#open(watcher, place, message);
      if (t === "shut") return this.#shut(watcher, place);
      if (t === "studio" && place.kind === "chat")
        return this.#chat(place).open(watcher, (state) => watcher.push({ t: "studio", surface, state }));
      if (t === "studio-op") {
        const chat = this.#chats.get(tab);
        return chat?.shows(watcher) ? chat.perform(message.op, message.params) : undefined;
      }
      const shell = this.#shells.get(tab);
      if (shell?.watcher !== watcher) return;
      if (t === "size") {
        Object.assign(shell, { cols: between(2, message.cols, 500), rows: between(2, message.rows, 250) });
        if (shell.live)
          this.#send({ op: "resize", work: place.work, tab: place.tab, cols: shell.cols, rows: shell.rows });
      } else if (t === "in" && typeof message.data === "string") {
        const bytes = inputBytes(message.data, message);
        if (shell.live) this.#type(place, bytes);
        else if (shell.held.length + bytes.length <= HELD_BYTES) shell.held = Buffer.concat([shell.held, bytes]);
      }
    } catch (error) {
      watcher.push({ t: "fail", surface, error: error.message });
    }
  }

  /** The chat of one tab, made when a page first shows it. */
  #chat({ work, tab, set }) {
    const known = this.#chats.get(tab);
    if (known) return known;
    const chat = new CloudChat({
      saved: this.#web.chats[tab] ?? set,
      request: (op, fields) => this.#request({ op, work, tab, ...fields }),
      now: () => ({
        link: this.link.state,
        notice: "",
        thread: this.#host.threads.get(tab),
        name: this.workspaces.find(({ key }) => key === `cloud:${work}`)?.name ?? "",
      }),
      keep: (saved) => {
        const { [tab]: _, ...chats } = this.#web.chats;
        this.#web = { ...this.#web, chats: worthKeeping(saved) ? { ...chats, [tab]: saved } : chats };
        this.#keepSoon ??= setTimeout(() => this.#keep(this.#web), KEEP_MS);
      },
      defer: (then) => setTimeout(() => then(), 25),
    });
    this.#chats.set(tab, chat);
    const thread = this.#host.threads.get(tab);
    if (thread) chat.thread(thread);
    return chat;
  }

  #type(place, bytes) {
    for (let at = 0; at < bytes.length; at += INPUT_BYTES)
      this.#send({
        op: "input",
        work: place.work,
        tab: place.tab,
        data: bytes.subarray(at, at + INPUT_BYTES).toString("base64"),
      });
  }

  #open(watcher, place, { surface, cols, rows }) {
    const old = this.#shells.get(place.tab);
    if (old && old.watcher !== watcher) old.watcher.push({ t: "ended", surface, code: "cloud-taken" });
    const size = { cols: between(2, cols || 80, 500), rows: between(2, rows || 24, 250) };
    const request = newKey();
    this.#shells.set(place.tab, {
      watcher,
      request,
      live: false,
      held: Buffer.alloc(0),
      frame: [],
      asked: size,
      ...size,
    });
    try {
      this.#send({ op: "terminal", work: place.work, tab: place.tab, request, ...size });
    } catch {
      this.#shells.delete(place.tab);
      watcher.push({ t: "fail", surface, code: "cloud-lost" });
    }
  }

  #shut(watcher, place) {
    const { tab } = place;
    if (this.#shells.get(tab)?.watcher === watcher) {
      const { live, request } = this.#shells.get(tab);
      this.#shells.delete(tab);
      if (this.#child)
        this.#send(
          live
            ? { op: "detach", work: place.work, tab: place.tab }
            : { op: "cancelClaim", work: place.work, tab: place.tab, id: request },
        );
    }
    const chat = this.#chats.get(tab);
    if (!chat?.leave(watcher)) return;
    if (this.#child && this.#host.threads.has(tab)) this.#send({ op: "unwatch", work: place.work, tab });
    // A message on its way is still followed; all else is kept in the file.
    if (!chat.saved.pending) this.#chats.delete(tab);
  }

  /** A page closed: its shells and agents keep running. */
  leave(watcher) {
    const mine = [
      ...[...this.#shells].filter(([, shell]) => shell.watcher === watcher),
      ...[...this.#chats].filter(([, chat]) => chat.shows(watcher)),
    ];
    for (const [tab] of mine) {
      const place = this.#find(handle(tab));
      if (place) this.#shut(watcher, place);
      else {
        this.#shells.delete(tab);
        this.#chats.delete(tab);
      }
    }
  }

  #receive(event) {
    const { type, tab, request } = event;
    if (type === "hello") {
      this.#delay = 1000;
      if (this.#team !== event.stats.team && /^[\w.-]{1,100}$/.test(event.stats.team)) {
        this.#team = event.stats.team;
        this.#chats.clear();
        try {
          this.#web = readWeb(readFileSync(this.#file(), "utf8"));
        } catch {
          this.#web = emptyWeb();
        }
      }
      void this.#list().catch(() => this.#child?.kill());
      return;
    }
    for (const work of [...(event.workspaces ?? []), ...(event.workspace ? [event.workspace] : [])]) {
      const first = !this.#host.works.has(work.id);
      this.#host.works.set(work.id, work);
      const wanted = this.#web.titles[work.id];
      if (wanted && first && !work.title)
        void this.#request({ op: "renameWork", work: work.id, text: wanted }).catch(() => undefined);
      this.changed();
    }
    for (const thread of [...(event.threads ?? []), ...(event.thread ? [event.thread] : [])]) {
      const old = this.#host.threads.get(thread.tab);
      if (old && old.seq > thread.seq) continue;
      this.#host.threads.set(thread.tab, thread);
      this.#chats.get(thread.tab)?.thread(thread);
      if (old?.state !== thread.state || old?.title !== thread.title) this.changed();
    }
    const shell = this.#shells.get(tab);
    if (shell) this.#shellEvent(event, shell);
    if (type === "event" && event.entry) this.#chats.get(tab)?.entry(event.entry);
    this.#waiting.get(request)?.resolve(event);
  }

  #shellEvent(event, shell) {
    const { type, tab, work, request } = event;
    const surface = handle(tab);
    const { watcher } = shell;
    const lose = (message) => {
      this.#shells.delete(tab);
      watcher.push({ surface, ...message });
    };
    const mine = request === shell.request;
    if (type === "replayPart" && mine) shell.frame.push(Buffer.from(event.data, "base64"));
    else if (type === "replay" && mine) {
      const data = Buffer.concat([...shell.frame, Buffer.from(event.data ?? "", "base64")]).toString("base64");
      const { asked, cols, rows, held } = shell;
      Object.assign(shell, { live: true, frame: [], held: Buffer.alloc(0) });
      watcher.push({ t: "vt", surface, replay: true, ...asked, data });
      if (cols !== asked.cols || rows !== asked.rows) this.#send({ op: "resize", work, tab, cols, rows });
      this.#type({ work, tab }, held);
      this.#name(tab, event.text);
    } else if (type === "output" && shell.live) watcher.push({ t: "vt", surface, data: event.data });
    else if (type === "title") this.#name(tab, event.text);
    else if (type === "exit") lose({ t: "ended" });
    else if (type === "detached") lose({ t: "ended", code: "cloud-taken" });
    else if (type === "error" && mine) lose({ t: "fail", error: event.text });
  }

  #name(tab, name) {
    // A shell the host restored names the program that ran it, not itself.
    const shown = !name || name.startsWith("/proc/") ? "bash" : name;
    if (this.#host.shells.get(tab) === shown) return;
    this.#host.shells.set(tab, shown);
    this.changed();
  }

  /** What the host has; each chat then reads on from where it is (`linked`). */
  async #list() {
    this.#host.works.clear();
    this.#host.threads.clear();
    await this.#ask({ op: "list", limit: 500 });
    this.refresh();
    this.#say({ state: "up" });
  }
}
