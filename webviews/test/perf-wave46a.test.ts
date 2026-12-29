import { describe, expect, test } from "bun:test";
import {
  editableKey,
  editableTurns,
  promptTurns,
  trackEditableTurns,
  trackPromptTurns,
} from "../src/agent-session/acpmux/conversation/editPrompt";
import {
  backgroundRunFoldFor,
  backgroundRunLabel,
  backgroundRunRowId,
  foldBackgroundRuns,
  harnessWork,
  openBackgroundRuns,
} from "../src/agent-session/acpmux/conversation/backgroundRuns";
import {
  VIM_INITIAL,
  handleVimKey,
  wordBack,
  wordEnd,
  wordForward,
} from "../src/agent-session/acpmux/composer/vimKeys";
import {
  PERMISSION_GROUP_OPS,
  PermissionRpcError,
  permissionChatRevokeReceipt,
  permissionGroup,
  permissionGroupReceipt,
  permissionGroups,
  supportsPermissionGroups,
} from "../src/agent-session/acpmux/permissions/protocol";
import { sourceLabels, sourcePath } from "../src/agent-session/acpmux/session-info/sourcesSectionModel";
import {
  forgetThoughtChoices,
  thoughtChoices,
  thoughtChoicesNaming,
} from "../src/agent-session/acpmux/conversation/thoughtChoices";
import { activeFormats, applyFormat } from "../src/agent-session/acpmux/markdownFormat";
import { HIGHLIGHTED_LANGUAGES, fileLanguage, isHighlighted } from "../src/agent-session/acpmux/shikiLanguages";
import type { AcpmuxBackgroundRun, AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { Translate } from "../src/agent-session/acpmux/i18n";
import type { SummarySource } from "../src/agent-session/acpmux/summary/sessionSummary";

const mockT = ((key: string, values?: Record<string, unknown>) => {
  if (!values) return key;
  const parts = Object.entries(values)
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([k, v]) => `${k}=${String(v)}`);
  return `${key}(${parts.join(",")})`;
}) as unknown as Translate;

function row(partial: Record<string, unknown>): AcpmuxRow {
  return { id: "r", version: 1, at: 1, kind: "assistant", ...partial } as unknown as AcpmuxRow;
}

