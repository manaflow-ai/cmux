import { describe, expect, test } from "bun:test";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { ModelPicker } from "../src/agent-session/acpmux/ModelPicker";

describe("wave 183 120Hz perf parity", () => {
  test("ModelPicker renders closed trigger cleanly with multi-harness catalog", () => {
    const html = renderToStaticMarkup(
      <ModelPicker
        label="Claude Sonnet"
        harness="claude"
        catalog={
          [
            {
              id: "claude",
              name: "Claude Code",
              installed: true,
              models: [{ id: "sonnet", name: "Sonnet", label: "Claude Sonnet" }],
            },
            {
              id: "codex",
              name: "Codex",
              installed: true,
              models: [{ id: "gpt-5", name: "GPT-5", label: "GPT-5" }],
            },
          ] as unknown as Parameters<typeof ModelPicker>[0]["catalog"]
        }
        efforts={[]}
        recents={[]}
        onEffort={() => {}}
        onLand={() => {}}
      />,
    );
    expect(html).toContain("Claude Sonnet");
  });
});
