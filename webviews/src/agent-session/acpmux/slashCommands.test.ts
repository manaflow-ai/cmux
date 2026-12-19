import { describe, expect, test } from "bun:test";
import {
  applyCommand,
  closesFence,
  commandSplice,
  commandWords,
  fenceOpening,
  matchCommands,
  shownName,
  skillsFirst,
  noteCommandPick,
  pickedSkillsOf,
  returnPicks,
  slashMatches,
  slashNames,
  slashTokens,
  slashTrigger,
  SLASH_WORD_MAX,
  withSkillDollars,
  withoutSkillDollars,
  type SlashCommand,
} from "./slashCommands";

// cmux's own commands, two harness built-ins (untagged, `agent`), a skill and a prompt.
const commands: SlashCommand[] = [
  { name: "model", description: "", source: "cmux" },
  { name: "fork", description: "", source: "cmux" },
  { name: "compact", description: "Clear the history but keep a summary", source: "agent" },
  { name: "review", description: "Review a pull request", source: "agent" },
  { name: "review-pr", description: "Review a pull request", source: "skill" },
  { name: "release", description: "", source: "skill" },
  { name: "refactor", description: "", source: "prompt" },
];

describe("slashTrigger: where the `/` menu opens", () => {
  test("a `/word` that is the prompt's first word leads", () => {
    expect(slashTrigger("/", 0)).toEqual({ query: "", length: 1, leading: true });
    expect(slashTrigger("/rev", 0)).toEqual({ query: "rev", length: 4, leading: true });
    // After an attachment or spaces send takes out: the first word still.
    expect(slashTrigger("\uFFFC /rev", 2)).toEqual({ query: "rev", length: 4, leading: true });
  });

  test("after a space or a line break further on it opens mid-prompt", () => {
    expect(slashTrigger("fix it /", 0)).toEqual({ query: "", length: 1, leading: false });
    expect(slashTrigger("fix it /re", 0)).toEqual({ query: "re", length: 3, leading: false });
    expect(slashTrigger("fix it\n/re", 0)).toEqual({ query: "re", length: 3, leading: false });
    // A later block's start (a new paragraph after words) is mid-prompt too.
    expect(slashTrigger("/re", undefined)).toEqual({ query: "re", length: 3, leading: false });
    // Right after an attachment placed in the text.
    expect(slashTrigger("see \uFFFC/re", 0)?.query).toBe("re");
  });

  test("a `/` inside a word, a path or a URL opens nothing", () => {
    expect(slashTrigger("src/app", 0)).toBeUndefined();
    expect(slashTrigger("open http://x/y", 0)).toBeUndefined();
    expect(slashTrigger("a/b", 0)).toBeUndefined();
    expect(slashTrigger("a/", 0)).toBeUndefined();
    // Mid-prompt a second `/` makes the word a path.
    expect(slashTrigger("look in /usr/lo", 0)).toBeUndefined();
  });

  test("the caret leaving the word closes it", () => {
    // A space after the word, or the caret before its `/`.
    expect(slashTrigger("fix it /review ", 0)).toBeUndefined();
    expect(slashTrigger("fix it ", 0)).toBeUndefined();
    expect(slashTrigger("", 0)).toBeUndefined();
  });

  test("a word longer than any command opens nothing", () => {
    expect(slashTrigger(`x /${"a".repeat(SLASH_WORD_MAX)}`, 0)).toBeUndefined();
    expect(slashTrigger(`/${"a".repeat(SLASH_WORD_MAX - 1)}`, 0)?.leading).toBe(true);
  });
});

describe("slashMatches: what the menu lists", () => {
  const names = (trigger: Parameters<typeof slashMatches>[1]) =>
    slashMatches(commands, trigger).map((match) => match.command.name);

  test("at the prompt's start every command, cmux's own and the harness's built-ins included", () => {
    expect(names({ query: "", length: 1, leading: true })).toEqual(commands.map((command) => command.name));
  });

  test("mid-prompt only skills and prompts: built-ins and cmux's own run only from the start", () => {
    expect(names({ query: "", length: 1, leading: false })).toEqual(["review-pr", "release", "refactor"]);
    expect(names({ query: "mo", length: 3, leading: false })).toEqual([]);
    expect(names({ query: "comp", length: 5, leading: false })).toEqual([]);
    expect(names({ query: "re", length: 3, leading: false })).toEqual(["review-pr", "release", "refactor"]);
  });
});

