import { describe, expect, test } from "bun:test";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { mcpCall } from "./mcpCalls";
import { renderCall, renderId, renderPages } from "./renderCall";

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
