// l10n-allow-file: test fixtures.
// A page posted into a chat from outside any turn (`acpmux render`, acpmux
// `server/methods/render_post.rs`) through the client (direct.ts): a `render_card` record draws one
// render row holding the page, as a turn's render call would (rows/RenderRow.tsx); an empty one
// draws nothing.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = {
  window: "window" in scope,
  document: "document" in scope,
  values: { window: scope.window, document: scope.document },
};

beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (saved[key]) scope[key] = saved.values[key];
    else delete scope[key];
});

type Daemon = { record: (target: string, step: unknown, at?: number) => unknown };
type Row = { id: string; kind: string; items?: Array<{ tool?: { title: string; inputSummary?: string } }> };

async function open(extra: unknown[]) {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const socket = new MockAcpmuxSocket(() => Promise.resolve());
  const daemon = socket as unknown as Daemon;
  const steps = [
    { mux: "user_message", msg: { text: "Show me the sidebar." } },
    { mux: "turn_started", msg: {} },
    { mux: "turn_result", msg: { status: "completed" } },
    ...extra,
    { mux: "host_notice", msg: { text: "end of fixture" } },
  ];
  for (const step of steps) daemon.record(mockHost.sessionId!, step);
  let rows: Row[] = [];
  const wakes: Array<() => void> = [];
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      rows = snapshot.rows as Row[];
      for (const wake of wakes.splice(0)) wake();
    },
    undefined,
    () => socket as unknown as WebSocket,
  );
  const until = async (ready: () => boolean) => {
    while (!ready()) await new Promise<void>((resolve) => wakes.push(resolve));
  };
  return { client, until, rows: () => rows };
}

test("a posted page draws one render row with its page and title", async () => {
  const { client, until, rows } = await open([
    { mux: "render_card", msg: { html: "<p>sidebar, after</p>", title: "Sidebar" } },
  ]);
  try {
    await until(() => rows().some((row) => row.kind === "notice"));
    const cards = rows().filter((row) => row.kind === "render");
    expect(cards).toHaveLength(1);
    const tool = cards[0]!.items?.[0]?.tool;
    expect(tool?.title).toBe("render");
    expect(JSON.parse(tool!.inputSummary!)).toEqual({ html: "<p>sidebar, after</p>", title: "Sidebar" });
  } finally {
    client.close();
  }
});

test("an empty page draws nothing", async () => {
  const { client, until, rows } = await open([{ mux: "render_card", msg: { html: "  " } }]);
  try {
    await until(() => rows().some((row) => row.kind === "notice"));
    expect(rows().filter((row) => row.kind === "render")).toHaveLength(0);
  } finally {
    client.close();
  }
});