describe("a Codex skill named like a built-in", () => {
  const skill: SlashCommand = { name: "$goal", description: "Run a separate session", source: "skill" };
  const native: SlashCommand = { name: "goal", description: "Set this session's goal", source: "agent" };
  const menu = skillsFirst([skill, native]);
  const list = (word: string) => slashMatches(menu, slashTrigger(word, 0)!);

  test("a leading slash offers the native command first and marks only its skill twin", () => {
    for (const word of ["/", "/go", "/goal"]) {
      const [first, second] = list(word);
      expect(first.command).toEqual(native);
      expect(second.command.name).toBe("$goal");
      expect(second.command.explicitSkill).toBe(true);
    }
    expect(list("/$goal").map((row) => row.command.name)).toEqual(["$goal"]);
    expect(list("$goal").map((row) => row.command.name)).toEqual(["$goal"]);
    expect(list("then /goal").map((row) => row.command.name)).toEqual(["$goal"]);
  });

  test("a deliberate skill pick survives Return and a later native pick clears an old skill choice", () => {
    const [first, second] = list("/goal");
    expect(returnPicks(first, "goal")).toBe(false);
    expect(returnPicks(second, "goal", true)).toBe(true);
    const picks = new Set(["goal"]);
    const picked = applyCommand("/goal", 5, second.command).text;
    expect(withSkillDollars(picked, menu, picks)).toBe("/$goal ");
    noteCommandPick(picks, first.command);
    expect(withSkillDollars("/goal do it", menu, picks)).toBe("/goal do it");
  });

  test("a skill on its own keeps the usual spelling and dispatch", () => {
    const [only] = skillsFirst([skill]);
    expect(only).toEqual(skill);
    const picked = applyCommand("/go", 3, only).text;
    expect(picked).toBe("/goal ");
    expect(withSkillDollars(picked, [skill])).toBe("/$goal ");
  });
});

describe("commandSplice: a pick writes `/name ` over the typed word", () => {
  const pick = (before: string, after: string, name: string, cut = false) => {
    const trigger = slashTrigger(before, 0)!;
    const splice = commandSplice(after, trigger, name, cut);
    const start = before.length - splice.back;
    return {
      text: before.slice(0, start) + splice.text + after.slice(splice.forward),
      caret: start + splice.text.length,
    };
  };

  test("mid-prompt the text before and after stays", () => {
    expect(pick("fix the build then /rev", " it", "review-pr")).toEqual({
      text: "fix the build then /review-pr it",
      caret: "fix the build then /review-pr ".length,
    });
    expect(pick("fix /re", "", "review-pr")).toEqual({ text: "fix /review-pr ", caret: 15 });
  });

  test("the rest of the word after the caret goes, a line break after it stays", () => {
    expect(pick("fix /re", "vxx later", "review-pr").text).toBe("fix /review-pr later");
    expect(pick("fix /re", "\nnext", "review-pr").text).toBe("fix /review-pr \nnext");
    expect(pick("fix /re", "\uFFFC", "review-pr").text).toBe("fix /review-pr \uFFFC");
  });

  test("a rest of the word longer than the read is left whole, never cut", () => {
    const rest = `${"a".repeat(SLASH_WORD_MAX)}\u{1F600}`;
    // Only the first SLASH_WORD_MAX + 1 characters are read: the cut falls inside the emoji.
    const read = rest.slice(0, SLASH_WORD_MAX + 1);
    const picked = pick("fix /re", read, "review-pr", true);
    expect(picked.text).toBe(`fix /review-pr ${read}`);
    expect(pick("fix /re", "vxx", "review-pr", true).text).toBe("fix /review-pr vxx");
  });

  test("at the start it is the old leading pick", () => {
    expect(pick("/mo", "", "model")).toEqual({ text: "/model ", caret: 7 });
  });
});

