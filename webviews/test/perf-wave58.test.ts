import { describe, expect, it } from "bun:test";
import { liftInlineImages, withoutDataUris, withoutMarkdownImages } from "../src/agent-session/acpmux/inlineImages";
import { agentCall, splitReport } from "../src/agent-session/acpmux/conversation/agentCalls";
import { agentMessage, mailboxRecipient, shellSteps } from "../src/agent-session/acpmux/conversation/agentMessages";
import { execView, readAnswer, scriptCalls } from "../src/agent-session/acpmux/conversation/cmuxExec";
import { inertDocument, svgPreviewHeight } from "../src/agent-session/acpmux/conversation/previewDocument";
import { latestLocalUrl } from "../src/agent-session/acpmux/conversation/previewUrl";
import { spokenLanguage, spokenText } from "../src/agent-session/acpmux/conversation/readAloud";

describe("TS/Web Wave #58 parity & edge cases", () => {
  describe("readAloud: spokenLanguage & spokenText", () => {
    it("classifies ASCII, CJK/Kana/Hangul/Cyrillic/Arabic/Greek/Devanagari, supplementary Han, and lone surrogates accurately", () => {
      expect(spokenLanguage("Hello world 123!", "en-US")).toBe("en-US");
      expect(spokenLanguage("これはテストです。", "en-US")).toBe("ja");
      expect(spokenLanguage("漢字とかなの混在する日本語の文章です", "en-US")).toBe("ja");
      expect(spokenLanguage("中文测试文档内容", "en-US")).toBe("zh-CN");
      expect(spokenLanguage("中文测试文档内容", "zh-Hant")).toBe("zh-Hant");
      expect(spokenLanguage("안녕하세요 테스트입니다", "en-US")).toBe("ko");
      expect(spokenLanguage("Привет мир проверка", "en-US")).toBe("ru");
      expect(spokenLanguage("مرحبا بالعالم", "en-US")).toBe("ar");
      expect(spokenLanguage("Γειά σου κόσμε", "en-US")).toBe("el");
      expect(spokenLanguage("नमस्ते दुनिया", "en-US")).toBe("hi");
      // Supplementary CJK Ext-B (U+20000) and lone surrogates
      expect(spokenLanguage("\u{20000}\u{20001}\u{20002}", "en-US")).toBe("zh-CN");
      expect(spokenLanguage("\uD800\uDC00", "en-US")).toBe("en-US");
      expect(spokenLanguage("12345 !!!", "fr-FR")).toBe("fr-FR");
    });

    it("strips markdown syntax cleanly in spokenText with and without code/links/emphasis", () => {
      expect(spokenText("Plain sentence.\nNext line.")).toBe("Plain sentence. Next line.");
      expect(
        spokenText("# Heading\nSee [docs](https://example.com) and `code` with **bold**.\n```ts\nconst x = 1;\n```"),
      ).toBe("Heading See docs and code with bold.");
    });
  });

  describe("previewUrl: latestLocalUrl", () => {
    it("returns the latest non-API, non-setting loopback URL across texts including ANSI sequences", () => {
      expect(latestLocalUrl(["no links here", "still none"])).toBeUndefined();
      expect(
        latestLocalUrl([
          "http://localhost:3000/old",
          "ANTHROPIC_BASE_URL=http://127.0.0.1:4000",
          "Ready on \x1b[36mhttp://0.0.0.0:\x1b[1m5173\x1b[0m/app.",
          "API health: http://localhost:8080/api/v1/status",
          "plain trailing text",
        ]),
      ).toBe("http://localhost:5173/app");
    });
  });

  describe("agentCalls: agentCall & splitReport", () => {
    it("extracts usage metrics, trims trailing trailer lines, and preserves in-body agentId mentions", () => {
      const parsed = splitReport(
        "Summary:\nagentId: mentioned inside body\nFinal line.\n\nagentId: ag-9\nworktreePath: /tmp/wt\n<usage>\nduration_ms: 1234\ntool_uses: 5\ntotal_tokens: 900\n</usage>\n",
      );
      expect(parsed).toEqual({
        report: "Summary:\nagentId: mentioned inside body\nFinal line.",
        usage: { durationMs: 1234, toolUses: 5, tokens: 900 },
      });
      expect(splitReport("agentId: only-trailer")).toEqual({ usage: {} });

      expect(
        agentCall({
          id: "a1",
          title: "Agent",
          kind: "think",
          status: "completed",
          inputSummary: '{"\\u0070rompt":"# First heading\\nbody","subagent_type":"Explore"}',
          output: "Done",
        }),
      ).toEqual({
        type: "Explore",
        description: "First heading",
        prompt: "# First heading\nbody",
        report: "Done",
        running: false,
        failed: false,
      });

      expect(
        agentCall({
          id: "a2",
          title: "Tool",
          kind: "other",
          status: "completed",
          inputSummary: "not json",
        }),
      ).toBeUndefined();
    });
  });

  describe("previewDocument: inertDocument & svgPreviewHeight", () => {
    it("leaves clean SVGs untouched and neutralizes case-insensitive http-equiv, link, and external hrefs", () => {
      const cleanSvg = '<svg width="400" height="200" viewBox="0 0 400 200"><rect width="10" height="10"/></svg>';
      expect(inertDocument(cleanSvg)).toBe(cleanSvg);
      expect(svgPreviewHeight(cleanSvg, 100, 500)).toBeDefined();

      const risky =
        '<META HTTP-EQUIV="refresh" content="0"><LINK rel="preconnect" href="https://evil.test"><a href="#local">ok</a><a xlink:href="https://ext.test">ext</a><img href="data:image/png;base64,AA==">';
      const inert = inertDocument(risky);
      expect(inert).toContain("data-http-equiv");
      expect(inert).toContain("<cmux-inert-link");
      expect(inert).toContain('href="#local"');
      expect(inert).toContain('xlink:href=# data-xlink:href="https://ext.test"');
      expect(inert).toContain('href="data:image/png;base64,AA=="');
    });
  });

  describe("inlineImages: liftInlineImages, withoutDataUris, withoutMarkdownImages", () => {
    it("skips code blocks and handles data: mentions with and without markdown images", () => {
      const plainData = "Example data:application/json;base64,eyJhIjoxfQ== without image";
      expect(liftInlineImages(plainData)).toEqual({ text: plainData, attachments: [] });
      expect(withoutDataUris(plainData, "data")).toBe("Example [data] without image");

      const lifted = liftInlineImages("Look ![shot](data:image/png;base64,iVBORw0KGgo=) now");
      expect(lifted.text).toBe("Look  now");
      expect(lifted.attachments).toHaveLength(1);
      expect(lifted.attachments[0]!.name).toBe("shot");

      expect(withoutMarkdownImages("Keep `![in code](x.png)` and drop ![out](y.png)")).toBe(
        "Keep `![in code](x.png)` and drop ",
      );
    });
  });

  describe("cmuxExec: execView, scriptCalls, readAnswer", () => {
    it("parses scripts, docs queries, workspaces, and exactness flags identically", () => {
      expect(scriptCalls("const x = 1 + 2;")).toEqual([]);
      expect(scriptCalls("await cmux.workspace_list(); await cu.click({}); // cu.ignored()")).toEqual([
        "workspace_list",
        "cu_click",
      ]);

      const view = execView(
        {
          id: "e1",
          title: "mcp__cmux__cmux_exec",
          kind: "other",
          status: "completed",
          output: '{"calls":1,"call_log":[{"name":"workspace_list","ok":true}],"result":{"id":9007199254740993}}',
        },
        {
          script:
            'await cmux.docs("cu"); const list = await cmux.workspace_list(); list.items.find(w => w.title === "Leads");',
        },
      );
      expect(view.docs).toBe(true);
      expect(view.docsQuery).toBe("cu");
      expect(view.workspace).toBe("Leads");
      expect(view.answer?.exact).toBe(false);
      expect(readAnswer("plain error message without json")).toBeUndefined();
    });
  });

  describe("agentMessages: agentMessage, shellSteps, mailboxRecipient", () => {
    it("handles non-shell tools, quoted shell commands, redirects, heredocs, and mailboxes", () => {
      expect(
        agentMessage({
          id: "t1",
          title: "Read src/a.ts",
          kind: "read",
          status: "completed",
          inputSummary: '{"file_path":"src/a.ts"}',
        }),
      ).toBeUndefined();

      expect(
        agentMessage({
          id: "t2",
          title: "SendMessage",
          kind: "other",
          status: "completed",
          inputSummary: '{"to":"worker","message":"hello\\nworld"}',
        }),
      ).toEqual({ channel: "agent", to: "worker", text: "hello\nworld" });

      expect(
        agentMessage({
          id: "t3",
          title: "Bash",
          kind: "execute",
          command: 'cd /repo && "tell-"coordinator "quoted program"',
          status: "completed",
        }),
      ).toEqual({ channel: "coordinator", to: "coordinator", text: "quoted program" });

      expect(shellSteps('echo "a;b" && cmd 2>&1 | tee out.log; echo done')).toEqual([
        'echo "a;b"',
        "cmd 2>&1",
        "tee out.log",
        "echo done",
      ]);

      expect(mailboxRecipient("src/inbox/reducer.ts")).toBeUndefined();
      expect(mailboxRecipient("/tmp/coordinator-inbox/leo.jsonl")).toBe("leo");
    });
  });
});
