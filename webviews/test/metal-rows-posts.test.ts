// l10n-allow-file: test fixtures.
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { expect, setSystemTime, test } from "bun:test";
import { POSTS, recordPosts } from "./support/metalRowsPosts";

/// The app's own tests replay these files (CmuxNextAgentPaneTests `AgentPaneMetalPageRowsTests`), so each is
/// what the page sends now. `METAL_ROWS_RECORD=1 bun test test/metal-rows-posts.test.ts` writes them again.
const folder = join(
  import.meta.dir,
  "../../Packages/macOS/CmuxNext/Tests/Fixtures/MetalTranscript/page-rows",
);

for (const name of Object.keys(POSTS) as (keyof typeof POSTS)[]) {
  test(`the posts of the app's "${name}" chat are the ones the page sends`, async () => {
    setSystemTime(new Date("2026-12-01T12:00:00Z"));
    try {
      const recorded = `${JSON.stringify(await recordPosts(name), null, 1)}\n`;
      const file = join(folder, `${name}.json`);
      if (process.env.METAL_ROWS_RECORD) writeFileSync(file, recorded);
      expect(recorded).toBe(readFileSync(file, "utf8"));
    } finally {
      setSystemTime();
    }
  });
}
