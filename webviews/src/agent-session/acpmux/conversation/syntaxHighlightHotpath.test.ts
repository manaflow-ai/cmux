// l10n-allow-file: synthetic scripts and shell commands for unit & fuzz equivalence tests.
import { describe, expect, test } from "bun:test";
import { jsTokens, MAX_HIGHLIGHTED_SCRIPT, type CodeRole, type CodeToken } from "./jsHighlight";
import { MAX_HIGHLIGHTED_COMMAND, shellTokens, type ShellRole, type ShellToken } from "./shellHighlight";

// ---- Verbatim baseline oracles for strict differential equivalence ----

const REF_JS_KEYWORDS = new Set(
  (
    "await async break case catch class const continue default delete do else export extends finally for " +
    "function if import in instanceof let new of return switch this throw try typeof var void while yield"
  ).split(" "),
);
const REF_JS_LITERALS = new Set(["true", "false", "null", "undefined", "NaN", "Infinity"]);

function pushCodeRef(out: CodeToken[], text: string, role?: CodeRole) {
  if (!text) return;
  const last = out[out.length - 1];
  if (last && last.role === role) last.text += text;
  else out.push(role ? { text, role } : { text });
}

function jsTokensRef(source: string): CodeToken[] {
  const src = source.slice(0, MAX_HIGHLIGHTED_SCRIPT);
  const out: CodeToken[] = [];
  let i = 0;
  while (i < src.length) {
    const c = src[i]!;
    const next = src[i + 1];
    if (c === "/" && next === "/") {
      const end = src.indexOf("\n", i);
      const stop = end < 0 ? src.length : end;
      pushCodeRef(out, src.slice(i, stop), "comment");
      i = stop;
    } else if (c === "/" && next === "*") {
      const end = src.indexOf("*/", i + 2);
      const stop = end < 0 ? src.length : end + 2;
      pushCodeRef(out, src.slice(i, stop), "comment");
      i = stop;
    } else if (c === '"' || c === "'" || c === "`") {
      let j = i + 1;
      while (j < src.length && src[j] !== c && (c === "`" || src[j] !== "\n")) j += src[j] === "\\" ? 2 : 1;
      const stop = Math.min(j + 1, src.length);
      pushCodeRef(out, src.slice(i, stop), "string");
      i = stop;
    } else if (/[0-9]/.test(c) || (c === "." && next !== undefined && /[0-9]/.test(next))) {
      const match = /^(?:0[xXbBoO][\da-fA-F_]+|\d[\d_]*(?:\.\d*)?(?:[eE][+-]?\d+)?|\.\d+)n?/.exec(src.slice(i));
      const text = match?.[0] || c;
      pushCodeRef(out, text, "constant");
      i += text.length;
    } else if (/[A-Za-z_$]/.test(c)) {
      const word = /^[A-Za-z_$][\w$]*/.exec(src.slice(i))![0];
      const after = /^\s*(\(|:(?!:))/.exec(src.slice(i + word.length));
      const prev = src.slice(0, i).trimEnd().slice(-1);
      const role: CodeRole | undefined = REF_JS_KEYWORDS.has(word)
        ? "keyword"
        : REF_JS_LITERALS.has(word)
          ? "constant"
          : after?.[1] === "("
            ? "function"
            : after?.[1] === ":" && (prev === "{" || prev === ",")
              ? "attribute"
              : undefined;
      pushCodeRef(out, word, role);
      i += word.length;
    } else {
      pushCodeRef(out, c);
      i += 1;
    }
  }
  if (src.length < source.length) pushCodeRef(out, source.slice(src.length));
  return out;
}

const REF_SHELL_KEYWORDS = new Set(
  "if then else elif fi for while until do done case esac in function select time ! { } [[ ]]".split(" "),
);
const REF_SHELL_PREFIXES = new Set("sudo exec command builtin nohup xargs env time nice".split(" "));
const REF_SHELL_NAMING = new Set(["for", "case", "select", "function", "in"]);
const REF_SHELL_CONTROL = ["&&", "||", ";;", "|&", "|", ";", "&", "(", ")"];
const REF_SHELL_REDIRECT = /^(\d*)(&>>|&>|>>|>&|<&|>\||<>|>|<)(&?\d+-?|&-)?/;
const REF_SHELL_HEREDOC = /^(\d*)<<(-?)[ \t]*(['"]?)([A-Za-z_][\w.-]*)\3/;
const REF_SHELL_ASSIGN = /^[A-Za-z_]\w*(\[[^\]]*\])?\+?=/;
const REF_SHELL_BREAK = /[\s|&;()<>]/;

function pushShellRef(out: ShellToken[], text: string, role?: ShellRole) {
  if (!text) return;
  const last = out[out.length - 1];
  if (last && last.role === role) last.text += text;
  else out.push(role ? { text, role } : { text });
}

function shellTokensRef(command: string): ShellToken[] {
  const head = command.slice(0, MAX_HIGHLIGHTED_COMMAND);
  const out: ShellToken[] = [];
  let depth = 0;

  function quoteEnd(src: string, at: number, limit = src.length): number {
    const quote = src[at]!;
    let i = at + 1;
    while (i < limit && src[i] !== quote) i += quote === '"' && src[i] === "\\" ? 2 : 1;
    return Math.min(i + 1, limit);
  }

  function groupEnd(src: string, at: number, open: string, close: string, limit = src.length): number {
    let d = 0;
    for (let i = at; i < limit; i++) {
      const c = src[i]!;
      if (c === "\\") i++;
      else if ((c === "'" || c === '"') && open !== "`") i = quoteEnd(src, i, limit) - 1;
      else if (c === open && open !== close) d++;
      else if (c === close && (open === close ? i > at : --d === 0)) return i + 1;
    }
    return limit;
  }

  const startsExpansion = (src: string, at: number) => /^\$(?:[({']|[A-Za-z_0-9?#@*!$-])/.test(src.slice(at, at + 2));

  function expansion(src: string, at: number, limit = src.length): number {
    const name = /^(?:[A-Za-z_]\w*|[0-9?#@*!$-])/.exec(src.slice(at + 1, Math.min(at + 64, limit)));
    const next = at + 1 < limit ? src[at + 1] : undefined;
    if (next !== "(" && next !== "{" && next !== "'" && !name) {
      pushShellRef(out, "$");
      return at + 1;
    }
    if (next === "(") {
      const end = groupEnd(src, at + 1, "(", ")", limit);
      if (src[at + 2] === "(" || depth >= 8) {
        pushShellRef(out, src.slice(at, end), "variable");
        return end;
      }
      pushShellRef(out, "$(", "variable");
      const closed = src[end - 1] === ")";
      depth++;
      try {
        lex(src.slice(at + 2, closed ? end - 1 : end));
      } finally {
        depth--;
      }
      if (closed) pushShellRef(out, ")", "variable");
      return end;
    }
    if (next === "{") {
      const end = groupEnd(src, at + 1, "{", "}", limit);
      pushShellRef(out, src.slice(at, end), "variable");
      return end;
    }
    if (next === "'") {
      const end = quoteEnd(src, at + 1, limit);
      pushShellRef(out, src.slice(at, end), "string");
      return end;
    }
    pushShellRef(out, src.slice(at, at + 1 + name![0].length), "variable");
    return at + 1 + name![0].length;
  }

  function doubleQuoted(src: string, at: number, limit = src.length): number {
    const end = quoteEnd(src, at, limit);
    let from = at;
    for (let i = at + 1; i < end; i++) {
      if (src[i] === "\\") {
        i++;
        continue;
      }
      if (src[i] !== "$" || !startsExpansion(src, i)) continue;
      pushShellRef(out, src.slice(from, i), "string");
      const after = expansion(src, i, end);
      from = after;
      i = after - 1;
    }
    pushShellRef(out, src.slice(from, end), "string");
    return end;
  }

  function word(src: string, at: number, commandAt: boolean): { end: number; keepsCommand: boolean } {
    let end = at;
    while (end < src.length && !REF_SHELL_BREAK.test(src[end]!)) {
      const c = src[end]!;
      if (c === "\\") end += 2;
      else if (c === "'" || c === '"') end = quoteEnd(src, end);
      else if (c === "$" && (src[end + 1] === "(" || src[end + 1] === "{"))
        end = groupEnd(src, end + 1, src[end + 1]!, src[end + 1] === "(" ? ")" : "}");
      else if (c === "`") end = groupEnd(src, end, "`", "`");
      else end++;
    }
    end = Math.min(end, src.length);
    const text = src.slice(at, end);
    let keepsCommand = false;
    let role: ShellRole | undefined;
    let from = at;
    if (commandAt && text.startsWith("-")) {
      role = "flag";
      keepsCommand = true;
    } else if (commandAt) {
      const assign = REF_SHELL_ASSIGN.exec(text);
      if (assign) {
        const name = assign[0].replace(/(\[[^\]]*\])?\+?=$/, "");
        pushShellRef(out, name, "variable");
        pushShellRef(out, assign[0].slice(name.length));
        from = at + assign[0].length;
        keepsCommand = true;
      } else if (REF_SHELL_KEYWORDS.has(text)) {
        pushShellRef(out, text, "keyword");
        return { end, keepsCommand: !REF_SHELL_NAMING.has(text) };
      } else {
        role = "command";
        keepsCommand = REF_SHELL_PREFIXES.has(text);
      }
    } else if (/^--?[^-\d]/.test(text) || text === "--") role = "flag";
    else if (/^\d+(\.\d+)?$/.test(text)) role = "number";
    const eq = role === "flag" ? text.indexOf("=") : -1;
    let plainFrom = from;
    const flush = (to: number) => {
      if (to <= plainFrom) return;
      if (eq >= 0 && role === "flag") {
        const cut = Math.max(plainFrom, Math.min(to, at + eq));
        pushShellRef(out, src.slice(plainFrom, cut), "flag");
        pushShellRef(out, src.slice(cut, to));
      } else pushShellRef(out, src.slice(plainFrom, to), role);
    };
    for (let i = from; i < end;) {
      const c = src[i]!;
      if (c === "\\") {
        i = Math.min(i + 2, end);
        continue;
      }
      if (c === "'") {
        flush(i);
        const stop = quoteEnd(src, i, end);
        pushShellRef(out, src.slice(i, stop), "string");
        i = plainFrom = stop;
        continue;
      }
      if (c === '"') {
        flush(i);
        i = plainFrom = doubleQuoted(src, i, end);
        continue;
      }
      if (c === "`") {
        flush(i);
        const stop = groupEnd(src, i, "`", "`", end);
        pushShellRef(out, src.slice(i, stop), "variable");
        i = plainFrom = stop;
        continue;
      }
      if (c === "$" && startsExpansion(src, i)) {
        flush(i);
        const after = expansion(src, i, end);
        i = plainFrom = Math.min(after, end);
        continue;
      }
      i++;
    }
    flush(end);
    return { end, keepsCommand };
  }

  function lex(src: string) {
    let commandAt = true;
    let target = false;
    const pending: { delimiter: string; strip: boolean }[] = [];
    let i = 0;
    while (i < src.length) {
      const c = src[i]!;
      if (c === "\n") {
        pushShellRef(out, c);
        i++;
        commandAt = true;
        for (const doc of pending.splice(0)) {
          let line = i;
          while (line < src.length) {
            const stop = src.indexOf("\n", line);
            const end = stop < 0 ? src.length : stop;
            const text = src.slice(line, end);
            if ((doc.strip ? text.replace(/^\t+/, "") : text) === doc.delimiter) {
              pushShellRef(out, src.slice(i, line), "string");
              pushShellRef(out, text, "operator");
              i = end;
              break;
            }
            line = end + 1;
            if (stop < 0) {
              pushShellRef(out, src.slice(i), "string");
              i = src.length;
            }
          }
        }
        continue;
      }
      if (/\s/.test(c) || (c === "\\" && src[i + 1] === "\n")) {
        const n = c === "\\" ? 2 : 1;
        pushShellRef(out, src.slice(i, i + n));
        i += n;
        continue;
      }
      if (c === "#") {
        const stop = src.indexOf("\n", i);
        const end = stop < 0 ? src.length : stop;
        pushShellRef(out, src.slice(i, end), "comment");
        i = end;
        continue;
      }
      const rest = src.slice(i, i + 64);
      const heredoc = REF_SHELL_HEREDOC.exec(rest);
      if (heredoc) {
        pushShellRef(out, heredoc[0], "operator");
        pending.push({ delimiter: heredoc[4]!, strip: heredoc[2] === "-" });
        i += heredoc[0].length;
        continue;
      }
      if (rest.startsWith("<<<")) {
        pushShellRef(out, "<<<", "operator");
        i += 3;
        target = true;
        continue;
      }
      const redirect = REF_SHELL_REDIRECT.exec(rest);
      if (redirect && (redirect[1] === "" || /^\s?$/.test(src[i - 1] ?? ""))) {
        pushShellRef(out, redirect[0], "operator");
        i += redirect[0].length;
        target = !redirect[3];
        continue;
      }
      const control = REF_SHELL_CONTROL.find((op) => rest.startsWith(op));
      if (control) {
        pushShellRef(out, control, "operator");
        i += control.length;
        commandAt = control !== ")";
        target = false;
        continue;
      }
      const read = word(src, i, commandAt && !target);
      i = read.end;
      if (target) target = false;
      else commandAt = commandAt && read.keepsCommand;
    }
  }

  lex(head);
  if (head.length < command.length) pushShellRef(out, command.slice(head.length));
  return out;
}

function makeRng(seed: number) {
  let s = seed >>> 0;
  return () => {
    s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
    return s;
  };
}

describe("jsTokens equivalence and edge cases", () => {
  test("matches oracle on every keyword, literal, and comprehensive JS edge cases", () => {
    const allKeywordsAndLiterals = [...REF_JS_KEYWORDS, ...REF_JS_LITERALS].join(" ");
    const cases = [
      "",
      allKeywordsAndLiterals,
      "   \t\n\u00a0\u2028\ufeff  ",
      "const x = 1; // comment with trailing spaces   \nlet y = 2;",
      "/* block */ { a: 1, b : 2, c::3, default: true, fn(): 0 }",
      "/* unterminated block comment   ",
      'const s = "hello \\"world\\"\nnext"; const t = \'unterminated\\',
      "const tpl = `multi\nline \\`escaped\\` ${foo(1)}`;",
      "const nums = [0, 0x, 0x_1, 0x1a_Fn, 0b101, 0b2, 0o77, 0o9a, 1., 1.5, 1e, 1e+, 1e+2, 1e-3n, .5, .5e2, .5n, 1_000n, 00x1];",
      "const obj = { \u00a0 key1 : value1, \u2028 key2: fn(a, b), key3: undefined, key4: NaN, key5: Infinity };",
      "a / b / c; /* nested * / */ /regex/g;",
      "const trailingSlash = 1 /",
      "const a = 'unterminated\\",
      "const b = `unterminated\\",
      "/*".padStart(MAX_HIGHLIGHTED_SCRIPT - 1, " ") + "*/ const after = 1;",
      `${" ".repeat(MAX_HIGHLIGHTED_SCRIPT - 2)}/*` + "*/ const after = 2;",
      `${"a".repeat(MAX_HIGHLIGHTED_SCRIPT - 5)} foo(123) + "tail";`,
      `{ a: 1, ${"x".repeat(MAX_HIGHLIGHTED_SCRIPT + 200)} }`,
    ];
    for (const input of cases) {
      const actual = jsTokens(input);
      const expected = jsTokensRef(input);
      expect(actual).toEqual(expected);
      expect(actual.map((t) => t.text).join("")).toBe(input);
    }
  });

  test("bounded LRU cache stays exact across eviction", () => {
    const scripts = Array.from(
      { length: 180 },
      (_, i) => `const s_${i} = { key_${i}: fn_${i}(${i}, 0x${i.toString(16)}) };`,
    );
    for (const s of scripts) {
      expect(jsTokens(s)).toEqual(jsTokensRef(s));
    }
    for (const s of scripts) {
      expect(jsTokens(s)).toEqual(jsTokensRef(s));
    }
  });

  test("matches oracle on 400 seeded fuzz JS scripts", () => {
    const next = makeRng(0x19a0_0001);
    const atoms = [
      "const",
      "let",
      "async",
      "await",
      "function",
      "return",
      "instanceof",
      "typeof",
      "delete",
      "switch",
      "default",
      "extends",
      "finally",
      "continue",
      "true",
      "false",
      "null",
      "undefined",
      "NaN",
      "Infinity",
      "foo",
      "bar_1234567890",
      "$id",
      "_x",
      "0",
      "0x",
      "0x1f_n",
      "0b101",
      "1.5e-2",
      ".25n",
      "1e+",
      "(",
      ")",
      "{",
      "}",
      ",",
      ":",
      "::",
      ";",
      ".",
      "/",
      "// cmt \n",
      "/* blk */",
      '"str\\"\\n"',
      "'a\nb'",
      "`tpl\n\\`x`",
      " ",
      "\n",
      "\t",
      "\u00a0",
      "\u2028",
    ];
    for (let t = 0; t < 400; t += 1) {
      const len = 10 + (next() % 50);
      let src = "";
      for (let k = 0; k < len; k += 1) src += atoms[next() % atoms.length]!;
      const actual = jsTokens(src);
      const expected = jsTokensRef(src);
      expect(actual).toEqual(expected);
      expect(actual.map((tok) => tok.text).join("")).toBe(src);
    }
  });
});

describe("shellTokens equivalence and edge cases", () => {
  test("matches oracle on all keywords, prefixes, heredocs, and comprehensive shell edge cases", () => {
    const cases = [
      "",
      "   \t\r\n\u00a0  ",
      ...Array.from(REF_SHELL_KEYWORDS, (kw) => `${kw} echo hi`),
      ...Array.from(REF_SHELL_PREFIXES, (p) => `${p} echo hi`),
      `cd ~/src && FOO=1 grep -nE "a|$HOME" src/*.ts 2>/dev/null | head -n 5 # first`,
      `FOO[bar]=1 BAZ+=2 QUX[0]+=val env -u X sudo -u root --flag=val --flag="a$HOME" -- --- - -1 --1 -a -1a 42 3.14 3. 3.1.4`,
      `for f in *.log; do wc -l "$f"; done; case $x in a) echo hi;; esac`,
      `echo "$(echo "$(echo "$(echo "$(echo "$(echo "$(echo "$(echo "$(echo "$(echo deep)")")")")")")")")")"`,
      `echo $(2>&1 cmd) (a)2>b a2>b 1>&2 2>&- <&0 &>>out.log &>err.log >|clobber <>rw <<< "here"`,
      `cat <<EOF <<-'END_2'\nbody1\nEOF\n\t\tEND_2\necho after`,
      `cat <<EOF\nEOF_NO EOF\n\tEOF\nEOF\necho after`,
      `cat <<-EOF\na\tEOF\n\t\tEOF\necho after`,
      `cat <<EOF <<EOF\nfirst\nEOF\nsecond\nEOF`,
      `cat <<'UNTERM'\nline1\nline2`,
      `cat 2<<"Q.1"\nhello\nQ.1\n`,
      `echo "$123 $? $@ $# $* $! $$ $- $" "$'" $'a\\'b' $((1 + 2)) \${a:-b} \`uname -a\``,
      `echo "unterminated $(oops`,
      `echo "trailing \\`,
      `echo 'unterminated`,
      `echo a\\\n  b\r\nc\f\u00a0d`,
      `echo $`,
      `echo $(`,
      `echo "\${unclosed`,
      `echo $(cat <<EOF\nhi\nEOF\n)`,
      `echo ${"a".repeat(MAX_HIGHLIGHTED_COMMAND - 10)} --flag 123 "tail"`,
      `# ${"x".repeat(MAX_HIGHLIGHTED_COMMAND + 500)}\necho after`,
    ];
    for (const input of cases) {
      const actual = shellTokens(input);
      const expected = shellTokensRef(input);
      expect(actual).toEqual(expected);
      expect(actual.map((t) => t.text).join("")).toBe(input);
    }
  });

  test("bounded LRU cache stays exact across eviction", () => {
    const cmds = Array.from({ length: 300 }, (_, i) => `FOO_${i}=1 cmd_${i} --opt=${i} "v=$HOME" 2>&1 | head -n ${i}`);
    for (const c of cmds) {
      expect(shellTokens(c)).toEqual(shellTokensRef(c));
    }
    for (const c of cmds) {
      expect(shellTokens(c)).toEqual(shellTokensRef(c));
    }
  });

  test("matches oracle on 400 seeded fuzz shell commands", () => {
    const next = makeRng(0x19a0_0002);
    const atoms = [
      "echo",
      "sudo",
      "env",
      "exec",
      "nohup",
      "xargs",
      "command",
      "builtin",
      "nice",
      "time",
      "if",
      "then",
      "else",
      "elif",
      "fi",
      "for",
      "while",
      "until",
      "select",
      "function",
      "case",
      "esac",
      "in",
      "do",
      "done",
      "!",
      "{",
      "}",
      "[[",
      "]]",
      "FOO=1",
      "BAR[0]+=x",
      "-n",
      "--",
      "---",
      "-1",
      "--1",
      "--opt=val",
      "42",
      "3.14",
      "&&",
      "||",
      ";;",
      "|&",
      "|",
      ";",
      "&",
      "(",
      ")",
      "2>&1",
      "2>&-",
      "&>>",
      "<<<",
      ">",
      "<",
      "<<EOF",
      "<<-'END'",
      "EOF",
      "\tEND",
      "# comment",
      "'sq'",
      '"dq $VAR"',
      '"dq $(ls)"',
      "$HOME",
      "$1",
      "$?",
      "$",
      "$(cmd -a)",
      "$((1+2))",
      "${x:-y}",
      "$'esc'",
      "`date`",
      "\\\n",
      " ",
      "\t",
      "\n",
      "\r",
      "\u00a0",
      "\\",
    ];
    for (let t = 0; t < 400; t += 1) {
      const len = 8 + (next() % 40);
      let cmd = "";
      for (let k = 0; k < len; k += 1) cmd += atoms[next() % atoms.length]!;
      const actual = shellTokens(cmd);
      const expected = shellTokensRef(cmd);
      expect(actual).toEqual(expected);
      expect(actual.map((tok) => tok.text).join("")).toBe(cmd);
    }
  });
});