describe("slashTokens: which `/name` words draw blue", () => {
  const names = slashNames(commands);
  const words = (text: string, lead: number | null = 0) =>
    slashTokens(text, names, { lead: lead ?? undefined }).tokens.map(([from, to]) => text.slice(from, to));

  test("a skill or prompt, at the start or mid-prompt", () => {
    expect(words("/review-pr now")).toEqual(["/review-pr"]);
    expect(words("fix it then /review-pr it")).toEqual(["/review-pr"]);
    expect(words("fix\n/release")).toEqual(["/release"]);
  });

  test("an unknown word or a prefix stays plain", () => {
    expect(words("/revie now")).toEqual([]);
    expect(words("fix /nope")).toEqual([]);
  });

  test("inside a path or a URL never", () => {
    expect(words("src/review-pr")).toEqual([]);
    expect(words("http://x/review-pr")).toEqual([]);
    expect(words("/review-pr/x")).toEqual([]);
  });

  test("cmux's own commands and harness built-ins only as the prompt's first word", () => {
    expect(words("/model opus")).toEqual(["/model"]);
    expect(words("/compact now")).toEqual(["/compact"]);
    expect(words(" \uFFFC /compact", 3)).toEqual(["/compact"]);
    expect(words("then /model and /compact")).toEqual([]);
    expect(words("/model", null)).toEqual([]);
  });

  test("a scan limited to an edit reads only the words it touches", () => {
    const text = "/review-pr a b /release";
    const near = slashTokens(text, names, { lead: 0, from: 22, to: 22 });
    expect(near.tokens.map(([from, to]) => text.slice(from, to))).toEqual(["/release"]);
    expect(near.from).toBe(15);
    // A word cut by the window's edge is not read.
    expect(slashTokens("review-pr", names, { cutStart: true }).tokens).toEqual([]);
    expect(slashTokens("/review-p", names, { cutEnd: true }).tokens).toEqual([]);
  });
});

describe("Codex skills read without their `$`", () => {
  const codex: SlashCommand[] = [
    { name: "init", description: "", source: "agent" },
    { name: "$emil-color", description: "Colour in CSS", source: "skill" },
    { name: "$emil-design-foundations", description: "", source: "skill" },
  ];

  test("the list shows and matches the name without `$`, a typed `$` included", () => {
    const shown = (query: string) =>
      matchCommands(codex, query).map((match) => [shownName(match.command), match.ranges]);
    expect(shownName(codex[1]!)).toBe("emil-color");
    expect(shown("emil-c")).toEqual([["emil-color", [[0, 6]]]]);
    expect(shown("$emil-d")).toEqual([["emil-design-foundations", [[0, 6]]]]);
  });

  test("a pick writes the name without `$`", () => {
    const trigger = slashTrigger("use /emil-c", 0)!;
    expect(commandSplice("", trigger, shownName(codex[1]!)).text).toBe("/emil-color ");
    expect(applyCommand("/emil", 5, codex[2]!).text).toBe("/emil-design-foundations ");
  });

  test("the name without `$` is a command word, the name with it too", () => {
    const names = slashNames(codex);
    const words = (text: string) => slashTokens(text, names, { lead: 0 }).tokens.map(([a, b]) => text.slice(a, b));
    expect(words("use /emil-color and /$emil-design-foundations")).toEqual([
      "/emil-color",
      "/$emil-design-foundations",
    ]);
  });

  test("send writes `/$name` for a `$` skill in a command position, nothing else", () => {
    expect(withSkillDollars("/emil-color fix it", codex)).toBe("/$emil-color fix it");
    expect(withSkillDollars("Use /emil-design-foundations here", codex)).toBe("Use /$emil-design-foundations here");
    expect(withSkillDollars("a\n/emil-color", codex)).toBe("a\n/$emil-color");
    expect(withSkillDollars("see \uFFFCid\uFFFC/emil-color", codex)).toBe("see \uFFFCid\uFFFC/$emil-color");
    // A path, the name inside a word, a longer word, an unknown name and a built-in stay as typed.
    expect(withSkillDollars("src/emil-color", codex)).toBe("src/emil-color");
    expect(withSkillDollars("x/emil-color /emil-colors", codex)).toBe("x/emil-color /emil-colors");
    expect(withSkillDollars("/init then /nope", codex)).toBe("/init then /nope");
    // Already written with `$`: unchanged.
    expect(withSkillDollars("/$emil-color", codex)).toBe("/$emil-color");
    // A name a command also has without `$` is that command's.
    expect(withSkillDollars("/emil-color", [...codex, { name: "emil-color", description: "" }])).toBe("/emil-color");
  });
});

