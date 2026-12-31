import { describe, expect, test } from "bun:test";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { NoticeDeck } from "../src/ui/NoticeDeck";

describe("wave 185 120Hz perf parity", () => {
  test("NoticeDeck renders reversed newest-first cards cleanly", () => {
    const entries = [
      { spec: { id: "n-1", kind: "info", title: "First" }, shownAt: 1700000100 },
      { spec: { id: "n-2", kind: "info", title: "Second" }, shownAt: 1700000200 },
    ] as unknown as Parameters<typeof NoticeDeck>[0]["entries"];
    const html = renderToStaticMarkup(
      <NoticeDeck entries={entries} draw={(entry) => <span data-id={entry.spec.id}>{entry.spec.id}</span>} />,
    );
    expect(html).toContain("n-1");
    expect(html).toContain("n-2");
    expect(html.indexOf("n-1")).toBeLessThan(html.indexOf("n-2"));
  });
});
