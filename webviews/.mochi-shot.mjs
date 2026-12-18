import { webkit } from "playwright";
const out = "/tmp/annshots";
const browser = await webkit.launch();
for (const v of ["attach-plus", "attach-clip", "attach-menu"]) {
  for (const scheme of ["dark", "light"]) {
    const ctx = await browser.newContext({
      viewport: { width: 640, height: 320 },
      deviceScaleFactor: 2,
      colorScheme: scheme,
    });
    const page = await ctx.newPage();
    await page.goto(`file://${out}/${v}.html`);
    await page.waitForSelector(".cv-annotation-editor", { timeout: 15000 });
    await page.waitForTimeout(800);
    if (v === "attach-menu") {
      await page.click(".cv-annotation-editor__attach");
      await page.waitForTimeout(600);
    }
    await page.screenshot({ path: `${out}/${v}-${scheme}.png` });
    await ctx.close();
  }
}
await browser.close();
console.log("done");