describe("a sent prompt reads its Codex skills as typed", () => {
  const codex: SlashCommand[] = [
    { name: "init", description: "", source: "agent" },
    { name: "$emil-color", description: "Colour in CSS", source: "skill" },
    { name: "$emil-design-vocabulary", description: "", source: "skill" },
  ];

  test("`/$name` of a skill in the list, in a command position, reads `/name`", () => {
    expect(withoutSkillDollars("hello lets use /$emil-design-vocabulary to figure it out", codex)).toBe(
      "hello lets use /emil-design-vocabulary to figure it out",
    );
    expect(withoutSkillDollars("/$emil-color\n/$emil-color", codex)).toBe("/emil-color\n/emil-color");
    expect(withoutSkillDollars("see \uFFFCid\uFFFC/$emil-color", codex)).toBe("see \uFFFCid\uFFFC/emil-color");
  });

  test("other dollars, names not in the list, paths, words and code stay", () => {
    for (const text of [
      "echo $HOME costs $5",
      "cd /$HOME and /$5",
      "compare /$source to /source",
      "src/$emil-color and x/$emil-color",
      "/$emil-color/x",
      "run `/$emil-color` here",
      "run `` a ` /$emil-color `` here",
      "```\n/$emil-color\n```",
      "  ````md\nuse /$emil-color\n```\nstill /$emil-color\n````",
      "a\n~~~sh\nuse /$emil-color\n~~~",
      "```\nunclosed /$emil-color",
    ])
      expect(withoutSkillDollars(text, codex)).toBe(text);
    expect(withoutSkillDollars("`code` then /$emil-color", codex)).toBe("`code` then /emil-color");
    expect(withoutSkillDollars("an ` unclosed tick then /$emil-color", codex)).toBe(
      "an ` unclosed tick then /emil-color",
    );
    expect(withoutSkillDollars("``a`` /$emil-color", codex)).toBe("``a`` /emil-color");
    // No list: nothing is known to be a skill.
    expect(withoutSkillDollars("/$emil-color", [])).toBe("/$emil-color");
  });

  test("send skips code the same way: fenced blocks and spaced inline code keep what was typed", () => {
    for (const text of [
      "```\n/emil-color\n```",
      "run ` /emil-color ` here",
      "run `` x /emil-color `` here",
      "~~~\n/emil-color",
    ])
      expect(withSkillDollars(text, codex)).toBe(text);
    expect(withSkillDollars("```\ncode\n```\nthen /emil-color", codex)).toBe("```\ncode\n```\nthen /$emil-color");
  });

  test("an edit of the shown text goes back with its `$`, a literal `/$word` stays one", () => {
    const sent = "use /$emil-color and /init, compare /$source to /source";
    const edited = `${withoutSkillDollars(sent, codex)} please`;
    expect(edited).toBe("use /emil-color and /init, compare /$source to /source please");
    expect(withSkillDollars(edited, codex, pickedSkillsOf(sent, codex))).toBe(`${sent} please`);
    expect([...pickedSkillsOf("`/$emil-color` and /$emil-design-vocabulary and /$source", codex)]).toEqual([
      "emil-design-vocabulary",
    ]);
  });

  test("where a command shares a skill's name, the prompt's first word is the command's unless picked", () => {
    const both: SlashCommand[] = [...codex, { name: "emil-color", description: "", source: "agent" }];
    expect(withSkillDollars("/emil-color now", both)).toBe("/emil-color now");
    expect(withSkillDollars(" \uFFFCid\uFFFC /emil-color now", both)).toBe(" \uFFFCid\uFFFC /emil-color now");
    expect(withSkillDollars("/emil-color now", both, new Set(["emil-color"]))).toBe("/$emil-color now");
    const sent = "/$emil-color now";
    expect(withSkillDollars(withoutSkillDollars(sent, both), both, pickedSkillsOf(sent, both))).toBe(sent);
  });

  test("mid-prompt only a skill is read, so a `$` skill named like a command always gets its `$`", () => {
    const clash: SlashCommand[] = [
      { name: "review", description: "", source: "agent" },
      { name: "plan", description: "", source: "cmux" },
      { name: "$review", description: "", source: "skill" },
      { name: "$plan", description: "", source: "skill" },
    ];
    expect(withSkillDollars("then /review and /plan", clash)).toBe("then /$review and /$plan");
    expect(withSkillDollars("/review then /review", clash)).toBe("/review then /$review");
  });
});