describe("Wave 46A — editPrompt.ts", () => {
  test("trackEditableTurns and trackPromptTurns preserve parity, memo identity, and COW isolation", () => {
    const base: AcpmuxRow[] = [
      row({ id: "u1", kind: "user", text: "first" }),
      row({ id: "a1", kind: "assistant", text: "ok" }),
      row({ id: "s1", kind: "turnSummary", seq: 10 }),
      row({ id: "u2", kind: "user", text: "second" }),
      row({ id: "u2-steer", kind: "user", text: "steer", steer: "landed" }),
      row({ id: "u2-fail", kind: "user", text: "failed", failed: true }),
      row({ id: "u2-q", kind: "user", text: "queued", queued: true }),
      row({ id: "u2-p", kind: "user", text: "pending", pending: true }),
      row({ id: "s2", kind: "turnSummary", seq: 20 }),
      row({ id: "u3", kind: "user", text: "third" }),
      row({ id: "s3", kind: "turnSummary", seq: 25 }),
      row({ id: "u4", kind: "user", text: "running" }),
      row({ id: "a4", kind: "assistant", text: "stream-1", streaming: true }),
    ];

    const e0 = trackEditableTurns(base, "claude");
    const p0 = trackPromptTurns(base);

    expect([...e0.seqs]).toEqual([
      ["u2", 10],
      ["u3", 20],
    ]);
    expect([...p0.seqs]).toEqual([
      ["u1", 10],
      ["u2", 20],
      ["u2-steer", 20],
      ["u3", 25],
    ]);
    expect(editableKey(e0.seqs)).toBe("u2:10,u3:20");
    expect(editableKey(new Map())).toBe("");

    // Streaming chunk at tail: must reuse seqs Map and avoid mutating previous
    const stream1 = [
      ...base.slice(0, -1),
      row({ id: "a4", version: 2, kind: "assistant", text: "stream-2", streaming: true }),
    ];
    const e1 = trackEditableTurns(stream1, "claude", e0);
    const p1 = trackPromptTurns(stream1, p0);
    expect(e1.seqs).toBe(e0.seqs);
    expect(p1.seqs).toBe(p0.seqs);
    expect(e1.summaries).toBe(e0.summaries);
    expect(e1.prompts).toBe(e0.prompts);
    expect(p1.users).toBe(p0.users);
    expect(p1.turns).toBe(p0.turns);

    // Diverging branch from e0/p0 that closes turn 4: must NOT mutate e0/p0 arrays!
    const snapSummariesLen = e0.summaries.length;
    const snapPromptsLen = e0.prompts.length;
    const snapUsersLen = p0.users.length;
    const snapTurnsLen = p0.turns.length;

    const closed = [...stream1, row({ id: "s4", kind: "turnSummary", seq: 30 })];
    const e2 = trackEditableTurns(closed, "claude", e0);
    const p2 = trackPromptTurns(closed, p0);
    expect(e0.summaries.length).toBe(snapSummariesLen);
    expect(e0.prompts.length).toBe(snapPromptsLen);
    expect(p0.users.length).toBe(snapUsersLen);
    expect(p0.turns.length).toBe(snapTurnsLen);

    expect([...e2.seqs]).toEqual([
      ["u2", 10],
      ["u3", 20],
      ["u4", 25],
    ]);
    expect([...p2.seqs]).toEqual([
      ["u1", 10],
      ["u2", 20],
      ["u2-steer", 20],
      ["u3", 25],
      ["u4", 30],
    ]);

    // Unlogged turnSummary (no seq) closes preceding prompt without advancing fork seq
    const noSeqRows: AcpmuxRow[] = [
      row({ id: "u1", kind: "user", text: "a" }),
      row({ id: "s1", kind: "turnSummary", seq: 10 }),
      row({ id: "u2", kind: "user", text: "b" }),
      row({ id: "s2-noseq", kind: "turnSummary" }),
      row({ id: "u3", kind: "user", text: "c" }),
      row({ id: "s3", kind: "turnSummary", seq: 30 }),
    ];
    expect([...editableTurns(noSeqRows, "claude")]).toEqual([
      ["u2", 10],
      ["u3", 10],
    ]);

    // Parity with fresh non-incremental scans
    expect([...editableTurns(closed, "claude")]).toEqual([...e2.seqs]);
    expect([...promptTurns(closed)]).toEqual([...p2.seqs]);

    // Family switch & non-editable family
    const eNonEdit = trackEditableTurns(closed, "gemini", e2);
    expect(eNonEdit.seqs.size).toBe(0);
    const eBool = trackEditableTurns(closed, true, eNonEdit);
    expect([...eBool.seqs]).toEqual([...e2.seqs]);

    // Rewind / truncation + duplicate prompt id answered twice keeps latest seq
    const dupRows: AcpmuxRow[] = [
      row({ id: "dup", kind: "user", text: "a" }),
      row({ id: "s1", kind: "turnSummary", seq: 1 }),
      row({ id: "dup", kind: "user", text: "b" }),
      row({ id: "s2", kind: "turnSummary", seq: 2 }),
    ];
    const pDup = trackPromptTurns(dupRows, p2);
    expect([...pDup.seqs]).toEqual([["dup", 2]]);

    // Empty rows fast path
    const pEmpty1 = trackPromptTurns([]);
    const pEmpty2 = trackPromptTurns([], pEmpty1);
    expect(pEmpty2).toBe(pEmpty1);
  });
});

