import { describe, expect, test } from "bun:test";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { mcpCall } from "./mcpCalls";
import { renderCall, renderContentKey, renderId, renderPages, renderVersions, type RenderPage } from "./renderCall";
import { noteKeptPrefix } from "./prefixFlatMap";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

function tool(overrides: Partial<Tool>): Tool {
  return {
    id: "t1",
    title: "cmux.render",
    kind: "other",
    status: "completed",
    ...overrides,
  };
}

describe("renderCall", () => {
  test("reads inline html render tool calls", () => {
    const html = "<title>Demo</title><p>Hello</p>";
    const call = renderCall(
      tool({
        inputSummary: JSON.stringify({ html }),
        output: JSON.stringify({ rendered: true, id: renderId(html) }),
      }),
    );
    expect(call).toEqual({ html, title: "Demo", id: renderId(html) });
  });

  test("reads path-backed render tool calls without inline html", () => {
    const call = renderCall(
      tool({
        inputSummary: JSON.stringify({ path: "/tmp/goback-card.html", title: "Go back list" }),
        output: JSON.stringify({ rendered: true, id: "r12345678a0", path: "/tmp/goback-card.html", bytes: 160 }),
      }),
    );
    expect(call).toEqual({
      html: "",
      path: "/tmp/goback-card.html",
      title: "Go back list",
      id: "r12345678a0",
    });
  });

  test("derives title from filename when a path-backed call omits title", () => {
    const call = renderCall(
      tool({
        inputSummary: JSON.stringify({ path: "/tmp/previews/changelog-card.html" }),
        output: JSON.stringify({ rendered: true, id: "rdeadbeef10" }),
      }),
    );
    expect(call?.title).toBe("changelog-card.html");
    expect(call?.path).toBe("/tmp/previews/changelog-card.html");
  });

  test("updates a path-backed render card in place by id", () => {
    const rows: AcpmuxRow[] = [
      {
        id: "r1",
        version: 1,
        at: 0,
        kind: "activity",
        items: [
          {
            kind: "tool",
            text: "cmux.render",
            tool: tool({
              id: "call-1",
              inputSummary: JSON.stringify({ path: "/tmp/v1.html", title: "V1" }),
              output: JSON.stringify({ rendered: true, id: "r0000000110" }),
            }),
          },
          {
            kind: "tool",
            text: "cmux.render",
            tool: tool({
              id: "call-2",
              inputSummary: JSON.stringify({ path: "/tmp/v2.html", title: "V2", id: "r0000000110" }),
              output: JSON.stringify({ rendered: true, id: "r0000000110", updated: true }),
            }),
          },
        ],
      },
    ];
    const pages = renderPages(rows);
    expect(pages.get("call-1")).toBe(pages.get("call-2"));
    expect(pages.get("call-1")?.calls.map((c) => c.path)).toEqual(["/tmp/v1.html", "/tmp/v2.html"]);
  });

  test("retains separate versions for repeated writes to the same file", () => {
    const path = "/tmp/preview.html";
    const id = "r0000000110";
    const a = "a".repeat(64);
    const b = "b".repeat(64);
    const first = tool({
      id: "first",
      inputSummary: JSON.stringify({ path }),
      output: JSON.stringify({ rendered: true, id, path, content_id: a }),
    });
    const update = tool({
      id: "second",
      inputSummary: JSON.stringify({ path, id }),
      output: JSON.stringify({ rendered: true, id, path, updated: true, content_id: b }),
    });
    const renamed = tool({
      ...update,
      id: "renamed",
      inputSummary: JSON.stringify({ path, id, title: "Renamed" }),
    });
    const rows: AcpmuxRow[] = [
      {
        id: "row",
        version: 1,
        at: 0,
        kind: "activity",
        items: [first, update, renamed].map((tool) => ({ kind: "tool", text: "", tool })),
      },
    ];
    const versions = renderPages(rows).get("first")?.calls ?? [];
    expect(versions.map((call) => call.contentId)).toEqual([a, b]);
    expect(versions.map((call) => call.path)).toEqual([path, path]);
    expect(versions[1]?.title).toBe("Renamed");
    expect(renderContentKey(renderCall(first)!)).not.toBe(renderContentKey(renderCall(update)!));
    expect(renderContentKey(renderCall(update)!)).toBe(renderContentKey(renderCall(renamed)!));
  });

  test("reads content identity from compact code-mode metadata", () => {
    const contentId = "c".repeat(64);
    const call = renderCall(
      tool({
        title: "cmux_exec",
        output: JSON.stringify({
          call_log: [{ name: "render", ok: true, shown: { path: "/tmp/preview.html", id: "card", contentId } }],
        }),
      }),
    );
    expect(call?.contentId).toBe(contentId);
    expect(call?.id).toBe("card");
    expect(call?.update).toBe(true);
  });

  test("ignores refused render calls", () => {
    const call = renderCall(
      tool({
        inputSummary: JSON.stringify({ path: "/tmp/missing.html" }),
        output: JSON.stringify({ state: "not_run" }),
      }),
    );
    expect(call).toBeUndefined();
  });

  test("recognizes Antigravity lazy call_mcp_tool cmux_exec path-backed renders and in-place updates", () => {
    const firstTool = tool({
      id: "ag-1",
      title: "MCP Tool cmux_exec",
      inputSummary: JSON.stringify({
        ServerName: "cmux",
        ToolName: "cmux_exec",
        Arguments: { script: 'return await cmux.render({ path: "/tmp/demo.html", title: "Demo v1" });' },
      }),
      output: JSON.stringify({
        calls: 1,
        call_log: [
          {
            name: "render",
            ok: true,
            shown: { path: "/tmp/demo.html", title: "Demo v1", renderId: "r11223344a0" },
          },
        ],
        logs: [],
        result: { rendered: true, id: "r11223344a0", path: "/tmp/demo.html" },
      }),
    });
    expect(mcpCall(firstTool)).toEqual({
      server: "cmux",
      tool: "cmux_exec",
      args: { script: 'return await cmux.render({ path: "/tmp/demo.html", title: "Demo v1" });' },
      description: undefined,
    });
    expect(renderCall(firstTool)).toEqual({
      html: "",
      path: "/tmp/demo.html",
      title: "Demo v1",
      id: "r11223344a0",
    });

    const secondTool = tool({
      id: "ag-2",
      title: "MCP Tool cmux_exec",
      inputSummary: JSON.stringify({
        ServerName: "cmux",
        ToolName: "cmux_exec",
        Arguments: {
          script: 'return await cmux.render({ path: "/tmp/demo-v2.html", id: "r11223344a0", title: "Demo v2" });',
        },
      }),
      output: JSON.stringify({
        calls: 1,
        call_log: [
          {
            name: "render",
            ok: true,
            shown: { path: "/tmp/demo-v2.html", title: "Demo v2", id: "r11223344a0" },
          },
        ],
        logs: [],
        result: { rendered: true, id: "r11223344a0", updated: true, path: "/tmp/demo-v2.html" },
      }),
    });
    const rows: AcpmuxRow[] = [
      {
        id: "r1",
        version: 1,
        at: 0,
        kind: "activity",
        items: [
          { kind: "tool", text: "MCP Tool cmux_exec", tool: firstTool },
          { kind: "tool", text: "MCP Tool cmux_exec", tool: secondTool },
        ],
      },
    ];
    const pages = renderPages(rows);
    expect(pages.get("ag-1")).toBe(pages.get("ag-2"));
    expect(pages.get("ag-1")?.calls.map((c) => c.path)).toEqual(["/tmp/demo.html", "/tmp/demo-v2.html"]);
  });
});

