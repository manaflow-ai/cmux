import { describe, expect, test } from "bun:test";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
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

  test("reads paired path-backed render tool calls (direct and via cmux_exec shown)", () => {
    const call = renderCall(
      tool({
        inputSummary: JSON.stringify({
          pair: [
            { path: "/tmp/before.html", label: "Before" },
            { path: "/tmp/after.html", label: "After" },
          ],
          title: "Annotations Overlay",
        }),
        output: JSON.stringify({
          rendered: true,
          id: "rpair00010",
          pair: [
            { path: "/tmp/before.html", label: "Before", bytes: 100 },
            { path: "/tmp/after.html", label: "After", bytes: 120 },
          ],
        }),
      }),
    );
    expect(call).toEqual({
      html: "",
      pair: [
        { html: "", path: "/tmp/before.html", label: "Before" },
        { html: "", path: "/tmp/after.html", label: "After" },
      ],
      title: "Annotations Overlay",
      id: "rpair00010",
    });

    const fromExec = renderCall(
      tool({
        title: "cmux_exec",
        output: JSON.stringify({
          call_log: [
            {
              name: "render",
              ok: true,
              shown: {
                pair: [
                  { path: "/tmp/before.html", label: "Before" },
                  { path: "/tmp/after.html", label: "After" },
                ],
              },
            },
          ],
        }),
      }),
    );
    expect(fromExec?.title).toBe("Before vs After");
    expect(fromExec?.pair?.map((p) => p.path)).toEqual(["/tmp/before.html", "/tmp/after.html"]);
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
});
