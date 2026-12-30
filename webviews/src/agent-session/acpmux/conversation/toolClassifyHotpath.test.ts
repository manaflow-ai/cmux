import { describe, expect, test } from "bun:test";
import { acpmuxSend, acpmuxSendBatch, acpmuxSendCalls, recordedMessageBodyChanges, shellCommands } from "./acpmuxSends";
import { commandMessage, parseStep } from "./agentMessages";
import { dispatchCall } from "./dispatchCalls";
import { whoElseCall } from "./whoElseCalls";
import { toolGroups } from "./toolGroups";
import type { AcpmuxActivity } from "../model";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

function makeActivity(overrides: Partial<Tool>): AcpmuxActivity {
  const tool: Tool = {
    id: overrides.id ?? "t1",
    title: overrides.title ?? "Bash",
    kind: overrides.kind ?? "execute",
    status: overrides.status ?? "completed",
    ...overrides,
  };
  return { kind: "tool", text: tool.title, tool };
}

describe("acpmuxSends POSIX lexer edge cases", () => {
  test("plain words, quotes, ANSI-C escapes, unclosed quotes, and globs", () => {
    const cmds = shellCommands(
      `echo 'hello world' "a\\"b\\$c\\\`d\\\\e\\\nf\\x" $'x\\ny\\tz\\x41' ~user a~b *.ts {a,b} a{b`,
    );
    expect(cmds).toHaveLength(1);
    const words = cmds[0]!.words;
    expect(words.map((w) => w.text)).toEqual([
      "echo",
      "hello world",
      'a"b$c`d\\ef\\x',
      "x\ny\tzx41",
      "~user",
      "a~b",
      "*.ts",
      "{a,b}",
      "a{b",
    ]);
    expect(words.map((w) => w.literal)).toEqual([true, true, true, false, false, true, false, false, true]);
  });

  test("unclosed quotes and expansions mark runs with UNCLOSED sentinel", () => {
    for (const line of [
      `echo 'unclosed`,
      `echo "unclosed`,
      `echo "ends\\"`,
      `echo $'unclosed`,
      `echo $(unclosed`,
      "echo `unclosed",
    ]) {
      const cmds = shellCommands(line);
      expect(cmds).toHaveLength(1);
      expect(cmds[0]!.runs).toContain("\u0000");
    }
    const endQuote = shellCommands(`echo "a\\"`);
    expect(endQuote[0]!.words[1]!.text).toBe('a"');
  });

  test("expansions: variables, special params, arithmetic, parameter expansion, backticks", () => {
    const cmds = shellCommands("cmd $FOO_1 $0 $? $# $* $@ $- $$ $! $ $((1 + $(echo 2))) ${X:-$(date)} `pwd`");
    expect(cmds).toHaveLength(1);
    const words = cmds[0]!.words;
    expect(words.map((w) => w.text)).toEqual([
      "cmd",
      "$FOO_1",
      "$0",
      "$?",
      "$#",
      "$*",
      "$@",
      "$-",
      "$$",
      "$!",
      "$",
      "$((1 + $(echo 2)))",
      "${X:-$(date)}",
      "`pwd`",
    ]);
    // Lone `$` stays literal; every real expansion is non-literal.
    expect(words[10]!.literal).toBe(true);
    expect(words[1]!.literal).toBe(false);
    expect(words[11]!.literal).toBe(false);
    expect(cmds[0]!.runs).toEqual(["echo 2", "date", "pwd"]);
  });

  test("redirects, fds, heredocs (normal, strip, empty, unterminated), and here-strings", () => {
    const clean = shellCommands("cat > /tmp/out.txt < /tmp/in.txt");
    expect(clean).toHaveLength(1);
    expect(clean[0]!.writeFile).toEqual({ text: "/tmp/out.txt", literal: true });
    expect(clean[0]!.stdinFile).toEqual({ text: "/tmp/in.txt", literal: true });
    expect(clean[0]!.writes).toBe(true);

    const withDup = shellCommands("cat > /tmp/out.txt 2>&1 < /tmp/in.txt");
    expect(withDup).toHaveLength(1);
    expect(withDup[0]!.writeFile).toBeUndefined();
    expect(withDup[0]!.stdinFile).toEqual({ text: "/tmp/in.txt", literal: true });
    expect(withDup[0]!.writes).toBe(true);
    expect(withDup[0]!.redirectUnsafe).toBe(true);

    const heredoc = shellCommands("cat <<'EOF' > /tmp/msg.md\nline 1\n\nline 3\nEOF");
    expect(heredoc[0]!.stdin).toEqual({ text: "line 1\n\nline 3\n", literal: true });
    expect(heredoc[0]!.stdinQuoted).toBe(true);
    expect(heredoc[0]!.writeFile).toEqual({ text: "/tmp/msg.md", literal: true });

    const stripped = shellCommands("cat <<-'EOF' > /tmp/msg.md\n\t\tindented\n\tEOF");
    expect(stripped[0]!.stdin).toEqual({ text: "indented\n", literal: true });

    const emptyDoc = shellCommands("cat <<EOF\nEOF");
    expect(emptyDoc[0]!.stdin).toEqual({ text: "", literal: true });

    const unterminated = shellCommands("cat <<EOF\nalpha\nbeta");
    expect(unterminated[0]!.stdin).toEqual({ text: "alpha\nbeta\n", literal: true });

    const unquotedSub = shellCommands("cat <<EOF\nhello $(whoami)\nEOF");
    expect(unquotedSub[0]!.stdin).toEqual({ text: "hello $(whoami)\n", literal: false });
    expect(unquotedSub[0]!.runs).toEqual(["whoami"]);

    const hereString = shellCommands("acpmux send lane <<< 'hi there'");
    expect(hereString[0]!.stdin).toEqual({ text: "hi there\n", literal: true });

    // 8+ digit prefix exceeds the 8-char redirect window and stays a word.
    const longNum = shellCommands("echo 123456789>foo");
    expect(longNum[0]!.words.map((w) => w.text)).toEqual(["echo", "123456789"]);
  });

  test("operators, groups, comments (ASCII and Unicode space), and brace groups", () => {
    const grouped = shellCommands("{ echo a; echo b; } && (echo c) |& tail -1 # trailing comment\necho#notcomment");
    expect(grouped.every((c) => c.grouped === true)).toBe(true);
    expect(grouped.map((c) => c.words.map((w) => w.text))).toEqual([
      ["echo", "a"],
      ["echo", "b"],
      ["echo", "c"],
      ["tail", "-1"],
      ["echo#notcomment"],
    ]);
    expect(grouped[2]!.op).toBe("|");

    // Non-breaking space before `#` is matched by `\s` in JS comment boundary check.
    const unicodeComment = shellCommands("echo a\u00a0#comment");
    expect(unicodeComment[0]!.words.map((w) => w.text)).toEqual(["echo", "a\u00a0#comment"]);
  });
});