describe("Wave 46A — backgroundRuns.ts", () => {
  test("foldBackgroundRuns handles notifications, failed subagents, bare replies, owned rows, and labels", () => {
    const rows: AcpmuxRow[] = [
      row({ id: "u0", kind: "user", text: "start" }),
      row({ id: "n1", version: 2, at: 10, kind: "user", text: "t1", incoming: { kind: "notice" } }),
      row({ id: "empty1", version: 1, at: 11, kind: "assistant", text: "." }),
      row({ id: "n2", version: 3, at: 12, kind: "user", text: "t2", incoming: { kind: "notice" } }),
      row({ id: "trail-empty", version: 1, at: 13, kind: "assistant", text: "" }),
      // Failed subagents stay separated from harness bursts
      row({
        id: "f1",
        version: 1,
        at: 20,
        kind: "subagentDone",
        subagents: [{ id: "sa1", state: "failed", background: false }],
      }),
      row({
        id: "f2",
        version: 2,
        at: 21,
        kind: "subagentDone",
        subagents: [{ id: "sa2", state: "failed", background: false }],
      }),
      // Messages alone must NOT fold into a backgroundRun
      row({
        id: "m1",
        version: 1,
        at: 30,
        kind: "user",
        text: "msg1",
        incoming: { kind: "message", message: { lineOrigin: "peer" } },
      }),
      row({
        id: "m2",
        version: 1,
        at: 31,
        kind: "user",
        text: "msg2",
        incoming: { kind: "message", message: { lineOrigin: "subagent" } },
      }),
    ];

    expect(harnessWork(rows[1]!)).toBe("notification");
    expect(harnessWork(rows[7]!)).toBe("message");

    const foldedClosed = foldBackgroundRuns(rows, new Set());
    expect(foldedClosed.map((r) => r.id)).toEqual([
      "u0",
      backgroundRunRowId("n1"),
      "trail-empty",
      backgroundRunRowId("f1"),
      "m1",
      "m2",
    ]);
    const notifRun = foldedClosed[1]!;
    expect(notifRun.foldOpen).toBe(false);
    expect(notifRun.backgroundRun?.notifications).toBe(2);
    expect(notifRun.backgroundRun?.rows).toEqual(["n1", "empty1", "n2"]);
    // Version hash: (((3 * 31 + 2) * 31 + 1) * 31 + 3) % 1_000_003 * 2 + 0
    const expectedHash = (((((3 * 31 + 2) % 1_000_003) * 31 + 1) % 1_000_003) * 31 + 3) % 1_000_003;
    expect(notifRun.version).toBe(expectedHash * 2);

    const failRun = foldedClosed[3]!;
    expect(failRun.backgroundRun?.subagents).toBe(2);
    expect(failRun.backgroundRun?.subagentEnd).toBe("failed");
    expect(backgroundRunFoldFor(foldedClosed, "n2")).toBe(backgroundRunRowId("n1"));
    expect(backgroundRunFoldFor(foldedClosed, "missing")).toBeUndefined();

    // Open under second member key
    const expanded = new Set([backgroundRunRowId("n2")]);
    const foldedOpen = foldBackgroundRuns(rows, expanded);
    expect(foldedOpen[1]!.id).toBe(backgroundRunRowId("n2"));
    expect(foldedOpen[1]!.foldOpen).toBe(true);
    expect(foldedOpen[1]!.version).toBe(expectedHash * 2 + 1);
    expect(foldedOpen.slice(2, 5).map((r) => r.id)).toEqual(["n1", "empty1", "n2"]);
    expect(openBackgroundRuns(rows, 0, rows.length, expanded)).toBe(`${backgroundRunRowId("n2")} `);

    // Live mode does not fold harness rows
    const foldedLive = foldBackgroundRuns(rows, new Set(), true);
    expect(foldedLive.some((r) => r.id === backgroundRunRowId("n1"))).toBe(false);
    expect(foldedLive.some((r) => r.id === backgroundRunRowId("f1"))).toBe(true);

    // Mixed subagent end kinds omit subagentEnd
    const mixedSubs: AcpmuxRow[] = [
      row({
        id: "s1",
        version: 1,
        at: 1,
        kind: "subagentDone",
        subagents: [{ id: "a", state: "completed", background: false }],
      }),
      row({
        id: "s2",
        version: 1,
        at: 2,
        kind: "subagentDone",
        subagents: [{ id: "b", state: "cancelled", background: false }],
      }),
    ];
    const mixedFolded = foldBackgroundRuns(mixedSubs, new Set());
    expect(mixedFolded[0]!.backgroundRun?.subagents).toBe(2);
    expect(mixedFolded[0]!.backgroundRun?.subagentEnd).toBeUndefined();

    // Label formatting across harness and non-harness runs
    const mixedHarness: AcpmuxBackgroundRun = {
      finished: 2,
      stopped: 0,
      failed: 1,
      scheduled: 0,
      other: 1,
      commands: 1,
      subagents: 1,
      notifications: 1,
      reports: 2,
      messages: 3,
      rows: ["a", "b"],
    };
    expect(backgroundRunLabel(mockT, mixedHarness)).toBe(
      "backgroundRun.part.notifications.one, backgroundRun.part.reports.other(n=2), backgroundRun.part.messages.other(n=3), backgroundRun.part.subagents.one, backgroundRun.part.commands.one, backgroundRun.part.updates.other(n=2), backgroundRun.failedCount(n=1)",
    );
  });
});