describe("the code reading send, display and highlights share", () => {
  const codex: SlashCommand[] = [{ name: "$emil-color", description: "", source: "skill" }];

  test("a fence closed after `\r\n` or a lone `\r` ends there, the text kept as it is", () => {
    for (const eol of ["\r\n", "\r"]) {
      const typed = `\`\`\`${eol}/emil-color${eol}\`\`\`${eol}then /emil-color`;
      expect(withSkillDollars(typed, codex)).toBe(`\`\`\`${eol}/emil-color${eol}\`\`\`${eol}then /$emil-color`);
      const sent = `~~~${eol}/$emil-color${eol}~~~${eol}then /$emil-color`;
      expect(withoutSkillDollars(sent, codex)).toBe(`~~~${eol}/$emil-color${eol}~~~${eol}then /emil-color`);
    }
  });

  test("commandWords marks words in code only when asked", () => {
    const text = "use `` a ` /x `` and\n~~~\n/y\n~~~\n/z";
    expect(commandWords(text).map((word) => word.word)).toEqual(["z"]);
    expect(commandWords(text, true).map((word) => [word.word, word.code])).toEqual([
      ["x", true],
      ["y", true],
      ["z", false],
    ]);
  });
});

describe("CommonMark's code reading", () => {
  test("a backtick fence's info string holds no backtick, and a fence has at most three spaces of indent", () => {
    expect(fenceOpening("```ts")).toEqual({ mark: "```", info: "ts" });
    expect(fenceOpening("~~~ a `b`")).toEqual({ mark: "~~~", info: " a `b`" });
    expect(fenceOpening("```x``` y")).toBeUndefined();
    expect(fenceOpening("    ```")).toBeUndefined();
    expect(closesFence("  ````", "```")).toBe(true);
    expect(closesFence("```", "````")).toBe(false);
    expect(closesFence("~~~", "```")).toBe(false);
  });

  test("an inline span never runs over a paragraph's end: a blank line, a fence, a list item", () => {
    const words = (text: string) => commandWords(text, true).map((word) => [word.word, word.code]);
    expect(words("use `x`\n    ```\n/a\n```\n/b")).toEqual([
      ["a", false],
      ["b", true],
    ]);
    expect(words("- a `x\n- b` /c")).toEqual([["c", false]]);
    expect(words("a `x\n\ny` /c")).toEqual([["c", false]]);
    expect(words("a `x\ny` /c")).toEqual([["c", false]]);
    expect(words("a `x\n/y` /c")).toEqual([
      ["y", true],
      ["c", false],
    ]);
  });
});

describe("Return picks only a command the person means", () => {
  const list: SlashCommand[] = [
    { name: "design-vocabulary", description: "", source: "skill" },
    { name: "$emil-color", description: "", source: "skill" },
    { name: "$emil", description: "", source: "skill" },
    { name: "compact", description: "", source: "agent", hint: "instructions" },
  ];
  const mid = (query: string) => slashMatches(list, { query, length: query.length + 1, leading: false });

  test("mid-prompt, scattered letters match nothing: a path or a short word is not a command", () => {
    for (const query of ["dev", "tmp", "etc", "opt", "s"]) expect(mid(query)).toEqual([]);
    expect(mid("voc").map((match) => match.command.name)).toEqual(["design-vocabulary"]);
    // At the start the menu still finds scattered letters.
    expect(matchCommands(list, "dev").map((match) => match.command.name)).toEqual(["design-vocabulary"]);
  });

  test("the name typed in full ranks first", () => {
    expect(matchCommands(list, "emil").map((match) => match.command.name)).toEqual(["$emil", "$emil-color"]);
  });

  test("Return picks the highlighted row whenever the list shows", () => {
    // Leo, 2026-11-20: "i click enter and it should do it".
    const [vocabulary] = mid("voc");
    expect(returnPicks(vocabulary, "voc")).toBe(true);
    expect(returnPicks(mid("des")[0], "des")).toBe(true);
    // Typed in full with no arguments to take: Return sends it.
    expect(returnPicks(mid("design-vocabulary")[0], "design-vocabulary")).toBe(false);
    expect(returnPicks(undefined, "x")).toBe(false);
  });
});