describe("recordedMessageBodyChanges and acpmuxSendCalls fast paths", () => {
  test("fast-path resets on non-acp / non-heredoc commands and preserves heredoc & standalone send", () => {
    expect(recordedMessageBodyChanges("git status --short")).toEqual([{ reset: true }]);
    expect(recordedMessageBodyChanges('rg -n "foo" webviews/src/')).toEqual([{ reset: true }]);
    expect(recordedMessageBodyChanges("python3 - <<'PY'\nprint(1)\nPY")).toEqual([{ reset: true }]);
    expect(recordedMessageBodyChanges("cat > relative.md <<'EOF'\nhi\nEOF")).toEqual([{ reset: true }]);
    expect(recordedMessageBodyChanges("cat > /tmp/msg.md <<'EOF'\nhello\nEOF")).toEqual([
      { path: "/tmp/msg.md", text: "hello\n" },
    ]);
    expect(recordedMessageBodyChanges("acpmux send --no-wait lane-1 'hello'")).toEqual([]);
    expect(recordedMessageBodyChanges("acpmux send lane-1 'hi' && echo extra")).toEqual([{ reset: true }]);
    expect(recordedMessageBodyChanges("cargo test -p acpmux --lib")).toEqual([{ reset: true }]);
  });

  test("acpmuxSendCalls handles non-acp, acp non-sends, single sends, loop batches, and function batches", () => {
    expect(acpmuxSendCalls(makeActivity({ command: "git status" }).tool!)).toBeUndefined();
    expect(acpmuxSendCalls(makeActivity({ command: "cargo test -p acpmux --lib" }).tool!)).toBeUndefined();

    const single = acpmuxSendCalls(makeActivity({ command: "acpmux send --no-wait lane-a 'ping'" }).tool!);
    expect(single).toHaveLength(1);
    expect(single![0]!.target).toBe("lane-a");
    expect(single![0]!.text).toBe("ping");

    const loop = acpmuxSendCalls(
      makeActivity({ command: 'for w in a b c; do acpmux send --no-wait "$w" "go $w"; done' }).tool!,
    );
    expect(loop?.map((s) => [s.target, s.text])).toEqual([
      ["a", "go a"],
      ["b", "go b"],
      ["c", "go c"],
    ]);

    const fnBatch = acpmuxSendCalls(
      makeActivity({
        command: 's(){ acpmux send --no-wait "$1" "$2"; }; s alpha "hi 1"; s beta "hi 2"',
      }).tool!,
    );
    expect(fnBatch?.map((s) => [s.target, s.text])).toEqual([
      ["alpha", "hi 1"],
      ["beta", "hi 2"],
    ]);

    // Direct acpmuxSend & acpmuxSendBatch consistency
    expect(acpmuxSend("cargo test -p acpmux")).toBeUndefined();
    expect(acpmuxSendBatch("cargo test -p acpmux")).toBeUndefined();
  });
});