describe("Wave 46A — vimKeys.ts", () => {
  test("ASCII lookup table matches regex classification for all 128 ASCII code units and handles Unicode", () => {
    const refClass = (ch: string): 0 | 1 | 2 => (/\s/.test(ch) ? 0 : /[\p{L}\p{N}_]/u.test(ch) ? 1 : 2);
    // Test transitions across every ASCII character 0..127 paired with a space separator
    for (let code = 0; code < 128; code += 1) {
      const ch = String.fromCharCode(code);
      const cls = refClass(ch);
      const sample = `a ${ch} z`;
      const pos = wordForward(sample, 0);
      if (cls === 0) {
        // Space followed by whitespace (unless double \n) skips straight to z at index 4
        expect(pos).toBe(4);
      } else {
        expect(pos).toBe(2);
      }
      // Pairing with a checks word (1) vs punctuation (2) boundary
      const pair = `a${ch} z`;
      const nextFrom0 = wordForward(pair, 0);
      if (cls === 1) {
        expect(nextFrom0).toBe(3); // same word class as a, skips space to z
      } else if (cls === 2) {
        expect(nextFrom0).toBe(1); // punctuation starts new token at index 1
      } else {
        expect(nextFrom0).toBe(3); // whitespace separates a from z
      }
    }

    // Unicode + empty line + full motion round-trip
    const text = "  café naïve_1::bar\n\n\t日本語 + 42";
    expect(wordForward(text, 0)).toBe(2);
    expect(wordForward(text, 2)).toBe(7);
    expect(wordForward(text, 7)).toBe(14);
    expect(wordForward(text, 14)).toBe(16);
    expect(wordForward(text, 16)).toBe(20); // empty line is a word of its own
    expect(wordForward(text, 20)).toBe(22);
    expect(wordEnd(text, 0)).toBe(5);
    expect(wordBack(text, text.length)).toBe(28);
    expect(wordBack(text, 28)).toBe(26);

    // handleVimKey normal/insert/dd/I/x flows
    const esc = handleVimKey(VIM_INITIAL, { key: "Escape" }, "  hello\n  world", 5);
    expect(esc.handled).toBe(true);
    expect(esc.state.mode).toBe("normal");
    expect(esc.caret).toBe(4);

    const toStart = handleVimKey(esc.state, { key: "I" }, "  hello\n  world", 4);
    expect(toStart.state.mode).toBe("insert");
    expect(toStart.caret).toBe(2);

    const d1 = handleVimKey(esc.state, { key: "d" }, "  hello\n  world", 4);
    expect(d1.state.pending).toBe("d");
    const d2 = handleVimKey(d1.state, { key: "d" }, "  hello\n  world", 4);
    expect(d2.value).toBe("  world");
    expect(d2.caret).toBe(2);
  });
});

