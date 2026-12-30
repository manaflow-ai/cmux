import { describe, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { EnvironmentSection } from "../src/agent-session/acpmux/session-info/EnvironmentSection";

describe("Wave 169: 120Hz hot-path allocation cuts", () => {
  test("EnvironmentSection encodes multi-segment branch URLs cleanly", () => {
    const html = renderToStaticMarkup(
      <EnvironmentSection
        summary={{
          sessionId: "s-1",
          branch: "feat/a#1/b c",
          cwd: "/Users/test/repo",
        }}
        repository="manaflow-ai/cmux"
      />,
    );
    expect(html).toContain("https://github.com/manaflow-ai/cmux/tree/feat/a%231/b%20c");

    const plain = renderToStaticMarkup(
      <EnvironmentSection
        summary={{
          sessionId: "s-2",
          branch: "main",
          cwd: "/Users/test/repo",
        }}
        repository="manaflow-ai/cmux"
      />,
    );
    expect(plain).toContain("https://github.com/manaflow-ai/cmux/tree/main");
  });
});