describe("agentMessages quoted/escaped prefilter and parseStep", () => {
  test("quoted and backslash-split commands still match identically", () => {
    expect(commandMessage(`'cmux' "send" --surface s1 "hello world"`)).toEqual({
      channel: "terminal",
      to: "s1",
      text: "hello world",
    });
    expect(commandMessage(`c\\mux s'e'nd "ping"`)).toEqual({
      channel: "terminal",
      to: undefined,
      text: "ping",
    });
    expect(commandMessage(`'tell''-coordinator' --from w1 "ready"`)).toEqual({
      channel: "coordinator",
      to: "coordinator",
      from: "w1",
      text: "ready",
    });
    expect(commandMessage(`echo "hello" >> /tmp/coord'inator'-inbox/leo.jsonl`)).toEqual({
      channel: "mailbox",
      to: "leo",
      text: "hello",
    });
    // Ordinary quoted commands referencing repo `cmux` without `send` must return undefined.
    expect(commandMessage(`cd ~/Projects/cmux && git commit -m "fix bug"`)).toBeUndefined();
    expect(commandMessage(`rg -n "foo" webviews/src/ --glob "*.ts"`)).toBeUndefined();
  });

  test("parseStep handles double-quoted escapes, unclosed quotes, redirects, and descriptors", () => {
    expect(parseStep(`echo "a\\"b\\$c\\\`d\\\\e\\\nf\\z" 'single' 2>&1 >> /tmp/log.txt`)).toEqual({
      words: ["echo", 'a"b$c`d\\e\nf\\z', "single"],
      redirects: ["/tmp/log.txt"],
    });
    expect(parseStep(`echo "unclosed\\"`)).toEqual({
      words: ["echo", 'unclosed"'],
      redirects: [],
    });
    expect(parseStep(`echo ""x foo2>bar 12>baz &>all`)).toEqual({
      words: ["echo", "x", "foo2"],
      redirects: ["bar", "baz", "all"],
    });
  });
});