describe("renderPages identity", () => {
  const activity = (id: string, ...tools: Tool[]): AcpmuxRow => ({
    id,
    version: 1,
    at: 0,
    kind: "activity",
    items: tools.map((tool) => ({ kind: "tool", text: "", tool })),
  });
  const reply = (text: string): AcpmuxRow => ({ id: "reply", version: 1, at: 1, kind: "assistant", text });

  test("alternating chats reuse their own render maps on unrelated tail updates", () => {
    const a = [activity("a", tool({ id: "a-call", inputSummary: JSON.stringify({ html: "<p>A</p>" }) })), reply("one")];
    const b = [activity("b", tool({ id: "b-call", inputSummary: JSON.stringify({ html: "<p>B</p>" }) })), reply("one")];
    const aPages = renderPages(a);
    const bPages = renderPages(b);
    const nextA = [a[0]!, reply("two")];
    const nextB = [b[0]!, reply("two")];
    noteKeptPrefix(nextA, a, 1, true);
    noteKeptPrefix(nextB, b, 1, true);
    expect(renderPages(nextA)).toBe(aPages);
    expect(renderPages(nextB)).toBe(bPages);
    expect(renderPages(nextA)).toBe(aPages);
    expect(aPages.get("b-call")).toBeUndefined();
    expect(bPages.get("a-call")).toBeUndefined();
  });

  test("unrelated streaming reuses the selected render card's version projection", () => {
    const html = "<p>First</p>";
    const initial = tool({ id: "first", inputSummary: JSON.stringify({ html }) });
    const updates = Array.from({ length: 512 }, (_, index) =>
      tool({
        id: `update-${index}`,
        inputSummary: JSON.stringify({ html: `<p>Version ${index}</p>`, id: renderId(html) }),
      }),
    );
    const first = [activity("row", initial, ...updates), reply("one")];
    const artifact = { kind: "html", lang: "html", code: html, render: "first" } as const;
    const pages = renderPages(first);
    const versions = renderVersions(pages, artifact);
    expect(versions).toHaveLength(513);
    const next = [first[0]!, reply("two")];
    noteKeptPrefix(next, first, 1, true);
    expect(renderVersions(renderPages(next), artifact)).toBe(versions);

    const changed = tool({
      id: "new",
      inputSummary: JSON.stringify({ html: "<p>Newest</p>", id: renderId(html) }),
    });
    const nextPages = renderPages([activity("row", initial, ...updates, changed)]);
    const nextVersions = renderVersions(nextPages, artifact);
    expect(nextVersions).toHaveLength(514);
    expect(nextVersions?.at(-1)?.code).toBe("<p>Newest</p>");
    expect(renderVersions(pages, artifact)).toBe(versions);
    expect(versions).toHaveLength(513);

    const alias = { ...artifact, render: "update-0" };
    expect(renderVersions(pages, alias)?.every((version) => version.render === alias.render)).toBe(true);
    expect(renderVersions(pages, artifact)?.every((version) => version.render === artifact.render)).toBe(true);
  });

  test("a caller-supplied mutable render map still reads its current calls", () => {
    const page: RenderPage = { first: "first", id: "id", calls: [{ html: "<p>One</p>" }] };
    const pages = new Map([["first", page]]);
    const artifact = { kind: "html", lang: "html", code: "<p>One</p>", render: "first" } as const;
    expect(renderVersions(pages, artifact)).toHaveLength(1);
    page.calls.push({ html: "<p>Two</p>" });
    expect(renderVersions(pages, artifact)).toHaveLength(2);
  });

  test("an unrelated tool update inside a render row retains the map, while a render update replaces it", () => {
    const rendered = tool({ id: "rendered", inputSummary: JSON.stringify({ html: "<p>First</p>" }) });
    const pending = tool({ id: "other", title: "Read file", status: "in_progress" });
    const first = [activity("row", rendered, pending)];
    const firstPages = renderPages(first);
    const unrelated = [activity("row", rendered, { ...pending, status: "completed" })];
    expect(renderPages(unrelated)).toBe(firstPages);

    const updated = tool({
      id: "updated",
      inputSummary: JSON.stringify({ html: "<p>Second</p>", id: renderId("<p>First</p>") }),
    });
    const next = renderPages([activity("row", rendered, updated)]);
    expect(next).not.toBe(firstPages);
    expect(next.get("updated")).toBe(next.get("rendered"));
    expect(next.get("rendered")?.calls.map((call) => call.html)).toEqual(["<p>First</p>", "<p>Second</p>"]);
    expect(firstPages.get("rendered")?.calls.map((call) => call.html)).toEqual(["<p>First</p>"]);
  });
});
