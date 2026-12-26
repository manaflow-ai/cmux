// l10n-allow-file: test fixture commands, not shipped UI.
import { describe, expect, test } from "bun:test";
import { translatorFor } from "../src/agent-session/acpmux/i18n";
import {
  baseName,
  heredocBodies,
  heredocMarkers,
  isAssignmentOnly,
  isPlumbing,
  isSetup,
  loopSteps,
  mainStep,
  shellWords,
  splitSteps,
  stages,
  substitutions,
  unwrap,
  withoutAssignments,
  withoutHeredocMarkers,
} from "../src/agent-session/acpmux/conversation/shellSteps";
import {
  cleanCommand,
  commandAction,
  commandLine,
  commandSaid,
  inlineScript,
  pipelineSummary,
} from "../src/agent-session/acpmux/conversation/commandActions";
import { shortCommand } from "../src/agent-session/acpmux/conversation/shortCommand";
import { commandRead, programWords, ruleOf } from "../src/agent-session/acpmux/session-info/commandRules";

const tEn = translatorFor("en");
const tJa = translatorFor("ja");

describe("shellSteps edge cases and structural parity", () => {
  test("baseName handles trailing slashes, root paths, and empty strings", () => {
    expect(baseName("")).toBe("");
    expect(baseName("/")).toBe("/");
    expect(baseName("///")).toBe("///");
    expect(baseName("git")).toBe("git");
    expect(baseName("/usr/local/bin/git")).toBe("git");
    expect(baseName("/usr/local/bin/git///")).toBe("git");
    expect(baseName("a/b/c")).toBe("c");
  });

  test("rawSteps / splitSteps handle line continuations, comments, quotes, unclosed quotes, and ;; / \\n;", () => {
    expect(splitSteps("echo a \\\nb && git status")).toEqual(["echo a  b", "git status"]);
    expect(splitSteps("git status # trailing comment\ncargo test")).toEqual(["git status", "cargo test"]);
    expect(splitSteps("echo foo#not-a-comment && git diff")).toEqual(["echo foo#not-a-comment", "git diff"]);
    expect(splitSteps("# full line comment\ngit log -1")).toEqual(["git log -1"]);
    expect(splitSteps("echo 'a && b; c' && echo \"d || e\"")).toEqual(["echo 'a && b; c'", 'echo "d || e"']);
    expect(splitSteps("echo 'unclosed quote && still inside")).toEqual(["echo 'unclosed quote && still inside"]);
    expect(splitSteps("echo a;; git status")).toEqual(["echo a", "git status"]);
    expect(splitSteps("echo a\n; git status")).toEqual(["echo a", "git status"]);
    expect(splitSteps("echo a |& cat")).toEqual(["echo a |& cat"]);
    expect(splitSteps("echo $(git rev-parse HEAD; echo ok) && ls")).toEqual([
      "echo $(git rev-parse HEAD; echo ok)",
      "ls",
    ]);
  });

  test("heredocBodies and mainStep extract heredoc bodies identically in one pass", () => {
    const basic = "cd /repo && python3 - <<'EOF'\nline 1\nline 2\nEOF";
    expect(heredocBodies(basic)).toEqual(["line 1\nline 2"]);
    expect(mainStep(basic).bodies).toEqual(["line 1\nline 2"]);
    expect(heredocMarkers(mainStep(basic).step)).toBe(1);

    const tabbed = "cat <<-END\n\t\thello\n\t\tEND\ngit status";
    expect(heredocBodies(tabbed)).toEqual(["\t\thello"]);
    expect(mainStep(tabbed).step).toBe("cat <<-END");
    expect(mainStep(tabbed).bodies).toEqual(["\t\thello"]);
    expect(mainStep(tabbed).more).toBe(true);

    const emptyBody = "python3 - <<EOF\nEOF";
    expect(heredocBodies(emptyBody)).toEqual([""]);
    expect(mainStep(emptyBody).bodies).toEqual([""]);

    const blankLines = "python3 - <<EOF\n\n\nEOF";
    expect(heredocBodies(blankLines)).toEqual(["\n"]);
    expect(mainStep(blankLines).bodies).toEqual(["\n"]);

    const unterminated = "python3 - <<EOF\nalpha\nbeta\n";
    expect(heredocBodies(unterminated)).toEqual(["alpha\nbeta"]);
    expect(mainStep(unterminated).bodies).toEqual(["alpha\nbeta"]);

    const twoDocs = "echo hi <<A\nfirst\nA\npython3 - <<B\nsecond\nB";
    expect(heredocBodies(twoDocs)).toEqual(["first", "second"]);
    expect(mainStep(twoDocs).step).toBe("python3 - <<B");
    expect(mainStep(twoDocs).bodies).toEqual(["second"]);

    const hereString = "python3 - <<< 'print(1)'";
    expect(heredocBodies(hereString)).toEqual([]);
    expect(heredocMarkers(hereString)).toBe(0);
  });

  test("shellWords preserves exact raw, text, start, end across quotes, escapes, pipes, and unicode whitespace", () => {
    const step = `FOO="a \\"b\\" c" 'd e' f\\ g $(echo hi) \`uname\` |& head -n 5`;
    const words = shellWords(step);
    expect(words[0]).toEqual({ text: 'FOO=a "b" c', raw: 'FOO="a \\"b\\" c"', start: 0, end: 15 });
    expect(words[1]).toEqual({ text: "d e", raw: "'d e'", start: 16, end: 21 });
    expect(words[2]).toEqual({ text: "f g", raw: "f\\ g", start: 22, end: 26 });
    expect(words[3]).toEqual({ text: "$(echo hi)", raw: "$(echo hi)", start: 27, end: 37 });
    expect(words[4]).toEqual({ text: "`uname`", raw: "`uname`", start: 38, end: 45 });
    expect(words[5]).toBe("|");
    expect(words[6]).toEqual({ text: "head", raw: "head", start: 49, end: 53 });

    // Unclosed quotes
    expect(shellWords("echo 'abc")).toEqual([
      { text: "echo", raw: "echo", start: 0, end: 4 },
      { text: "abc", raw: "'abc", start: 5, end: 9 },
    ]);
    expect(shellWords('echo "a\\"b')).toEqual([
      { text: "echo", raw: "echo", start: 0, end: 4 },
      { text: 'a"b', raw: '"a\\"b', start: 5, end: 10 },
    ]);
    // Non-ASCII whitespace (NBSP)
    expect(shellWords("git\u00a0status")).toEqual([
      { text: "git", raw: "git", start: 0, end: 3 },
      { text: "status", raw: "status", start: 4, end: 10 },
    ]);
  });

  test("substitutions handles single/double quotes, backticks, nested parens, and process substitution", () => {
    expect(substitutions("plain-word")).toEqual([]);
    expect(substitutions("$(git rev-parse HEAD)")).toEqual(["git rev-parse HEAD"]);
    expect(substitutions("'$(ignored)'")).toEqual([]);
    expect(substitutions(`"'$(kept)'"`)).toEqual(["kept"]);
    expect(substitutions("`date +%s`")).toEqual(["date +%s"]);
    expect(substitutions("<(cat a)")).toBeUndefined();
    expect(substitutions(">(tee log)")).toBeUndefined();
    // Repeated quotes stress (formerly O(M^2) insideDouble)
    const manyQuotes = `"a" 'b' `.repeat(200) + "$(echo ok)";
    expect(substitutions(manyQuotes)).toEqual(["echo ok"]);
  });

  test("unwrap, stages, isSetup, isPlumbing, withoutAssignments, withoutHeredocMarkers", () => {
    expect(
      unwrap(["FOO=1", "sudo", "-u", "root", "timeout", "-s", "KILL", "30", "env", "-u", "X", "cargo", "test"]),
    ).toEqual(["cargo", "test"]);
    expect(unwrap(["git", "status"])).toEqual(["git", "status"]);
    expect(stages("rg foo src 2>/dev/null | head -20").map((s) => s.words.map((w) => w.text))).toEqual([
      ["rg", "foo", "src"],
      ["head", "-20"],
    ]);
    expect(stages("echo hi > out.txt")[0]?.writes).toBe(true);
    expect(stages("echo hi 2>&1")[0]?.writes).toBe(false);
    expect(isSetup("cd /tmp")).toBe(true);
    expect(isSetup("export A=1")).toBe(true);
    expect(isSetup("export A=$(rm -rf x)")).toBe(false);
    expect(isPlumbing("V=$(git -C /repo rev-parse HEAD)")).toBe(true);
    expect(isPlumbing("V=$(rm -rf /tmp/x)")).toBe(false);
    expect(isAssignmentOnly("A=1 B=2")).toBe(true);
    expect(isAssignmentOnly("git status")).toBe(false);
    expect(withoutAssignments("A=1 B='x y' bun test")).toBe("bun test");
    expect(withoutAssignments("bun test")).toBe("bun test");
    expect(withoutHeredocMarkers("python3 - <<'PY'")).toBe("python3 -");
    expect(withoutHeredocMarkers("git status   ")).toBe("git status");
  });

  test("loopSteps preserves compound keywords, nested groups, and done suffixes", () => {
    const loop = loopSteps('for f in a.ts b.ts; do cat "$f"; done | head -10');
    expect(loop.steps).toEqual(['cat "$f" | head -10']);
    expect(loop.loops).toEqual([[{ name: "f", values: ["a.ts", "b.ts"] }]]);

    const braced = loopSteps("{ git status }");
    expect(braced.steps).toEqual(["git status"]);

    const subshell = loopSteps("(cd /repo && cargo test)");
    expect(subshell.steps).toEqual(["cd /repo", "cargo test"]);
  });
});