describe("dispatchCall and whoElseCall lazy JSON & ASCII guard edge cases", () => {
  test("non-dispatch calls with large JSON payloads skip dispatch classification", () => {
    const bigJson = JSON.stringify({ items: Array.from({ length: 100 }, (_, i) => ({ id: i, title: `item ${i}` })) });
    expect(
      dispatchCall(
        makeActivity({
          title: "Bash",
          command: "gh pr list --json number,title",
          inputSummary: JSON.stringify({ command: "gh pr list" }),
          output: bigJson,
        }),
      ),
    ).toBeUndefined();
  });

  test("Codex envelope precedence, unicode-escaped keys, non-ASCII whitespace, and case-insensitive CLI", () => {
    // Non-dispatch Codex server MUST return undefined even if title is "dispatch".
    expect(
      dispatchCall(
        makeActivity({
          title: "dispatch",
          inputSummary: JSON.stringify({ server: "github", tool: "dispatch", arguments: { to: "x" } }),
        }),
      ),
    ).toBeUndefined();

    // Dispatch Codex server with unicode-escaped `"arguments"` key.
    expect(
      dispatchCall(
        makeActivity({
          title: "tool",
          inputSummary: '{"server":"acpmux","tool":"agent_dispatch","\\u0061rguments":{"to":"lane-1","brief":"go"}}',
        }),
      )?.kind,
    ).toBe("dispatch");

    // Unicode-escaped `"event"` key in output with leading standard JSON whitespace.
    expect(
      dispatchCall(
        makeActivity({
          title: "custom",
          output: ' \t\n{"\\u0065vent":{"kind":"report"},"summary":"all green"}',
        }),
      )?.kind,
    ).toBe("report");

    // Case-insensitive CLI acpmux dispatch.
    expect(
      dispatchCall(
        makeActivity({
          title: "Bash",
          command: "cd /repo && ACPMUX dispatch --to lane-2",
        }),
      )?.kind,
    ).toBe("dispatch");

    // whoElseCall case-insensitive CLI + --json requirement.
    expect(
      whoElseCall(
        makeActivity({
          title: "Bash",
          command: "ACPMUX who-else --json",
          status: "in_progress",
        }),
      )?.pending,
    ).toBe(true);
    expect(
      whoElseCall(
        makeActivity({
          title: "Bash",
          command: "acpmux who-else",
          status: "in_progress",
        }),
      ),
    ).toBeUndefined();
  });

  test("toolGroups end-to-end integrates all classifiers cleanly", () => {
    const items: AcpmuxActivity[] = [
      makeActivity({
        id: "w1",
        command: "cat > /tmp/brief.md <<'EOF'\nship it\nEOF",
        startedAt: 1,
        endedAt: 2,
      }),
      makeActivity({
        id: "s1",
        command: "acpmux send --no-wait lane-1 - < /tmp/brief.md",
        output: "sent queued id=1 to=lane-1",
        startedAt: 3,
        endedAt: 4,
      }),
      makeActivity({
        id: "c1",
        command: 'cd ~/Projects/cmux && rg -n "hello" webviews/src/',
        output: JSON.stringify({ matches: 10 }),
        startedAt: 5,
        endedAt: 6,
      }),
      makeActivity({
        id: "m1",
        command: `tell-coordinator --from lane-1 "done"`,
        output: "delivered",
        startedAt: 7,
        endedAt: 8,
      }),
    ];
    const groups = toolGroups(items);
    expect(groups.map((g) => g.type)).toEqual(["item", "send", "item", "message"]);
    const sendGroup = groups[1]!;
    expect(sendGroup.type).toBe("send");
    if (sendGroup.type === "send") {
      expect(sendGroup.send.text).toBe("ship it\n");
    }
  });
});

describe("randomized fuzz invariants across shell lexer and classifiers", () => {
  test("500 deterministic fuzzed shell commands never throw and obey structural invariants", () => {
    let seed = 0x17a5eed;
    const next = () => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed;
    };
    const tokens = [
      "echo",
      "cat",
      "rg",
      "acpmux",
      "send",
      "cmux",
      "tell-coordinator",
      "|",
      "&&",
      "||",
      ";",
      "&",
      "|&",
      ">",
      ">>",
      "2>&1",
      "<",
      "<<'EOF'\nbody\nEOF\n",
      "<<<",
      "'quoted'",
      '"dbl \\" $VAR $(echo x)"',
      "$'a\\nb'",
      "`pwd`",
      "{",
      "}",
      "(",
      ")",
      "# comment\n",
      "/tmp/a.md",
      "coordinator-inbox/x.jsonl",
      "--json",
      "\\n",
      "~",
      "*.ts",
    ];
    for (let i = 0; i < 500; i += 1) {
      const len = 1 + (next() % 12);
      let line = "";
      for (let j = 0; j < len; j += 1) {
        if (j > 0) line += next() % 4 === 0 ? "" : " ";
        line += tokens[next() % tokens.length]!;
      }
      const cmds = shellCommands(line);
      expect(Array.isArray(cmds)).toBe(true);
      const changes = recordedMessageBodyChanges(line);
      expect(Array.isArray(changes)).toBe(true);
      const step = parseStep(line);
      expect(Array.isArray(step.words)).toBe(true);
      expect(Array.isArray(step.redirects)).toBe(true);
      commandMessage(line);
      acpmuxSend(line);
      acpmuxSendBatch(line);
    }
  });
});