describe("Wave 46A — permissions/protocol.ts", () => {
  const validGroup = {
    groupId: "g1",
    sessionId: "s1",
    turnId: null,
    revision: 0,
    state: "pending",
    items: [
      { permissionId: "p1", request: { tool: "bash" }, state: "pending" },
      { permissionId: "p2", request: { tool: "edit" }, state: "resolved" },
    ],
    decisions: ["allow_once", "allow_chat", "deny"],
    decision: null,
  };

  test("parses valid payloads, validates capabilities, and preserves exact error precedence", () => {
    expect(
      supportsPermissionGroups({
        _meta: { acpmux: { operations: Object.values(PERMISSION_GROUP_OPS) } },
      }),
    ).toBe(true);
    expect(
      supportsPermissionGroups({
        _meta: { acpmux: { operations: [PERMISSION_GROUP_OPS.groups] } },
      }),
    ).toBe(false);

    const parsedGroup = permissionGroup(validGroup);
    expect(parsedGroup.items.length).toBe(2);
    expect(parsedGroup.decisions).toEqual(["allow_once", "allow_chat", "deny"]);

    const parsedList = permissionGroups({
      groups: [validGroup],
      chatAllowance: { active: false, expires: "session_stop_or_daemon_restart" },
      coverage: { label: "acp_requests_only", isolation: "unverified", detail: "d" },
      batching: { windowMs: 50, maxItems: 5, maxPendingGroups: 2, maxReceipts: 10 },
      allowRefused: "readonly",
    });
    expect(parsedList.allowRefused).toBe("readonly");
    expect(parsedList.groups.length).toBe(1);

    expect(permissionGroupReceipt({ group: validGroup, replayed: true }).replayed).toBe(true);
    expect(permissionChatRevokeReceipt({ active: false })).toEqual({ active: false });

    // Duplicate decisions rejected
    expect(() => permissionGroup({ ...validGroup, decisions: ["allow_once", "allow_once"] })).toThrow();

    // Duplicate + invalid decision both reject via invalidReply
    expect(() => permissionGroup({ ...validGroup, decisions: ["allow_once", "allow_once", "bogus"] })).toThrow();
    expect(() => permissionGroup({ ...validGroup, decisions: ["bogus"] })).toThrow();
    expect(() => permissionGroup({ ...validGroup, decisions: "not-array" })).toThrow();

    // Invalid states rejected
    expect(() => permissionGroup({ ...validGroup, state: "unknown" })).toThrow();
    expect(() =>
      permissionGroup({
        ...validGroup,
        items: [{ permissionId: "p1", request: {}, state: "bad" }],
      }),
    ).toThrow();

    const rpcErr = new PermissionRpcError({ code: "mutation.indeterminate", data: { group: validGroup } });
    expect(rpcErr.uncertain).toBe(true);
    expect(rpcErr.group?.groupId).toBe("g1");
  });
});

