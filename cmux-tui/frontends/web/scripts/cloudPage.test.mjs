import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { deflateRawSync } from "node:zlib";
import { describe, expect, it } from "vitest";
import { CloudPage, framed } from "./cloudPage.mjs";

const HTML =
  '<!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1" /><script src="a.js"></script><script>one()</script></head><body><script type="module">\nimport "x";\n</script></body></html>';

describe("the Mac's page in a frame", () => {
  it("runs the host script first, and only the page's own scripts", () => {
    const { document, policy } = framed(HTML);
    expect(document.indexOf("/cloudFrame.js")).toBeLessThan(document.indexOf("a.js"));
    const scripts = policy.split("; ").find((part) => part.startsWith("script-src"));
    expect(scripts.match(/'sha256-/g)).toHaveLength(2);
    expect(scripts).not.toMatch(/'unsafe-/);
    // What an agent writes cannot call out from the page.
    expect(policy).toContain("default-src 'none'");
    expect(policy).not.toContain("connect-src");
    expect(policy).toContain("frame-ancestors 'self'");
  });
  it("unpacks a packed file, and serves only that page and what pages share", async () => {
    const dir = mkdtempSync(join(tmpdir(), "cloud-page-"));
    for (const name of ["cloud-studio", "__shared", "settings"]) mkdirSync(join(dir, name));
    writeFileSync(join(dir, "cloud-studio/index.html"), HTML);
    writeFileSync(join(dir, "__shared/chunk-ABCDEFGH.js.deflate"), deflateRawSync("let a;"));
    writeFileSync(join(dir, "settings/index.html"), "x");
    writeFileSync(join(dir, "web-abi.json"), "{}");
    const page = new CloudPage(dir);
    const chunk = await page.file("/cloud-page/__shared/chunk-ABCDEFGH.js");
    expect(String(chunk.body)).toBe("let a;");
    expect(chunk.headers["Cache-Control"]).toContain("immutable");
    expect((await page.file("/cloud-page/cloud-studio/index.html")).headers["Content-Type"]).toContain("text/html");
    for (const path of [
      "settings/index.html",
      "web-abi.json",
      "cloud-studio/../settings/index.html",
      "__shared/../web-abi.json",
      "__shared/%2e%2e/web-abi.json",
      "cloud-studio/none.js",
      "__shared/chunk-ABCDEFGH.js.deflate",
    ])
      expect(await page.file(`/cloud-page/${path}`)).toBeNull();
  });
});
