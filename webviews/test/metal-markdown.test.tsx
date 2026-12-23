// l10n-allow-file: test fixtures.
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { expect, setSystemTime, test } from "bun:test";
import { recordMarkdown } from "./support/metalMarkdown";

/// The app's own tests read this file, so it is what the page sends now.
/// `METAL_ROWS_RECORD=1 bun test test/metal-markdown.test.tsx` writes it again.
const file = join(import.meta.dir, "../../Packages/macOS/CmuxNext/Tests/Fixtures/MetalTranscript/page-markdown.json");

test("the rows and posts of the app's Markdown fixture are the ones the page sends", async () => {
  setSystemTime(new Date("2026-12-01T12:00:00Z"));
  try {
    const recorded = `${JSON.stringify(await recordMarkdown(), null, 1)}\n`;
    if (process.env.METAL_ROWS_RECORD) writeFileSync(file, recorded);
    expect(recorded).toBe(readFileSync(file, "utf8"));
  } finally {
    setSystemTime();
  }
});