describe("Wave 46A — sourcesSectionModel.ts", () => {
  test("sourceLabels handles non-images, placeholder screenshots, sourced screenshots, and named images", () => {
    const noImages: SummarySource[] = [
      { kind: "file", label: "a.ts" } as SummarySource,
      { kind: "url", label: "https://example.com" } as SummarySource,
    ];
    expect(sourceLabels(mockT, noImages)).toEqual(["a.ts", "https://example.com"]);

    const mixed: SummarySource[] = [
      { kind: "file", label: "index.ts" } as SummarySource,
      { kind: "image", label: "image.png" } as SummarySource,
      { kind: "image", label: "  diagram.png  " } as SummarySource,
      { kind: "image", label: "Pasted Graphic", image: { source: " Figma " } } as SummarySource,
      { kind: "image", label: "blob" } as SummarySource,
    ];
    expect(sourceLabels(mockT, mixed)).toEqual([
      "index.ts",
      "image.screenshotNumbered(number=1)",
      "diagram.png",
      "image.screenshotFromNumbered(number=2,source=Figma)",
      "image.screenshotNumbered(number=3)",
    ]);
  });

  test("sourcePath matches full normalization semantics across clean and dirty paths", () => {
    const refSourcePath = (path: string, cwd?: string): string | undefined => {
      if (!path || path.startsWith("~") || path.includes("\0")) return;
      if (!path.startsWith("/") && !cwd?.startsWith("/")) return;
      const parts: string[] = [];
      for (const part of (path.startsWith("/") ? path : `${cwd}/${path}`).split("/"))
        if (part === "..") parts.pop();
        else if (part && part !== ".") parts.push(part);
      return `/${parts.join("/")}`;
    };

    const cases: [string, string | undefined][] = [
      ["", "/a"],
      ["~/x", "/a"],
      ["/a\0b", "/a"],
      ["rel/file.ts", undefined],
      ["rel/file.ts", "relative/cwd"],
      ["/", undefined],
      ["///", undefined],
      ["/Users/dev/app.ts", undefined],
      ["/Users/dev/app.ts/", undefined],
      ["/Users//dev/./app.ts", undefined],
      ["/Users/dev/../other/app.ts", undefined],
      ["/Users/dev/.env", undefined],
      ["/Users/dev/..foo", undefined],
      ["/../../etc/passwd", undefined],
      ["src/app.ts", "/Users/dev/repo"],
      ["src/app.ts", "/"],
      ["src/app.ts", "/Users/dev/repo/"],
      ["./src/../lib/a.ts", "/Users/dev/repo"],
      ["../sibling/a.ts", "/Users/dev/repo"],
      ["src//a.ts/", "/Users/dev/repo"],
      [".", "/Users/dev/repo"],
      ["..", "/Users/dev/repo"],
      ["..", "/"],
    ];

    for (const [p, cwd] of cases) {
      expect(sourcePath(p, cwd)).toBe(refSourcePath(p, cwd));
    }
  });
});

describe("Wave 46A — thoughtChoices.ts", () => {
  test("thoughtChoicesNaming and forgetThoughtChoices handle bare, thinking:, and verbose: keys", () => {
    thoughtChoices.clear();
    expect(thoughtChoicesNaming("row-1")).toBe("");

    thoughtChoices.set("row-1:thought:0", true);
    thoughtChoices.set("thinking:row-1:thought:1", false);
    thoughtChoices.set("verbose:row-1:thought:2", true);
    thoughtChoices.set("row-10:thought:0", true);
    thoughtChoices.set("thinking:row-2:thought:0", true);

    expect(thoughtChoicesNaming("row-1")).toBe(
      "row-1:thought:0=1,thinking:row-1:thought:1=0,verbose:row-1:thought:2=1",
    );
    expect(thoughtChoicesNaming("row-10")).toBe("row-10:thought:0=1");
    expect(thoughtChoicesNaming("row-missing")).toBe("");

    // forgetThoughtChoices only removes open entries matching predicate (across all views)
    forgetThoughtChoices((id) => id.startsWith("row-1:thought:"));
    expect(thoughtChoicesNaming("row-1")).toBe("thinking:row-1:thought:1=0");
    expect(thoughtChoicesNaming("row-2")).toBe("thinking:row-2:thought:0=1");

    thoughtChoices.clear();
  });
});

