import { expect, test } from "bun:test";
import { isValidElement } from "react";
import { requestPresentation } from "./McpCallRows";
import { exactPretty, rawMembers } from "./toolInputFields";

test("requestPresentation ignores malformed JSON escape keys and prototype keys instead of throwing", () => {
  const alternatives = { path: "rendered-path" };
  // Invalid JSON escape sequence (\x) in a regex-matched key previously threw SyntaxError.
  const malformed = '{\n  "bad\\xkey": "value",\n  "path": "/tmp/a"\n}';
  const rendered = requestPresentation(malformed, alternatives);
  expect(Array.isArray(rendered)).toBe(true);
  const spans = (rendered as unknown[]).filter(
    (part) =>
      isValidElement<{ "data-find-fallback"?: string }>(part) && part.props["data-find-fallback"] === "rendered-path",
  );
  expect(spans).toHaveLength(1);

  // Prototype keys such as toString/constructor must never match Object.prototype properties.
  const protoRequest = '{\n  "toString": "value",\n  "constructor": "other"\n}';
  expect(requestPresentation(protoRequest, alternatives)).toBe(protoRequest);
});

test("exactPretty and rawMembers never throw on malformed JSON string escapes", () => {
  const malformed = '{"key": "bad\\xescape", "count": 9223372036854775807}';
  expect(() => exactPretty(malformed)).not.toThrow();
  expect(exactPretty(malformed)).toContain('"bad\\xescape"');
  expect(exactPretty(malformed)).toContain("9223372036854775807");

  expect(rawMembers(malformed)).toBeUndefined();
  const valid = '{"id": 9223372036854775807, "name": "ok"}';
  expect(rawMembers(valid)?.get("id")).toBe("9223372036854775807");
});
