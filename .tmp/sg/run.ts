import { chatReopen } from "../../webviews/bench/stateGrowth";
const t = performance.now();
const g = await chatReopen({ scale: "small" });
console.log("total", (performance.now()-t).toFixed(0), g.ops, g.failures);
