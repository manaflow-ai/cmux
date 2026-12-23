// cmux-web-test-timeout: 300
// l10n-allow-file: the page's own words, read back to compare the two transcripts.
// While a turn runs, the app's Metal transcript is told what the page's own transcript shows, as it comes. The
// pane does not draw while only one row moves (pane/paneSnapshot.ts `drawRecord`): a reply's chunk, a command's
// output and a thought go to their own row. Read off the pane's rows, the app's transcript kept a reply's first
// chunk until the turn ended, and its running line, which heard nothing, went on to say the turn waits.
//
// The real pane (`?mock`: the real direct client against the in-page mock daemon) with the app asking for its
// rows; the mock streams one turn of each kind at the pace of a slow model. Ten times a second the test reads
// the end of what the page's transcript shows and the app's list, as the page's posts made it.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-metal-rows-live.test.ts", async () => {
  setDefaultTimeout(280_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/?mock");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  /// What both transcripts read at one moment: the running line, and the words that grow, letters and digits
  /// only (the app has a reply's Markdown source). `tail` is the end of the page's.
  type Sample = { line: string; appLine: string; tail: string; appText: string };
  /// The element whose words grow in the page, and the app's row of them.
  type Watched = { shown: string; kind: "text" | "cmd" | "thought" };

  const EVERY_MS = 100;
  /// The app may be this many samples behind the page: a post on its way, on a slow machine.
  const BEHIND = 5;

  /// The app's side: keeps the list the posts make (metalRows/schema.ts) and reads both, every EVERY_MS.
  const listen = (page: Page, watched: Watched) =>
    page.evaluate(
      ({ watched, every }) => {
        type Row = {
          id: string;
          k: string;
          text?: string;
          cmd?: string;
          label?: string;
          icon?: string;
          state?: string;
          clock?: { before: string };
        };
        const w = window as any;
        const app = { rows: [] as Row[], held: [] as any[], list: -1, posts: 0, samples: [] as unknown[] };
        const answer = ({ method, params }: { method: string; params: { batch: string } }) => {
          if (method !== "pane.metalRows")
            return Promise.resolve({
              ok: false,
              error: { code: "native.unknown_method", message: "not in this test" },
            });
          const { g, ops, part } = JSON.parse(params.batch);
          if (g !== app.list) Object.assign(app, { rows: [], held: [], list: g });
          app.posts += 1;
          app.held.push(...ops);
          for (const op of part ? [] : app.held.splice(0))
            if (op.op === "splice") app.rows.splice(op.at, op.remove, ...op.rows);
            else app.rows[op.at] = { ...app.rows[op.at]!, text: (app.rows[op.at]!.text ?? "") + op.add };
          return Promise.resolve({ ok: true, value: {} });
        };
        w.webkit = { messageHandlers: { agentSession: { postMessage: answer } } };
        w.metalApp = app;
        const words = (text = "") => text.replace(/[^\p{L}\p{N}]+/gu, "");
        const last = (selector: string) => [...document.querySelectorAll(`.acpmux-scroll ${selector}`)].at(-1);
        const said = (node: Element | undefined) => {
          const copy = (node?.querySelector(".cv-status-verb__word") ?? node)?.cloneNode(true) as Element | undefined;
          for (const hidden of copy?.querySelectorAll("[aria-hidden='true']") ?? []) hidden.remove();
          return words(copy?.textContent ?? "");
        };
        const mine = (row: Row) =>
          watched.kind === "text"
            ? row.k === "text"
            : watched.kind === "cmd"
              ? row.cmd !== undefined && row.state === "running"
              : row.icon === "tool.thought" && row.text !== undefined;
        setInterval(() => {
          const live = app.rows.filter((row) => row.k === "live").at(-1);
          app.samples.push({
            line: said(last(".cv-worked--live .cv-thinking")),
            appLine: words(live?.clock?.before || live?.label),
            tail: words(last(watched.shown)?.textContent ?? "").slice(-30),
            appText: words(app.rows.filter(mine).at(-1)?.text),
          });
        }, every);
        document.documentElement.dataset.metalRows = "page";
        window.dispatchEvent(new Event("cmux-metal-rows"));
      },
      { watched, every: EVERY_MS },
    );

  /// Presses the running turn's header in the app, or its running call's line, and waits until it is open there.
  const openInApp = async (page: Page, find: "head" | "line") => {
    await page.waitForFunction(
      (kind) => {
        const rows = (window as any).metalApp.rows as {
          id: string;
          k: string;
          toggle?: string;
          open?: true;
          state?: string;
        }[];
        const row = rows.filter((one) => one.k === kind && one.state === "running" && one.toggle).at(-1);
        if (!row || row.open) return row?.open === true;
        window.dispatchEvent(new CustomEvent("cmux-metal-rows", { detail: { id: row.id, action: row.toggle } }));
        return false;
      },
      find,
      { timeout: 30_000, polling: 250 },
    );
  };

  /// Opens a short chat, has the app ask for its rows, and streams one turn with `run`; the samples from the
  /// turn's first word to its end.
  const streamed = async (
    watched: Watched,
    run: (page: Page, session: string) => Promise<unknown>,
    options: { detail?: string; opens?: ("head" | "line")[] } = {},
  ): Promise<Sample[]> => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}/?mock`);
    await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, { timeout: 60_000 });
    const seeded = await page.evaluate(() => (window as any).cmuxAcpmuxDebug.loadSeed(3, { light: true }));
    expect(seeded.error).toBeUndefined();
    if (options.detail)
      await page.evaluate(
        async ({ session, detail, choice }) => (await import(choice)).setChatDetail(session, detail),
        { session: seeded.session, detail: options.detail, choice: "/conversation/chatDetailChoice.ts" },
      );
    await listen(page, watched);
    await page.waitForFunction(() => (window as any).metalApp.rows.length > 0, null, { timeout: 60_000 });
    const [done] = await Promise.all([
      run(page, seeded.session) as Promise<{ error?: string }>,
      (async () => {
        for (const row of options.opens ?? []) await openInApp(page, row);
      })(),
    ]);
    expect(done.error).toBeUndefined();
    const samples = (await page.evaluate(() => (window as any).metalApp.samples)) as Sample[];
    await page.close();
    const from = samples.findIndex((one) => one.tail.length === 30);
    expect(from, "the page showed the words that stream").toBeGreaterThanOrEqual(0);
    const to = samples.map((one) => one.line !== "").lastIndexOf(true);
    return samples.slice(from, to);
  };

  /// The app has the page's words, and says of the turn what the page says, BEHIND samples late at most.
  const follows = (samples: readonly Sample[]) => {
    const later = (at: number) => samples.slice(at, at + BEHIND + 1);
    const words = samples.flatMap(({ tail }, at) =>
      at + BEHIND < samples.length && !later(at).some((one) => one.appText.includes(tail)) ? [`${at}: ${tail}`] : [],
    );
    const lines = samples.flatMap(({ line }, at) =>
      line && later(at).length > BEHIND && later(at).every((one) => one.line === line && !one.appLine.includes(line))
        ? [`${at}: ${line}, not ${samples[at]!.appLine}`]
        : [],
    );
    const lengths = new Set(samples.map(({ appText }) => appText.length));
    console.log(
      `METAL-ROWS-LIVE ${JSON.stringify({ samples: samples.length, lengths: lengths.size, words: words.length, lines: lines.length, said: [...new Set(samples.map(({ line }) => line))], app: [...new Set(samples.map(({ appLine }) => appLine))] })}`,
    );
    expect(samples.length, "samples while the turn ran").toBeGreaterThan(40);
    expect(words.slice(0, 5), "words the page shows that the app does not have").toEqual([]);
    expect(lines.slice(0, 5), "what the page's running line says and the app's does not").toEqual([]);
    expect(lengths.size, "times the app's words grew").toBeGreaterThan(20);
  };

  test("a reply's words reach the app as they stream, and its running line says Writing", async () => {
    const samples = await streamed({ shown: ".cv-reply :is(p, li)", kind: "text" }, (page) =>
      page.evaluate(() =>
        (window as any).cmuxAcpmuxDebug.loadRun({
          seconds: 9,
          chunk_chars: 12,
          chunk_ms: 120,
          tool_every: 0,
          scroll_speed: 0,
        }),
      ),
    );
    follows(samples);
  });

  /// A turn that starts a command and goes on to a second one, which its running line names. The page shows what
  /// a command prints while it runs only on the first one's own line.
  const twoCommands = (page: Page, session: string) =>
    page.evaluate(
      async ({ target, client }) => {
        const mock = (await import(client)).MockAcpmuxSocket.live;
        const call = (toolCallId: string, command: string) =>
          mock.emit(target, {
            update: {
              sessionUpdate: "tool_call",
              toolCallId,
              kind: "execute",
              title: command,
              status: "in_progress",
              rawInput: { command },
            },
          });
        const ends = (toolCallId: string) =>
          mock.emit(target, { update: { sessionUpdate: "tool_call_update", toolCallId, status: "completed" } });
        mock.touch(target, { status: "running", indicator: "working" });
        mock.emit(target, { mux: "user_message", msg: { text: "Run the checks and build it." } });
        mock.emit(target, { mux: "turn_started" });
        call("prints", "bun run checks");
        mock.emit(target, {
          update: {
            sessionUpdate: "agent_message_chunk",
            content: { type: "text", text: "The checks run. The build starts beside them." },
          },
        });
        call("named", "bun run build");
        let output = "";
        for (let tick = 1; tick <= 75; tick += 1) {
          // fixed-wait: the pace the command prints at, which the app has to keep up with.
          await new Promise((next) => setTimeout(next, 120));
          output += `check ${tick} passed\n`;
          mock.emit(target, {
            update: {
              sessionUpdate: "tool_call_update",
              toolCallId: "prints",
              status: "in_progress",
              content: [{ type: "content", content: { type: "text", text: output } }],
            },
          });
        }
        ends("prints");
        ends("named");
        mock.emit(target, { mux: "turn_result", msg: { status: "completed" } });
        mock.touch(target, { status: "idle", indicator: "done" });
        return {};
      },
      { target: session, client: "/mock.ts" },
    );

  test("a running command's output reaches the app as it prints", async () => {
    const samples = await streamed({ shown: ".cv-shell__body", kind: "cmd" }, twoCommands, {
      opens: ["head", "line"],
    });
    follows(samples);
  });

  test("a thought reaches the app as it streams", async () => {
    const samples = await streamed(
      { shown: ".cv-thought__text", kind: "thought" },
      (page) =>
        page.evaluate(() =>
          (window as any).cmuxAcpmuxDebug.loadRun({
            seconds: 14,
            chunk_chars: 12,
            chunk_ms: 120,
            tool_every: 0,
            scroll_speed: 0,
            stream_kind: "thought",
          }),
        ),
      { detail: "thinking", opens: ["head"] },
    );
    follows(samples);
  });
});
