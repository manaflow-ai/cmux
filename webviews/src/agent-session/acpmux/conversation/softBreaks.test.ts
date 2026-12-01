// l10n-allow-file: test fixtures.
// Long tokens in a message (softBreaks.tsx) end a line at a range's `..` or a path's `/`, never
// mid-hash. Leo 2026-10-28: "WHY IS THIS RENDERING/MESSAGING NOT FIXED YET".
import { expect, test } from "bun:test";
import { isValidElement, type ReactNode } from "react";
import { codeBreaks, softBreaks } from "../../../chat/transcript/conversation/softBreaksModel";

const A = "9127e6194f1c2a9be07d3e6f58a1b2c3d4e50b1a";
const B = "68ab5dda55f4d5d0821cf21a4b520c2397145d00";

/// The text with each `<wbr>` as `|`.
const marked = (nodes: ReactNode[]) => nodes.map((node) => (isValidElement(node) ? "|" : String(node))).join("");

test("a SHA range breaks after its `..` and nowhere inside either hash", () => {
  expect(marked(softBreaks(`Review of manaflow-ai/cmux:${A}..${B} by box`, "k"))).toBe(
    `Review of manaflow-|ai/|cmux:|${A}..|${B} by box`,
  );
});

test("a path breaks after each separator", () => {
  expect(marked(softBreaks("webviews/src/agent-session/PromptText.tsx", "k"))).toBe(
    "webviews/|src/|agent-|session/|PromptText.|tsx",
  );
});

test("short words and a lone hash take no break points", () => {
  expect(softBreaks("Ship it at 2c1e.", "k")).toEqual(["Ship it at 2c1e."]);
  expect(softBreaks(`head ${A} ok`, "k")).toEqual([`head ${A} ok`]);
});

/// Code with each `<wbr>` as `|` and each no-break run as `[run]`.
const code = (nodes: ReactNode[]) =>
  nodes
    .map((node) =>
      isValidElement(node)
        ? node.type === "wbr"
          ? "|"
          : `[${String((node.props as { children?: unknown }).children)}]`
        : String(node),
    )
    .join("");

// cmux#65928: `cloud-chats-7` in a reply wrapped as `cloud-` above and `chats-7` below, the browser's
// own break after a hyphen. In code a hyphen never ends a line.
test("inline code never breaks at a hyphen: a hyphenated name is one run", () => {
  expect(code(codeBreaks("cloud-chats-7", "k"))).toBe("[cloud-chats-7]");
  expect(code(codeBreaks("on cloud-chats-7 now", "k"))).toBe("on [cloud-chats-7] now");
  expect(code(codeBreaks("--timings", "k"))).toBe("[--timings]");
});

test("a long hyphenated path in code breaks only at its other separators", () => {
  expect(code(codeBreaks("webviews/src/agent-session/PromptText.tsx", "k"))).toBe(
    "webviews/|src/|[agent-session/]|PromptText.|tsx",
  );
});

test("code with no hyphen keeps the long-token break points; a very long hyphen run may still wrap", () => {
  expect(code(codeBreaks("outputs/lab/background.html", "k"))).toBe(
    marked(softBreaks("outputs/lab/background.html", "k")),
  );
  const long = "a-".repeat(30) + "z";
  expect(code(codeBreaks(long, "k"))).toBe(long);
  // The text is unchanged: Copy and Find read the same string.
  const text = (nodes: ReactNode[]) =>
    nodes
      .map((node) =>
        isValidElement(node) ? String((node.props as { children?: unknown }).children ?? "") : String(node),
      )
      .join("");
  expect(text(codeBreaks("see webviews/src/agent-session/x-y.ts and cloud-chats-7", "k"))).toBe(
    "see webviews/src/agent-session/x-y.ts and cloud-chats-7",
  );
});