describe("Wave 46A — markdownFormat.ts", () => {
  test("activeFormats and applyFormat match caret marks, storedMarks, ranges, and block ancestors", () => {
    const strong = { name: "strong" };
    const emphasis = { name: "emphasis" };
    const strike = { name: "strike_through" };
    const inlineCode = { name: "inlineCode" };
    const link = { name: "link", create: (attrs: unknown) => ({ type: link, attrs }) };
    const schema = {
      marks: { strong, emphasis, strike_through: strike, inlineCode, link },
      nodes: {
        list_item: { name: "list_item" },
        ordered_list: { name: "ordered_list" },
        bullet_list: { name: "bullet_list" },
      },
    };

    const ancestors = [
      { type: { name: "doc" } },
      { type: { name: "blockquote" } },
      { type: { name: "bullet_list" } },
      { type: { name: "toString" } }, // prototype property safety check
      { type: { name: "paragraph" } },
    ];
    const makeState = (opts: { empty: boolean; storedMarks?: any; fromMarks?: any[]; rangeMarks?: Set<any> }) =>
      ({
        schema,
        storedMarks: opts.storedMarks ?? null,
        selection: {
          from: 2,
          to: opts.empty ? 2 : 8,
          empty: opts.empty,
          $from: {
            depth: ancestors.length - 1,
            marks: () => opts.fromMarks ?? [],
            node: (d: number) => ancestors[d],
            before: (d: number) => d * 2,
          },
        },
        doc: {
          rangeHasMark: (_from: number, _to: number, type: unknown) => opts.rangeMarks?.has(type) ?? false,
        },
        tr: {
          setNodeMarkup: (pos: number, target: unknown) => ({ op: "setNodeMarkup", pos, target }),
        },
      }) as any;

    const sEmpty = makeState({ empty: true, fromMarks: [{ type: strong }, { type: inlineCode }] });
    expect([...activeFormats(sEmpty)].sort()).toEqual(["bold", "bulletList", "code", "quote"]);

    const sStored = makeState({ empty: true, storedMarks: [{ type: emphasis }], fromMarks: [{ type: strong }] });
    expect([...activeFormats(sStored)].sort()).toEqual(["bulletList", "italic", "quote"]);

    const sRange = makeState({ empty: false, rangeMarks: new Set([strike, link]) });
    expect([...activeFormats(sRange)].sort()).toEqual(["bulletList", "link", "quote", "strike"]);

    // applyFormat converts bullet_list -> ordered_list in place and focuses view
    let dispatched: unknown;
    let focused = false;
    const view = {
      state: sEmpty,
      dispatch: (tr: unknown) => {
        dispatched = tr;
      },
      focus: () => {
        focused = true;
      },
    } as any;
    const editor = { action: () => {} } as any;
    applyFormat(editor, view, "orderedList");
    expect(dispatched).toEqual({ op: "setNodeMarkup", pos: 4, target: schema.nodes.ordered_list });
    expect(focused).toBe(true);
  });
});

describe("Wave 46A — shikiLanguages.ts", () => {
  test("fileLanguage matches original resolution across extensions, aliases, names, casing, and edge cases", () => {
    const BY_NAME: Record<string, string> = { makefile: "make", dockerfile: "dockerfile" };
    const BY_EXTENSION: Record<string, string> = {
      rs: "rust",
      h: "c",
      kt: "kotlin",
      kts: "kotlin",
      htm: "html",
      yml: "yaml",
      sh: "shellscript",
      zsh: "shellscript",
      bash: "shellscript",
    };
    const refFileLanguage = (path: string): string => {
      const name = path.slice(path.lastIndexOf("/") + 1).toLowerCase();
      if (BY_NAME[name]) return BY_NAME[name];
      const extension = name.includes(".") ? name.slice(name.lastIndexOf(".") + 1) : "";
      const lang = BY_EXTENSION[extension] ?? extension;
      return lang && isHighlighted(lang) ? lang : "text";
    };

    const samples = [
      "src/app.ts",
      "/Users/dev/project/src/App.tsx",
      "lib.rs",
      "header.h",
      "Main.KT",
      "build.kts",
      "index.HTM",
      "config.YML",
      "script.sh",
      "rc.zsh",
      "run.bash",
      "Makefile",
      "dir.v2/Makefile",
      "dir.v2/DOCKERFILE",
      "README",
      "file.",
      ".ts",
      ".gitignore",
      "",
      "foo/bar/",
      "unknown.xyz",
      "toString",
      "foo.toString",
      "foo.constructor",
      "a/b/c.mts",
      "a/b/c.py",
      "a/b/c.makefile",
      "a/b/c.dockerfile",
    ];
    for (const [id, aliases] of Object.entries(HIGHLIGHTED_LANGUAGES)) {
      samples.push(`dir/sample.${id}`);
      samples.push(`dir/SAMPLE.${id.toUpperCase()}`);
      for (const alias of aliases) {
        samples.push(`dir/sample.${alias}`);
        samples.push(`dir/SAMPLE.${alias.toUpperCase()}`);
      }
    }

    for (const path of samples) {
      expect(fileLanguage(path)).toBe(refFileLanguage(path));
    }
  });
});