describe("commandActions, shortCommand, and commandRules parity & cache isolation", () => {
  test("inlineScript prefers arg files and early-exits on first data file in large scripts", () => {
    const big = "x = 'plain'\n".repeat(400) + 'p = "reports/final.json"\n' + 'q = "other/later.csv"\n';
    expect(inlineScript(`python3 - <<'PY'\n${big}PY`)).toEqual({
      language: "Python",
      file: "final.json",
      more: false,
    });
    expect(inlineScript(`python3 - input.csv <<'PY'\n${big}PY`)).toEqual({
      language: "Python",
      file: "input.csv",
      more: false,
    });
  });

  test("commandSaid caches finished states separately across failed, foreground completed, background completed, and locales", () => {
    const cmd = "sleep 45";
    const failed = commandSaid(tEn, { kind: "execute", command: cmd, status: "failed", exitCode: 1 } as never);
    const done = commandSaid(tEn, { kind: "execute", command: cmd, status: "completed", exitCode: 0 } as never);
    const bgDone = commandSaid(tEn, {
      kind: "execute",
      command: cmd,
      status: "completed",
      exitCode: 0,
      background: { id: "bg1", state: "completed", exitCode: 0 },
    } as never);
    const running = commandSaid(tEn, { kind: "execute", command: cmd, status: "in_progress" } as never);
    expect(failed).toBe("Waiting 45s");
    expect(done).toBe("Waited 45s");
    expect(bgDone).toBe("Waited 45s");
    expect(running).toBe("Waiting 45s");
    // Repeat hits return identical values
    expect(commandSaid(tEn, { kind: "execute", command: cmd, status: "completed", exitCode: 0 } as never)).toBe(done);
    // Locale switch does not leak English cached string
    const jaDone = commandSaid(tJa, { kind: "execute", command: cmd, status: "completed", exitCode: 0 } as never);
    expect(typeof jaDone).toBe("string");
    expect(jaDone).not.toBe(done);
  });

  test("commandRules lazy mainProgram matches staging, pipes, redirects, and heredocs identically", () => {
    expect(programWords("cd /repo && export FOO=1; git status 2>&1 | head -20")).toEqual(["git", "status"]);
    expect(programWords("cd /repo && ")).toEqual(["cd", "/repo"]);
    expect(programWords("   ;  \n  git log -n 5")).toEqual(["git", "log", "-n", "5"]);
    expect(programWords("cd /repo && python3 - <<'EOF'\n" + "print('x')\n".repeat(300) + "EOF")).toEqual([
      "python3",
      "-",
    ]);
    // Mutating programWords result does not poison cache
    const w = programWords("cargo test --lib");
    w.push("MUTATED");
    expect(programWords("cargo test --lib")).toEqual(["cargo", "test", "--lib"]);

    // commandRead cache respects description, fallbackIcon, and locale
    const r1 = commandRead(tEn, { command: "sleep 30" });
    const r2 = commandRead(tEn, { command: "sleep 30" });
    expect(r2).toEqual(r1);
    const rDesc = commandRead(tEn, { command: "sleep 30", description: "hold" });
    expect(rDesc.label).toBe("Waiting 30s · hold");
    const rJa = commandRead(tJa, { command: "sleep 30" });
    expect(rJa.label).not.toBe(r1.label);
  });

  test("shortCommand and cleanCommand handle quoted paths, trailing slashes, and pipelines", () => {
    expect(shortCommand('"/opt/local/bin/cmux" status', 80)).toBe("cmux status");
    expect(shortCommand("cd /repo && ./scripts/build.sh --release", 80)).toBe("build.sh --release");
    expect(cleanCommand("cd /repo && make -j8 2>&1 | tail -20")).toBe("make -j8");
    expect(pipelineSummary('ffmpeg -i a.mov | python3 -c "import sys\nprint(1)"')).toEqual({
      programs: "ffmpeg → python3",
      files: ["a.mov"],
      more: false,
    });
    expect(ruleOf("cd /repo && gh pr merge 123 -R manaflow-ai/cmux --squash")?.rule.id).toBe("gh");
    expect(commandAction("git status")?.key).toBe("command.git.status");
  });

  test("deterministic fuzz over 300 synthetic shell commands never throws and keeps outputs stable across repeated calls", () => {
    let seed = 0x12345678;
    const next = () => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed;
    };
    const pick = <T>(arr: readonly T[]): T => arr[next() % arr.length]!;
    const setups = ["", "cd /tmp/work && ", "export A=1; ", "FOO=bar ", "cd ~/repo && export X=2 && "];
    const progs = [
      "git status",
      "rg 'foo bar' src/a.ts",
      "cat docs/readme.md",
      "python3 - <<'EOF'\nprint(\"x.json\")\nEOF",
      "cargo test -p acpmux",
      "sleep 12",
      'for f in a.ts b.ts; do sed -n "1,20p" "$f"; done',
      "sudo -u root timeout 30 ./bin/run.sh --flag 'v 1'",
      'echo "hi $(date)" > /dev/null',
    ];
    const tails = ["", " 2>&1 | head -10", " | tail -5", " ; ls", " # comment\n", " && echo done"];
    for (let i = 0; i < 300; i += 1) {
      const cmd = `${pick(setups)}${pick(progs)}${pick(tails)}`;
      const m1 = mainStep(cmd);
      const m2 = mainStep(cmd);
      expect(m2).toEqual(m1);
      expect(stages(m1.step)).toEqual(stages(m2.step));
      const tool = { kind: "execute", command: cmd, status: "completed", exitCode: 0 } as never;
      expect(commandSaid(tEn, tool)).toBe(commandSaid(tEn, tool));
      expect(commandLine(cmd, "cleaned", true)).toBe(commandLine(cmd, "cleaned", true));
      expect(shortCommand(cmd, 60)).toBe(shortCommand(cmd, 60));
      expect(commandRead(tEn, { command: cmd })).toEqual(commandRead(tEn, { command: cmd }));
    }
  });
});
