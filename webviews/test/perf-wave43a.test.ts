import { describe, expect, test } from "bun:test";
import {
  hasHeader,
  tableHtml,
  tableMarkdown,
  tableTsv,
  type Table,
} from "../src/agent-session/acpmux/conversation/tableFormats";
import {
  BLANK_ROW_ID,
  buildQuickDirectoryPatch,
  buildQuickDirectoryRenamePatch,
  buildQuickDraftPatch,
  folderDisplayName,
  formatDotenv,
  looksSecretEnvName,
  matchingFolderEnvironment,
  mergeQuickRows,
  nestedEnvDirectories,
  normalizeDirectory,
  quickRowsForDirectory,
  quickRowsFromEnvironment,
  readQuickPaste,
  resolveCloudEnvironmentForStart,
  type QuickEnvRow,
} from "../src/agent-session/acpmux/cloudOptions/envQuick";
import {
  displayNumber,
  parseNumber,
  settingsFileName,
  shownUnit,
  unitLabel,
  valueText,
} from "../src/pages/settings/format";
import { installCatalog, setLocale } from "../src/pages/settings/strings";
import {
  homeToolGroup,
  homeToolKind,
  homeToolTitle,
  isHomeToolNoise,
  runBlocks,
} from "../src/pages/home-channels/runBlocks";
import {
  activeOfferModel,
  folderParts,
  initialChoice,
  offerDefaults,
  offerPicks,
  resolveOfferStart,
  withPick,
} from "../src/agent-session/acpmux/offer/offerChoice";
import {
  answerProblems,
  consentChoice,
  declineReply,
  hasPreviews,
  questionFromPermission,
  recommendedLabel,
  reply,
  replyParams,
  selection,
  summaryLines,
} from "../src/agent-session/acpmux/question/model";
import {
  foldMessageRuns,
  messageRunFoldFor,
  messageRunRowId,
  messageRunSummary,
  openMessageRuns,
} from "../src/agent-session/acpmux/conversation/messageRuns";
import {
  CommunityStore,
  communityDetail,
  communityRow,
  elsewhereRow,
  parseCommunityRoute,
} from "../src/pages/apps/community";
import type { CloudEnvironment } from "../src/pages/cloud/environmentModel";
import type { SchemaRow } from "../src/pages/settings/schema";
import type { HomeRun, HomeRunStep } from "../src/pages/home-channels/types";
import type { AcpmuxMessageRun, AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";

describe("Wave 43A pure-TS hot-path optimizations parity & edge cases", () => {
  describe("tableFormats.ts", () => {
    test("handles empty columns, ragged rows, pipe escapes, alignments, HTML escapes, and <br> multiline cells", () => {
      const empty: Table = { align: [], header: [], rows: [] };
      expect(hasHeader(empty)).toBe(false);
      expect(tableMarkdown(empty)).toBe("|  |\n|  |");
      expect(tableTsv(empty)).toBe("");
      expect(tableHtml(empty)).toBe("<table><tbody></tbody></table>");

      const blankHeader: Table = {
        align: ["left", "right"],
        header: ["  ", "\u00a0\t"],
        rows: [["a | b", "10"], ["only-one"]],
      };
      expect(hasHeader(blankHeader)).toBe(false);
      expect(tableMarkdown(blankHeader)).toBe("|    | \u00a0\t |\n| :--- | ---: |\n| a \\| b | 10 |\n| only-one |  |");
      expect(tableTsv(blankHeader)).toBe("a | b\t10\nonly-one\t");
      expect(tableHtml(blankHeader)).toBe(
        '<table><tbody><tr><td style="text-align:left">a | b</td><td style="text-align:right">10</td></tr><tr><td style="text-align:left">only-one</td><td style="text-align:right"></td></tr></tbody></table>',
      );

      const rich: Table = {
        align: ["center", null, "right"],
        header: ["Name", "Details", "Score"],
        rows: [
          ['"A" & x < y > z', "Line 1<br>  Line   2\t\t& more", "  99  "],
          ["Clean ASCII", "Single spaced text", "100"],
        ],
      };
      expect(hasHeader(rich)).toBe(true);
      expect(tableTsv(rich)).toBe(
        'Name\tDetails\tScore\n"A" & x < y > z\tLine 1 Line 2 & more\t99\nClean ASCII\tSingle spaced text\t100',
      );
      expect(tableHtml(rich)).toBe(
        '<table><thead><tr><th style="text-align:center">Name</th><th>Details</th><th style="text-align:right">Score</th></tr></thead><tbody><tr><td style="text-align:center">&quot;A&quot; &amp; x &lt; y &gt; z</td><td>Line 1<br>Line 2 &amp; more</td><td style="text-align:right">99</td></tr><tr><td style="text-align:center">Clean ASCII</td><td>Single spaced text</td><td style="text-align:right">100</td></tr></tbody></table>',
      );
    });
  });

  describe("envQuick.ts", () => {
    const makeEnv = (overrides: Partial<CloudEnvironment> = {}): CloudEnvironment => ({
      id: "env-1",
      name: "cmux-next",
      scope: "personal",
      repo: "manaflow-ai/cmux",
      is_default: false,
      env_vars: [{ name: "APP_MODE", value: "dev" }],
      secrets: [{ name: "OPENAI_API_KEY", hosts: ["api.openai.com"], updated_at: "2026-12-01T00:00:00Z" }],
      files: [
        { path: "./apps/web/.env", content: "PORT=3000\n" },
        { path: "README.md", content: "# docs" },
      ],
      setup_script: null,
      network: { mode: "full", package_managers: true, domains: [] },
      created_at: "2026-12-01T00:00:00Z",
      updated_at: "2026-12-01T00:00:00Z",
      updated_by: "leo",
      secret_routes: true,
      ...overrides,
    });

    test("looksSecretEnvName matches all KEY_SHAPED, exact, prefix, and URL credential rules without false positives", () => {
      const secrets = [
        "API_KEY",
        "OPENAI_API_KEY",
        "MY_APIKEY_V2",
        "GITHUB_TOKEN",
        "TOKEN_V1",
        "STRIPE_SECRET",
        "DB_PASSWORD",
        "ADMIN_PASSWD_HASH",
        "AWS_ACCESS_KEY",
        "SSH_PRIVATE_KEY",
        "OAUTH_AUTH",
        "SENTRY_DSN",
        "SESSION",
        "COOKIE_JAR",
        "COOKIES",
        "TLS_CERT",
        "TLS_CERTS",
        "JWT_SIGNING",
        "HASH_SALT",
        "MY_CREDENTIAL_JSON",
        "DATABASE_URL",
        "REDIS_URL",
        "POSTGRES_REPLICA_URL",
        "  stripe_secret_key  ",
      ];
      for (const name of secrets) {
        expect(looksSecretEnvName(name)).toBe(true);
      }
      const nonSecrets = [
        "",
        "   ",
        "AUTHOR_NAME",
        "KEYBOARD_LAYOUT",
        "PUBLIC_URL",
        "APP_PORT",
        "NODE_ENV",
        "PASSING_SCORE",
        "AUTHENTICATED",
      ];
      for (const name of nonSecrets) {
        expect(looksSecretEnvName(name)).toBe(false);
      }
    });

    test("folderDisplayName and normalizeDirectory preserve exact path edge cases", () => {
      expect(folderDisplayName(undefined)).toBeUndefined();
      expect(folderDisplayName("///")).toBeUndefined();
      expect(folderDisplayName("/Users/me/cmuxterm-hq/")).toBe("cmuxterm-hq");
      expect(folderDisplayName("C:\\Users\\me\\repo\\\\")).toBe("repo");
      expect(folderDisplayName("/// ")).toBeUndefined();

      expect(normalizeDirectory("")).toBe("");
      expect(normalizeDirectory(".")).toBe("");
      expect(normalizeDirectory("./")).toBe("");
      expect(normalizeDirectory("././.")).toBe("");
      expect(normalizeDirectory(".env")).toBe("");
      expect(normalizeDirectory("./.env")).toBe("");
      expect(normalizeDirectory("/.env")).toBe("");
      expect(normalizeDirectory("./.env/")).toBe("");
      expect(normalizeDirectory("apps/web")).toBe("apps/web");
      expect(normalizeDirectory("././apps//web/")).toBe("apps/web");
      expect(normalizeDirectory(".///apps")).toBe("apps");
      expect(normalizeDirectory("apps\\web\\.env")).toBe("apps/web");
      expect(normalizeDirectory("apps/web///.env/")).toBe("apps/web");
      expect(normalizeDirectory(".env/.env")).toBe(".env");
      expect(normalizeDirectory("apps/./web")).toBeNull();
      expect(normalizeDirectory("apps/../web")).toBeNull();
      expect(normalizeDirectory("../.env")).toBeNull();
      expect(normalizeDirectory("apps/web\u0000")).toBeNull();
      expect(normalizeDirectory("apps/web\u007f")).toBeNull();
    });

    test("formatDotenv, matchingFolderEnvironment, draft/directory patches, and rename patches preserve exact output", () => {
      expect(formatDotenv([])).toBe("");
      expect(
        formatDotenv([
          { name: "PLAIN", value: "hello" },
          { name: "EMPTY", value: "" },
          { name: "QUOTED", value: 'a "b" \\ c\nd\re' },
          { name: "HASH", value: "v#1" },
          { name: "CTRL", value: "a\x01b" },
        ]),
      ).toBe('PLAIN=hello\nEMPTY=""\nQUOTED="a \\"b\\" \\\\ c\\nd\\re"\nHASH="v#1"\nCTRL=a\x01b\n');

      const teamEnv = makeEnv({ id: "team-1", scope: "team", name: "cmux-next", repo: "org/app" });
      const personalEnv = makeEnv({ id: "pers-1", scope: "personal", name: "cmux-next", repo: "org/app" });
      expect(matchingFolderEnvironment([teamEnv, personalEnv], "/tmp/cmux-next", "org/app")?.id).toBe("pers-1");
      expect(matchingFolderEnvironment([], "/tmp/cmux-next", "org/app")).toBeUndefined();

      const configuredDefault = makeEnv({ id: "def-1", name: "Default", is_default: true, repo: undefined });
      expect(resolveCloudEnvironmentForStart([configuredDefault], "/tmp/other")).toBe("def-1");

      const env = makeEnv();
      const rows = quickRowsFromEnvironment(env);
      expect(rows.map((r) => [r.name, r.storedSecret ?? false])).toEqual([
        ["APP_MODE", false],
        ["OPENAI_API_KEY", true],
      ]);

      const merged = mergeQuickRows(
        [{ id: BLANK_ROW_ID, name: "", value: "" }],
        0,
        [{ name: "FOO", value: "bar" }],
        true,
      );
      expect(merged.length).toBe(1);
      expect(merged[0]!.id).not.toBe(BLANK_ROW_ID);

      const pasted = readQuickPaste("GOOD=1\nOPENAI_API_KEY=sk-1\nBAD-KEY=x\n");
      expect(pasted?.set).toEqual([{ name: "GOOD", value: "1" }]);
      expect(pasted?.secret).toEqual(["OPENAI_API_KEY"]);
      expect(pasted?.invalid).toEqual(["BAD-KEY"]);

      const draft: QuickEnvRow[] = [
        { id: "1", name: " APP_MODE ", value: "prod" },
        { id: "2", name: "ANTHROPIC_API_KEY", value: "sk-ant" },
        { id: "3", name: "UNKNOWN_SECRET_TOKEN", value: "val" },
        { id: "4", name: "9BAD", value: "x" },
      ];
      const built = buildQuickDraftPatch(env, draft);
      expect(built.hasChanges).toBe(true);
      expect(built.invalid).toEqual(["9BAD"]);
      expect(built.heldSecrets).toEqual(["UNKNOWN_SECRET_TOKEN"]);
      expect(built.patch.env_vars).toEqual([{ name: "APP_MODE", value: "prod" }]);
      expect(built.patch.set_secrets).toEqual([
        { name: "ANTHROPIC_API_KEY", value: "sk-ant", hosts: ["api.anthropic.com"] },
      ]);
      expect(built.patch.remove_secrets).toEqual(["OPENAI_API_KEY"]);

      expect(nestedEnvDirectories(env)).toEqual(["apps/web"]);
      expect(quickRowsForDirectory(env, "apps/web").map((r) => [r.name, r.value])).toEqual([["PORT", "3000"]]);

      const dirPatch = buildQuickDirectoryPatch(env, "apps/web", [{ id: "1", name: "PORT", value: "4000" }]);
      expect(dirPatch.hasChanges).toBe(true);
      expect(dirPatch.patch.files).toEqual([
        { path: "README.md", content: "# docs" },
        { path: "apps/web/.env", content: "PORT=4000\n" },
      ]);

      const renamed = buildQuickDirectoryRenamePatch(env, "apps/web", "packages/web");
      expect(renamed.hasChanges).toBe(true);
      expect(renamed.patch.files).toEqual([
        { path: "README.md", content: "# docs" },
        { path: "packages/web/.env", content: "PORT=3000\n" },
      ]);
    });
  });

  describe("pages/settings/format.ts", () => {
    test("preserves unitLabel across locale switches, parseNumber comma decimals, settingsFileName, and valueText maps", () => {
      const prevDoc = globalThis.document;
      if (typeof globalThis.document === "undefined") {
        (globalThis as { document?: unknown }).document = { documentElement: { lang: "en" } };
      }
      try {
        installCatalog({
          en: {
            "settingsWindow.settingsFile": "Settings File",
            "settingsPage.points": "pt",
            "settingsPage.seconds": "s",
            "settingsPage.minutes": "min",
          },
          ja: {
            "settingsWindow.settingsFile": "設定ファイル",
          },
        });
        setLocale("en");

        expect(settingsFileName({ settings_file: "/Users/leo/.config/cmux-next.json" } as never)).toBe(
          "cmux-next.json",
        );
        expect(settingsFileName({ settings_file: "cmux.json" } as never)).toBe("cmux.json");
        expect(settingsFileName({ settings_file: "/trailing/" } as never)).toBe("Settings File");
        expect(settingsFileName(null)).toBe("Settings File");

        const hoursRange = { min: 900, max: 86400, step: 900, unit: "seconds" as const, placeholder: 0 };
        const msRange = { min: 0, max: 1000, step: 10, unit: "milliseconds" as const, placeholder: 0 };
        const daysRange = { min: 1, max: 30, step: 1, unit: "days" as const, placeholder: 0 };
        const fracRange = { min: 0, max: 1, step: 0.05, unit: "fraction" as const, placeholder: 0 };

        expect(shownUnit(hoursRange)).toEqual({ unit: "hours", factor: 3600 });
        expect(displayNumber(3600, hoursRange)).toBe("1");
        expect(parseNumber("1,5", hoursRange)).toBe(5400);
        expect(parseNumber("   ", hoursRange)).toBeNull();
        expect(parseNumber("50", fracRange)).toBe(0.5);

        const enHours = unitLabel(hoursRange);
        const enDays = unitLabel(daysRange);
        const enMs = unitLabel(msRange);
        const enFrac = unitLabel(fracRange);
        expect(enHours.length).toBeGreaterThan(0);
        expect(enDays.length).toBeGreaterThan(0);
        expect(enMs.length).toBeGreaterThan(0);
        expect(enFrac).toBe("%");
        // Repeat hits cached values
        expect(unitLabel(hoursRange)).toBe(enHours);
        expect(unitLabel(daysRange)).toBe(enDays);

        // Locale switch invalidates cached Intl unit strings
        setLocale("ja");
        const jaDays = unitLabel(daysRange);
        expect(jaDays).not.toBe(enDays);
        setLocale("en");
        expect(unitLabel(daysRange)).toBe(enDays);

        const mapRow = { id: "browser.siteEngines", kind: "map", default_label: "Default" } as unknown as SchemaRow;
        expect(valueText(mapRow, { "spotify.com": "webkit", "a.com": null, "b.com": [1, 2] })).toBe(
          "spotify.com webkit a.com  b.com 1,2",
        );
        expect(valueText(mapRow, {})).toBe("");
      } finally {
        if (prevDoc === undefined) delete (globalThis as { document?: unknown }).document;
      }
    });
  });

  describe("pages/home-channels/runBlocks.ts", () => {
    const mkStep = (overrides: Partial<HomeRunStep> = {}): HomeRunStep =>
      Object.assign(
        {
          id: "s1",
          seq: 1,
          at: 1000,
          rev: 1,
          kind: "tool" as const,
          status: "done" as const,
          text: "",
          truncated: false,
          attachments: [],
          tool: {
            name: "read_file",
            kind: "",
            title: "",
            output: "",
            files: [],
          },
        },
        overrides,
      ) as HomeRunStep;

    test("preserves noise filtering, kind priority, titleizing, group summaries, and runBlocks grouping", () => {
      expect(
        isHomeToolNoise(mkStep({ tool: { name: "tool_search", kind: "", title: "", output: "  ", files: [] } })),
      ).toBe(true);
      expect(
        isHomeToolNoise(mkStep({ tool: { name: "foo", kind: "", title: "Waiting...", output: "", files: [] } })),
      ).toBe(true);
      expect(
        isHomeToolNoise(
          mkStep({ tool: { name: "foo", kind: "", title: "", input: { path: "a" }, output: "", files: [] } }),
        ),
      ).toBe(false);

      expect(
        homeToolKind(mkStep({ tool: { name: "TodoWrite", kind: "edit", title: "", output: "", files: [] } })),
      ).toBe("tool");
      expect(homeToolKind(mkStep({ tool: { name: "shellExec", kind: "", title: "", output: "", files: [] } }))).toBe(
        "command",
      );
      expect(homeToolKind(mkStep({ tool: { name: "HTMLParser", kind: "", title: "", output: "", files: [] } }))).toBe(
        "tool",
      );
      expect(homeToolKind(mkStep({ tool: { name: "readFile", kind: "", title: "", output: "", files: [] } }))).toBe(
        "read",
      );
      expect(homeToolKind(mkStep({ tool: { name: "grep_files", kind: "", title: "", output: "", files: [] } }))).toBe(
        "search",
      );
      expect(
        homeToolKind(
          mkStep({
            tool: {
              name: "custom",
              kind: "",
              title: "",
              output: "",
              files: [{ path: "x.ts", newText: "hi" } as never],
            },
          }),
        ),
      ).toBe("edit");
      expect(
        homeToolKind(
          mkStep({
            attachments: [{ id: "img" } as never],
            tool: { name: "custom", kind: "", title: "", output: "", files: [] },
          }),
        ),
      ).toBe("capture");

      expect(
        homeToolTitle(
          mkStep({ tool: { name: "my__cool--tool_2", kind: "", title: '{"json":1}', output: "", files: [] } }),
        ),
      ).toBe("My Cool Tool 2");
      expect(homeToolTitle(mkStep({ tool: { name: "123abc", kind: "", title: "", output: "", files: [] } }))).toBe(
        "123abc",
      );
      expect(
        homeToolTitle(
          mkStep({
            tool: {
              name: "bash",
              kind: "",
              title: "Ignored",
              input: { command: "echo hi\necho bye" },
              output: "",
              files: [],
            },
          }),
        ),
      ).toBe("echo hi");

      const group = homeToolGroup([
        mkStep({
          id: "1",
          tool: { name: "bash", kind: "execute", title: "", input: { command: "ls" }, output: "ok", files: [] },
        }),
        mkStep({
          id: "2",
          tool: { name: "grep", kind: "search", title: "Find foo", input: { query: "foo" }, output: "ok", files: [] },
        }),
        mkStep({
          id: "3",
          tool: { name: "glob", kind: "search", title: "Find bar", input: { query: "bar" }, output: "ok", files: [] },
        }),
        mkStep({ id: "4", tool: { name: "tool_search", kind: "", title: "", output: "", files: [] } }),
      ]);
      expect(group.entries.length).toBe(3);
      expect(group.summary).toBe("Ran 1 command, 2 searchs");

      const run = { id: "run-1", rev: 2 } as unknown as HomeRun;
      const blocks = runBlocks(run, [
        mkStep({
          id: "t1",
          tool: { name: "bash", kind: "execute", title: "ls", input: { command: "ls" }, output: "ok", files: [] },
        }),
        { id: "talk-1", at: 1001, kind: "talk", text: "Done", attachments: [] } as unknown as HomeRunStep,
      ]);
      expect(blocks.map((b) => b.kind)).toEqual(["tools", "talk"]);
    });
  });

  describe("offer/offerChoice.ts", () => {
    test("offerDefaults, offerPicks, folderParts, and inheritance preserve exact Codable shapes", () => {
      const catalog: AcpmuxSnapshot["catalog"] = [
        {
          id: "claude",
          name: "Claude Code",
          models: [
            { id: "opus", name: "Opus" },
            { id: "old", name: "Old", unavailable: true },
          ],
        },
        {
          id: "hidden",
          name: "Hidden",
          pickable: false,
          models: [{ id: "m1", name: "M1" }],
        },
      ] as unknown as AcpmuxSnapshot["catalog"];

      const summary = {
        harness: "claude",
        model: "default",
        hostKind: "cloud",
        machine: "box-1",
        configOptions: [
          { id: "model", category: "model", currentValue: "opus", options: [] },
          { id: "effort", category: "thought_level", currentValue: "high", options: [{ value: "high", name: "High" }] },
        ],
        modes: { availableModes: [{ id: "plan", name: "Plan" }] },
      } as unknown as AcpmuxSnapshot["summary"];

      expect(activeOfferModel(summary)).toBe("opus");
      const defaults = offerDefaults(summary, catalog);
      expect(defaults.machine).toBe("box-1");
      expect(defaults.harness).toBe("claude");
      expect(defaults.model).toBe("opus");
      expect(defaults.harnesses?.map((h) => h.value)).toEqual(["claude"]);
      expect(defaults.models.find((m) => m.value === "old")?.disabled).toBe(true);
      expect(defaults.models.find((m) => m.value === "opus")?.disabled).toBeUndefined();
      expect(defaults.effort).toEqual({ configId: "effort", options: [{ value: "high", name: "High" }] });
      expect(defaults.modes).toEqual([{ value: "plan", name: "Plan" }]);

      const offer = { worktree: true } as unknown as Parameters<typeof initialChoice>[0];
      const init = initialChoice(offer, defaults);
      expect(init).toEqual({ worktree: true, harness: "claude", model: "opus" });
      expect(withPick(init, offer, defaults, { harness: "codex" })).toEqual({ worktree: true, harness: "codex" });
      expect(resolveOfferStart({}, { harness: "codex" }, summary)).toEqual({ harness: "codex" });

      expect(folderParts("/Users/you/Projects///")).toEqual({ name: "Projects", parent: "/Users/you" });
      expect(folderParts("///")).toEqual({ name: "/", parent: "" });
      expect(folderParts("/root")).toEqual({ name: "/root", parent: "/" });
      expect(folderParts("local")).toEqual({ name: "local", parent: "" });

      expect(
        offerPicks({
          harness: "claude",
          model: "",
          effort: { configId: "effort", value: "high" },
          mode: "plan",
          modeTicket: "mt",
          effortTicket: 123,
        }),
      ).toEqual({
        harness: "claude",
        effort: { configId: "effort", value: "high" },
        mode: "plan",
        modeTicket: "mt",
      });
    });
  });

  describe("question/model.ts", () => {
    test("decodes Claude/Codex/ACP/normalized permissions, deduplicates options, validates answers, and builds reply params", () => {
      expect(selection(["a"], "  ")).toEqual({ optionIDs: ["a"] });
      expect("other" in selection(["a"], "  ")).toBe(false);
      expect(selection(["a"], " custom ")).toEqual({ optionIDs: ["a"], other: "custom" });

      expect(recommendedLabel("OAuth (Recommended)")).toEqual({ label: "OAuth", recommended: true });
      expect(recommendedLabel("OAuth (Recommended)   ")).toEqual({ label: "OAuth", recommended: true });
      expect(recommendedLabel("Plain option")).toEqual({ label: "Plain option", recommended: false });
      expect(recommendedLabel("(Recommended)")).toEqual({ label: "(Recommended)", recommended: false });

      const claudeQ = questionFromPermission({
        permissionId: "p1",
        session: "s1",
        request: {
          toolCall: {
            toolCallId: "tc1",
            _meta: { claude: { tool: "AskUserQuestion" } },
            rawInput: {
              questions: [
                {
                  question: "Pick one",
                  header: "Choice",
                  options: [
                    { label: "Same", description: "First", preview: "hello" },
                    { label: "Same", description: "Second" },
                  ],
                },
              ],
            },
          },
          options: [
            { optionId: "allow_once", name: "Allow", kind: "allow_once" },
            { optionId: "reject_once", name: "Deny", kind: "reject_once" },
          ],
        },
      });
      expect(claudeQ).toBeDefined();
      expect(claudeQ!.items[0]!.options.map((o) => o.id)).toEqual(["Same", "Same#2"]);
      expect(hasPreviews(claudeQ!.items[0]!)).toBe(true);
      expect(consentChoice(claudeQ!)).toBeUndefined();

      const probs = answerProblems(claudeQ!, {
        selections: { z_unknown: selection(["x"]), a_unknown: selection(["y"]) },
      });
      expect(probs).toEqual([
        { kind: "unknownItem", item: "a_unknown" },
        { kind: "unknownItem", item: "z_unknown" },
        { kind: "unanswered", item: "q0" },
      ]);

      const ans = { selections: { q0: selection(["Same"]) } };
      const r = reply(claudeQ!, ans);
      expect(r.annotations).toEqual({ "Pick one": { preview: "hello" } });
      expect(replyParams(r)).toEqual({
        sessionId: "s1",
        permissionId: "p1",
        optionId: "allow_once",
        answers: { "Pick one": "Same" },
        annotations: { "Pick one": { preview: "hello" } },
      });
      expect(declineReply(claudeQ!)).toEqual({ session: "s1", permissionId: "p1", optionId: "reject_once" });
      expect(summaryLines(claudeQ!, ans)).toEqual(["Choice: Same"]);

      const acpConsent = questionFromPermission({
        permissionId: "p2",
        session: "s1",
        request: {
          toolCall: { title: "Trust folder?", _meta: { acpmux: { interactive: true } } },
          options: [
            { optionId: "allow_once", name: "Allow", kind: "allow_once" },
            { optionId: "reject_once", name: "Deny", kind: "reject_once" },
          ],
        },
      })!;
      expect(consentChoice(acpConsent)).toEqual({ accept: 0, reject: 1 });
    });
  });

  describe("conversation/messageRuns.ts", () => {
    test("messageRunSummary preserves explicit order, fallback order, and deduplication", () => {
      const t = ((key: string, vars?: Record<string, unknown>) => {
        if (key === "toolRun.separator") return ", ";
        if (key === "messageRun.sent.one") return "sent a message";
        if (key === "messageRun.sent.other") return `sent ${String(vars?.n)} messages`;
        if (key === "messageRun.received.one") return "received a message";
        if (key === "messageRun.received.other") return `received ${String(vars?.n)} messages`;
        if (key === "toolRun.read.one") return "read a file";
        if (key === "toolRun.ran.one") return "ran a command";
        return key;
      }) as Parameters<typeof messageRunSummary>[0];

      const work = [
        {
          id: "w1",
          tool: { id: "t1", title: "Read", kind: "read", status: "completed", rawInput: { file_path: "a.ts" } },
        },
        {
          id: "w2",
          tool: { id: "t2", title: "Run", kind: "execute", status: "completed", rawInput: { command: "ls" } },
        },
      ] as unknown as AcpmuxMessageRun["work"];

      const orderedRun: AcpmuxMessageRun = {
        sent: 2,
        received: 1,
        work,
        failed: 0,
        running: false,
        order: ["ran", "sent", "ran", "received", "read"],
        rows: ["r1", "r2"],
        messages: ["m1"],
      };
      expect(messageRunSummary(t, orderedRun)).toBe("Ran a command, sent 2 messages, received a message, read a file");

      // Legacy run without order falls back to: sent, work, received
      const legacyRun: AcpmuxMessageRun = {
        sent: 1,
        received: 2,
        work,
        failed: 0,
        running: false,
        rows: ["r1"],
        messages: [],
      };
      expect(messageRunSummary(t, legacyRun)).toBe("Sent a message, read a file, ran a command, received 2 messages");

      const compaction = {
        id: "c1",
        version: 1,
        at: 1,
        kind: "compaction",
        compaction: { state: "done" },
      } as unknown as AcpmuxRow;
      const expanded = new Set<string>([messageRunRowId("c1")]);
      expect(openMessageRuns([compaction], 0, 1, expanded)).toBe(`${messageRunRowId("c1")} `);
      expect(foldMessageRuns([compaction], expanded, false)).toEqual([compaction]);
      expect(messageRunFoldFor([compaction], "c1")).toBeUndefined();
    });
  });

  describe("pages/apps/community.ts", () => {
    test("parseCommunityRoute, communityRow, communityDetail, elsewhereRow, and CommunityStore.reload preserve exact behavior", async () => {
      expect(parseCommunityRoute("")).toEqual({ active: false, ref: undefined });
      expect(parseCommunityRoute("#/discover?ref=foo")).toEqual({ active: false, ref: undefined });
      expect(parseCommunityRoute("#/community")).toEqual({ active: true, ref: undefined });
      expect(parseCommunityRoute("#///community/sub?ref=github.com/a/b")).toEqual({
        active: true,
        ref: "github.com/a/b",
      });
      expect(parseCommunityRoute("#/community?x=1&ref=a%2Fb+c&y=2")).toEqual({ active: true, ref: "a/b c" });
      expect(parseCommunityRoute("#/community?ref=&ref=second")).toEqual({ active: true, ref: undefined });
      expect(parseCommunityRoute("#/community?ref&ref=second")).toEqual({ active: true, ref: undefined });
      expect(parseCommunityRoute("#/community2?ref=foo")).toEqual({ active: false, ref: undefined });

      const raw = {
        source: "community",
        ref: "github.com/org/demo",
        name: " Demo ",
        commit: "abc123",
        install_app: "github.com/org/demo@abc123",
        categories: ["ai", 42, "tools"],
        downloads: 12.9,
        stars: -5,
        installed: true,
        readme: "# Hello",
        screenshots: ["https://x/1.png", "", 9],
        versions: [
          { version: "1.0.0", tag: "v1.0.0", commit: "abc123" },
          { version: "", tag: "bad", commit: "x" },
        ],
      };
      const row = communityRow(raw)!;
      expect(row.name).toBe("Demo");
      expect(row.categories).toEqual(["ai", "tools"]);
      expect(row.downloads).toBe(12);
      expect(row.stars).toBe(0);

      const detail = communityDetail(raw)!;
      expect(detail.readme).toBe("# Hello");
      expect(detail.screenshots).toEqual(["https://x/1.png"]);
      expect(detail.versions).toEqual([{ version: "1.0.0", tag: "v1.0.0", commit: "abc123", date: undefined }]);

      expect(
        elsewhereRow({
          action: "install_on_this_mac",
          ref: "github.com/org/demo",
          commit: "abc123",
          install_app: "github.com/org/demo@abc123",
        })?.kind,
      ).toBe("extension");

      const store = new CommunityStore(
        {
          call: (async () => ({
            source: "community",
            listings: [{ ...raw, kind: "theme" }],
            on_other_devices: [
              { action: "install_on_this_mac", ref: "r", commit: "c", install_app: "r@c" },
              { action: "other" },
            ],
            refreshing: false,
          })) as never,
          subscribe: async () => () => undefined,
        },
        async () => undefined,
        "#/community",
      );
      await store.reload();
      const snap = store.getSnapshot();
      expect(snap.status).toBe("ready");
      expect(snap.rows.length).toBe(1);
      expect(snap.elsewhere.length).toBe(1);
      expect(snap.kinds).toEqual(["extension", "setup", "theme"]);
    });
  });
});
