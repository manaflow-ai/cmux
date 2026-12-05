import { expect, test } from "bun:test";
import { isClaudeToken, normalizeClaudeToken } from "./claudeSetupToken";

const token = "sk-ant-oat01-" + "Ab3_-".repeat(20);

test.each([
  ["as printed", token],
  ["padded and with a trailing newline", `  \t${token}\n`],
  ["wrapped across lines", `${token.slice(0, 30)}\n${token.slice(30, 70)}\r\n${token.slice(70)}`],
  ["with a non-breaking and other Unicode spaces", `\u00A0${token.slice(0, 40)}\u2009${token.slice(40)}\u3000`],
  [
    "with zero-width spaces, joiners and a BOM",
    `\uFEFF${token.slice(0, 20)}\u200B${token.slice(20, 50)}\u200D\u2060${token.slice(50)}`,
  ],
  ["with a soft hyphen and direction marks", `\u200E${token.slice(0, 25)}\u00AD${token.slice(25)}\u200F\u202A`],
  ["with control characters", `\u0000${token.slice(0, 10)}\u0007${token.slice(10)}\u007F`],
  ["in terminal colors", `\u001B[32m${token}\u001B[0m`],
  ["inside bracketed paste markers", `\u001B[200~${token}\u001B[201~`],
  ["in double quotes", `"${token}"`],
  ["in single quotes", `'${token}'`],
  ["in backticks", `\`${token}\``],
  ["in curly quotes", `\u201C${token}\u201D`],
  ["after CLAUDE_CODE_OAUTH_TOKEN=", `CLAUDE_CODE_OAUTH_TOKEN=${token}`],
  ["from an export line with quotes", `export CLAUDE_CODE_OAUTH_TOKEN="${token}"\n`],
])("a pasted setup token %s comes out as the token", (_, pasted) => {
  expect(normalizeClaudeToken(pasted)).toBe(token);
  expect(isClaudeToken(pasted)).toBe(true);
});

test("a token's own dashes and underscores stay", () => {
  expect(normalizeClaudeToken("sk-ant-oat01-a-_b__c--d")).toBe("sk-ant-oat01-a-_b__c--d");
});

test.each(["", "not a token", "sk-ant-api03-abcdef", "sk-ant-oat01-has.dots", "Your token: sk-ant-oat01-abc"])(
  "%p is still not a setup token",
  (pasted) => {
    expect(isClaudeToken(pasted)).toBe(false);
  },
);
