// l10n-allow-file: test fixtures and behavioral assertions, not shipped UI.
import { describe, expect, test } from "bun:test";
import { isGitHubDevicePage } from "../src/agent-session/acpmux/cloudGitHubSignIn";
import { renderCall, renderPages } from "../src/agent-session/acpmux/conversation/renderCall";
import { baseName, parseTime, videoFrames } from "../src/agent-session/acpmux/conversation/videoFrames";
import { menuLetter, takesText } from "../src/agent-session/acpmux/header/menuLetters";
import { isRawMachineId, machineDisplayName, machineSpecsText } from "../src/agent-session/acpmux/machineCardText";
import { paneContext, workingURLs } from "../src/agent-session/acpmux/paneContext";
import { compareHarnesses, harnessName } from "../src/agent-session/acpmux/permissions/planBuild";
import { resolveSceneSymbol } from "../src/apps/scene/SceneSymbol";
import { isParticle } from "../src/experiments/particleGate";
import { isImagePath, isMarkdownPath } from "../src/pages/files/types";
import { parseLink, pastedURL } from "../src/pages/markdown/links";
import { fragmentLocation, parseLocation } from "../src/pages/settings/router";
import { SlackConnectionController } from "../src/pages/settings/slackConnection";

describe("PR #2bs Punycode/IPv4-safe zero-URL fast paths", () => {
  test("particleGate.isParticle matches URL oracle across clean, punycode, uppercase, and invalid endpoints", () => {
    const cases: Array<[string, boolean]> = [
      ["https://particle.ai/v1", true],
      ["https://api.particle.ai:8443/v1", true],
      ["https://API.PARTICLE.AI/v1", true],
      ["https://api.openai.com/v1", false],
      ["https://notparticle.ai/v1", false],
      ["https://xn--bcher-kva.example/v1", false],
      ["https://particle.ai:99999/v1", false],
      ["not-a-url", false],
    ];
    for (const [baseUrl, expected] of cases) {
      expect(isParticle({ endpoint: { baseUrl } })).toBe(expected);
    }
    expect(isParticle({ families: ["claude", "particle-2"] })).toBe(true);
    expect(isParticle({ families: ["claude", "codex"] })).toBe(false);
  });

  test("cloudGitHubSignIn.isGitHubDevicePage matches new URL() oracle across exact, normalized, and encoded inputs", () => {
    const cases = [
      "https://github.com/login/device",
      "https://GITHUB.COM/login/device",
      "https://github.com:443/login/device",
      "https://%67ithub.com/login/device",
      "https://github\u3002com/login/device",
      "https://github.com/login/device?foo=1",
      "https://github.com/login/device#frag",
      "https://evil.example/login/device",
      "http://github.com/login/device",
      "not-a-url",
    ];
    for (const raw of cases) {
      let oracle = false;
      try {
        const u = new URL(raw);
        oracle = u.toString() === "https://github.com/login/device" && !u.search && !u.hash;
      } catch {
        oracle = false;
      }
      expect(isGitHubDevicePage(raw)).toBe(oracle);
    }
  });

  test("settings/router fragmentLocation and parseLocation match URL semantics on clean and encoded routes", () => {
    expect(fragmentLocation("#/settings/models?focus=a.b", null)).toMatchObject({
      href: "/settings/models?focus=a.b",
      pathname: "/settings/models",
      search: "?focus=a.b",
    });
    expect(fragmentLocation("", null).pathname).toBe("/");

    const plain = parseLocation("/settings/appearance");
    expect(plain).toMatchObject({ section: "appearance", focus: null, workspace: null, query: "" });

    const withParams = parseLocation("/settings/appearance?focus=appearance.theme&workspace=ws1&q=dark#top");
    expect(withParams).toMatchObject({
      section: "appearance",
      focus: "appearance.theme",
      workspace: "ws1",
      query: "dark",
    });

    const dotSeg = parseLocation("/settings/foo/../appearance?q=hi");
    expect(dotSeg).toMatchObject({ section: "appearance", query: "hi" });

    expect(parseLocation("/settings/foo/%2e%2e/appearance")).toMatchObject({
      section: "appearance",
      query: "",
    });
    expect(parseLocation("/settings/appearance ")).toMatchObject({
      section: "appearance",
      query: "",
    });
    expect(parseLocation("/settings/appearance?q=&q=foo")).toMatchObject({
      section: "appearance",
      query: "",
    });
  });

  test("slackConnection accepts valid https hand-off URLs and rejects http/userinfo/invalid ports", async () => {
    const opened: string[] = [];
    const client = {
      call: async (op: string, params: Record<string, unknown>) => {
        if (op === "cmux.settings.slack.request") return { url: "https://slack.com/oauth/v2/authorize?client_id=1" };
        if (op === "cmux.settings.slack.open") {
          opened.push(String(params.url));
          return {};
        }
        return {};
      },
    };
    const ctrl = new SlackConnectionController(client as never);
    await ctrl.connect();
    expect(opened).toEqual(["https://slack.com/oauth/v2/authorize?client_id=1"]);
    expect(ctrl.getSnapshot().phase).toBe("awaiting");
    ctrl.dispose();

    const badOpened: string[] = [];
    const badCtrl = new SlackConnectionController({
      call: async (op: string) => {
        if (op === "cmux.settings.slack.request") return { url: "https://user:pass@slack.com/oauth" };
        badOpened.push(op);
        return {};
      },
    } as never);
    await badCtrl.connect();
    expect(badOpened).toEqual([]);
    expect(badCtrl.getSnapshot().error).toBe("failed");
    badCtrl.dispose();
  });

  test("paneContext workingURLs pre-filter keeps dev servers, IPv4/IPv6, and GitHub PRs while skipping external hosts", () => {
    const rows = [
      {
        id: "r1",
        kind: "assistant",
        text: [
          "Docs: https://docs.example.com/guide",
          "PR: https://github.com/manaflow-ai/cmux/pull/42.",
          "Bind: http://0.0.0.0:3000/app",
          "Sub: http://demo.localhost:5173/",
          "Local: http://localhost:8080/health",
          "Shorthand: http://127.1:9000/",
          "AuthPR: https://user.name:pass@github.com/manaflow-ai/cmux/pull/99",
          "AuthDev: http://dev.user:pass@localhost:3000/dev",
        ].join(" "),
      },
    ] as never;
    const urls = workingURLs(rows);
    expect(urls).toContain("http://localhost:3000/app");
    expect(urls).toContain("http://demo.localhost:5173/");
    expect(urls).toContain("http://localhost:8080/health");
    expect(urls).toContain("http://127.0.0.1:9000/");
    expect(urls).toContain("https://github.com/manaflow-ai/cmux/pull/42");
    expect(urls).toContain("https://user.name:pass@github.com/manaflow-ai/cmux/pull/99");
    expect(urls).toContain("http://dev.user:pass@localhost:3000/dev");
    expect(urls).not.toContain("https://docs.example.com/guide");

    const ctx = paneContext({
      rows,
      sessions: [
        { sessionId: "s1", cwd: "/a" },
        { sessionId: "s2", cwd: "/b" },
      ] as never,
      sessionId: "s2",
    });
    expect(ctx.cwd).toBe("/b");
  });
});

