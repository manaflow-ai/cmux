import { chromium } from "playwright";
const b = await chromium.launch({ headless: true });
console.log(b.version());
for (const dsf of [1, 2]) {
  const p = await b.newPage({ deviceScaleFactor: dsf });
  await p.setContent(`<div id=a style="border:0.5px solid red;height:10px;box-sizing:content-box"></div>`);
  console.log(dsf, await p.evaluate(() => [document.getElementById("a")!.getBoundingClientRect().height, getComputedStyle(document.getElementById("a")!).borderTopWidth]));
}
await b.close();
