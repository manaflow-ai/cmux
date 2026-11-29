import { chromium } from "playwright";
const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 560, height: 80 }, deviceScaleFactor: 2 });
for (const name of ["before", "after-total", "after-split"]) {
  await page.goto(`file:///tmp/llt-shots/${name}.html`);
  await page.screenshot({ path: `/tmp/llt-shots/${name}.png` });
}
await browser.close();
