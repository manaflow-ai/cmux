const W = `${process.env.SIMROOT}/src/agent-session/acpmux/sim`;
const { createSimulation } = await import(`${W}/run.ts`);
const { longRun } = await import(`${W}/scenarios.ts`);
for (const n of process.argv.slice(2).map(Number)) {
  const sc = longRun(n);
  const sim = createSimulation(sc, { rowsInTraceUpTo: 0 });
  const steps = sc.steps.length;
  const t0 = performance.now();
  let tailStart = 0, rows = 0, worst = 0;
  for (let i = 0; i < steps; i++) {
    if (i === steps - 1000) tailStart = performance.now();
    const a = performance.now();
    const r = sim.advance(i);
    const d = performance.now() - a;
    if (d > worst) worst = d;
    rows = r?.length ?? rows;
  }
  const end = performance.now();
  console.log(`n=${n} steps=${steps} rows=${rows} advance total ${(end - t0).toFixed(0)} ms, mean ${((end - t0) / steps).toFixed(3)} ms/step, last-1000 ${((end - tailStart) / 1000).toFixed(3)} ms/step, worst ${worst.toFixed(1)} ms`);
}
