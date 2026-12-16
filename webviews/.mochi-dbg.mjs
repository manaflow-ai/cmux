import { chromium as webkit } from "playwright";
const browser = await webkit.launch();
const page = await (
  await browser.newContext({ viewport: { width: 640, height: 320 }, deviceScaleFactor: 2 })
).newPage();
page.on("console", (m) => console.log("console:", m.text().slice(0, 200)));
page.on("pageerror", (e) => console.log("pageerror:", (e.stack || String(e)).slice(0, 900)));
await page.goto("file:///tmp/annshots/attach-plus.html");
await page.waitForTimeout(3000);
await page.screenshot({ path: "/tmp/annshots/dbg.png" });
console.log((await page.evaluate(() => document.body.innerHTML)).slice(0, 1500));
console.log(
  await page.evaluate(() => {
    const e = document.querySelector(".cv-annotation-editor");
    return e ? getComputedStyle(e).visibility + " " + JSON.stringify(e.getBoundingClientRect()) : "none";
  }),
);
await browser.close();
