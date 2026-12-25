import { expect, test } from "bun:test";
import { readEmbeddedConfig } from "./diffSurface";

function docWith(textContent: string | null): Document {
  return {
    getElementById(id: string) {
      return id === "cmux-diff-viewer-config" && textContent !== null ? { textContent } : null;
    },
  } as unknown as Document;
}

test("readEmbeddedConfig returns null instead of throwing on malformed or non-object JSON", () => {
  expect(readEmbeddedConfig(docWith(null))).toBeNull();
  expect(readEmbeddedConfig(docWith(""))).toBeNull();
  expect(readEmbeddedConfig(docWith("{truncated"))).toBeNull();
  expect(readEmbeddedConfig(docWith("null"))).toBeNull();
  expect(readEmbeddedConfig(docWith("42"))).toBeNull();
  expect(readEmbeddedConfig(docWith("[1,2,3]"))).toBeNull();
  expect(readEmbeddedConfig(docWith('{"mode":"diff"}'))).toEqual({ mode: "diff" } as never);
});
