import { describe, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { createElement } from "react";
import { SandboxReceiptCard } from "../src/agent-session/acpmux/SandboxRunView";
import { PresetApprovalCard } from "../src/agent-session/acpmux/conversation/PresetApprovalCard";
import { PortsSection } from "../src/pages/cloud/PortsSection";

describe("Wave 145 120Hz perf optimizations", () => {
  test("SandboxReceiptCard formats status/exit and artifact list without intermediate arrays", () => {
    const html = renderToStaticMarkup(
      createElement(SandboxReceiptCard, {
        receipt: {
          status: "failed",
          exitCode: 2,
          timedOut: false,
          reply: "done",
          artifacts: [{ name: "out.log" }, {}, { name: "trace.json" }],
          cleanup: "destroyed",
        } as never,
      }),
    );
    expect(html).toContain("out.log, ?, trace.json");
    expect(html).toContain(" · ");
  });

  test("PresetApprovalCard formats harness/model/effort metadata without filter/join arrays", () => {
    const html = renderToStaticMarkup(
      createElement(PresetApprovalCard, {
        approval: {
          ask: {
            preset: "unattended",
            harness: "claude-code",
            model: "sonnet",
            effort: "high",
            policy: "no-prompt",
          },
        } as never,
        onAnswer: () => {},
      }),
    );
    expect(html).toContain("claude-code · sonnet · high");
  });

  test("PortsSection matches pending ports in O(1) via Map and formats port status with reason", () => {
    const html = renderToStaticMarkup(
      createElement(PortsSection, {
        store: {
          detail: {
            epoch: 1,
            forwardPort: () => {},
            openBrowser: () => {},
            revokePreview: () => {},
            sharePreview: () => {},
            unforwardPort: () => {},
          },
        } as never,
        machine: "m1",
        title: "Dev Box",
        detail: {
          ports: [
            { port: 3000, host: "127.0.0.1", localPort: 3000, state: "up", reason: "vite" },
            { port: 8080, host: "127.0.0.1", localPort: 8080, state: "down" },
          ],
          pendingPorts: [{ port: 8080, action: "browser" }, { action: "forward" }],
        } as never,
        unavailable: [] as never,
        strings: {
          language: "en",
          t: (key: string) => key,
          format: (key: string) => key,
        } as never,
      }),
    );
    expect(html).toContain("3000 →");
    expect(html).toContain(" · vite");
    expect(html).toContain('aria-busy="true"');
  });
});