describe("PR #2bs hot-path allocation & regex cuts", () => {
  test("planBuild, machineCardText, menuLetters", () => {
    expect(harnessName("claude-opus")).toBe("Claude");
    expect(harnessName("codex/gpt-5")).toBe("Codex");
    expect(compareHarnesses("claude-sr")).toEqual(["claude", "codex"]);
    expect(compareHarnesses("gemini-2")).toEqual(["gemini", "claude"]);

    expect(isRawMachineId("chat-9e1847ba4db343bc")).toBe(true);
    expect(isRawMachineId("my-box")).toBe(false);
    const t = (k: string, v?: Record<string, string>) => (v?.n ? `${k}:${v.n}` : k);
    expect(machineSpecsText({ cpu: 4, memoryGB: 16 }, t as never)).toBe(
      "machineCard.specCpu:4 · machineCard.specMemory:16",
    );
    expect(machineDisplayName("chat-9e1847ba4db343bc", { size: { cpu: 8 } } as never, t as never)).toBe(
      "place.cloud · machineCard.specCpu:8",
    );

    expect(takesText({ tagName: "INPUT", type: "search" } as never)).toBe(true);
    expect(takesText({ tagName: "INPUT", type: "checkbox", getAttribute: () => null } as never)).toBe(false);
    expect(
      menuLetter({ key: "r", metaKey: false, ctrlKey: false, altKey: false, target: null }, { last: 0 }, 1000),
    ).toBe("R");
    expect(
      menuLetter({ key: "1", metaKey: false, ctrlKey: false, altKey: false, target: null }, { last: 0 }, 1000),
    ).toBeUndefined();
  });

  test("renderCall, videoFrames, files/types, markdown/links, SceneSymbol", () => {
    const tool = {
      id: "tc1",
      title: "mcp__cmux__render",
      status: "completed",
      inputSummary: JSON.stringify({ path: "/tmp/demo/report.html" }),
    } as never;
    const rc = renderCall(tool);
    expect(rc?.title).toBe("report.html");
    const rows = [{ id: "row1", kind: "activity", items: [{ tool }] }] as never;
    expect(renderPages(rows).get("tc1")?.calls.length).toBe(1);

    expect(baseName("/tmp/clip.mp4")).toBe("clip.mp4");
    expect(baseName("file:///tmp/my%20clip.mp4")).toBe("my clip.mp4");
    expect(parseTime("1:02.5")).toBe(62500);
    expect(parseTime("250ms")).toBe(250);
    const vf = videoFrames({
      id: "vf1",
      title: "mcp__cmux__video_frames",
      status: "completed",
      images: ["data:image/png;base64,AA=="],
      output: "/tmp/clip.mp4: 10.0 s, 1280x720, 30 fps.\n1. 0:02.5\n",
    } as never);
    expect(vf?.width).toBe(1280);
    expect(vf?.frames[0]?.atMs).toBe(2500);

    expect(isMarkdownPath("README.md")).toBe(true);
    expect(isMarkdownPath("Makefile")).toBe(false);
    expect(isImagePath("hero.webp")).toBe(true);
    expect(isImagePath("noext")).toBe(false);

    expect(parseLink("docs/guide.md?v=1#intro")).toEqual({
      kind: "markdown",
      href: "docs/guide.md?v=1#intro",
      path: "docs/guide.md",
      anchor: "intro",
    });
    expect(pastedURL("  https://example.com/a  ")).toBe("https://example.com/a");
    expect(pastedURL("not a url")).toBeNull();

    const icons = { "appearance.light": {}, "appearance.dark": {}, cloud: {} } as never;
    expect(resolveSceneSymbol(icons, "sunrise.fill")).toEqual({ name: "appearance.light", paintAs: "sun.max" });
    expect(resolveSceneSymbol(icons, "moon.stars")).toEqual({ name: "appearance.dark", paintAs: "moon" });
    expect(resolveSceneSymbol(icons, "cloud.rain.fill")).toEqual({ name: "cloud", paintAs: "cloud" });
    expect(resolveSceneSymbol(icons, "unknown.glyph")).toEqual({ name: "status.dot", paintAs: "unknown.glyph" });
  });
});
