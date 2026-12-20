// l10n-allow-file: test fixtures.
import { expect, test } from "bun:test";
import { mergeSubagentReplies, unwrapTruncatedJsonString } from "./subagent";

test("unwrapTruncatedJsonString decodes truncated JSON-escaped Antigravity replies", () => {
  const raw =
    '"Wave 49A shipped and verified on Linux — Ready-for-Review PR is live!\\n\\n### PR & Branch\\n- PR: #123\\nci te\n<truncated 603 bytes>';
  expect(unwrapTruncatedJsonString(raw)).toBe(
    "Wave 49A shipped and verified on Linux — Ready-for-Review PR is live!\n\n### PR & Branch\n- PR: #123\nci te\n\n<truncated 603 bytes>",
  );
  // Escapes, tabs, quotes, backslashes, and surrogate pairs (including plane 2 U+20000).
  expect(
    unwrapTruncatedJsonString('"Rocket \\uD83D\\uDE80 \\uD840\\uDC00 \\\"ok\\\" \\\\dir\\t1\n<truncated 12 bytes>'),
  ).toBe('Rocket 🚀 𠀀 "ok" \\dir\t1\n\n<truncated 12 bytes>');
  // Mid-escape truncations drop the incomplete trailing escape cleanly.
  expect(unwrapTruncatedJsonString('"Line 1\\nLine 2\\\n<truncated 5 bytes>')).toBe(
    "Line 1\nLine 2\n\n<truncated 5 bytes>",
  );
  expect(unwrapTruncatedJsonString('"Line 1\\nLine 2\\u12\n<truncated 5 bytes>')).toBe(
    "Line 1\nLine 2\n\n<truncated 5 bytes>",
  );
  expect(unwrapTruncatedJsonString('"Rocket \\uD83D\n<truncated 5 bytes>')).toBe("Rocket \n\n<truncated 5 bytes>");
  expect(unwrapTruncatedJsonString('"Rocket \\uD83D\\uDE\n<truncated 5 bytes>')).toBe("Rocket \n\n<truncated 5 bytes>");
  // Single-line truncated string without escapes still drops its stray leading quote.
  expect(unwrapTruncatedJsonString('"Long single line\r\n<truncated 40 bytes>')).toBe(
    "Long single line\n\n<truncated 40 bytes>",
  );
  // Truncated JSON-escaped string without a trailing marker.
  expect(unwrapTruncatedJsonString('"### Heading\\n- item 1')).toBe("### Heading\n- item 1");
});

test("unwrapTruncatedJsonString leaves normal quoted prose untouched", () => {
  expect(unwrapTruncatedJsonString('"Hello" he said')).toBe('"Hello" he said');
  expect(unwrapTruncatedJsonString('"All tests pass."')).toBe('"All tests pass."');
  expect(unwrapTruncatedJsonString('"Hello')).toBe('"Hello');
  expect(unwrapTruncatedJsonString('"Line 1\nLine 2')).toBe('"Line 1\nLine 2');
  expect(unwrapTruncatedJsonString("Plain markdown\n\n### Heading")).toBe("Plain markdown\n\n### Heading");
});

test("mergeSubagentReplies retroactively unescapes persisted truncated JSON replies", () => {
  const replies = mergeSubagentReplies(
    undefined,
    [
      {
        id: "reply-1",
        at: 1000,
        text: '"### Summary\\n- Item 1\n<truncated 80 bytes>',
      },
    ],
    1000,
  );
  expect(replies).toEqual([
    {
      id: "reply-1",
      at: 1000,
      text: "### Summary\n- Item 1\n\n<truncated 80 bytes>",
    },
  ]);
});
