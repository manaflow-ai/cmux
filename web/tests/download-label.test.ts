import { expect, test } from "bun:test";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

// The header has no room for "Download for Mac": every download button on the
// site says "Download" (the Apple icon already names the platform).
const messagesDir = fileURLToPath(new URL("../messages", import.meta.url));

test("download buttons are labeled Download, not Download for Mac", () => {
  const en = JSON.parse(readFileSync(join(messagesDir, "en.json"), "utf8"));
  expect(en.common.download).toBe("Download");
  expect(en.pricing.free.cta).toBe("Download");
  for (const file of readdirSync(messagesDir).filter((name) => name.endsWith(".json"))) {
    const catalog = JSON.parse(readFileSync(join(messagesDir, file), "utf8"));
    expect({ file, legacyKey: catalog.common?.downloadForMac }).toEqual({ file, legacyKey: undefined });
    expect({ file, label: catalog.common?.download }).not.toEqual({ file, label: undefined });
  }
});
