// What one record costs the pane at a chat's length: the chat simulator's long run (sim/scenarios.ts `longRun`)
// with only the pane's own work per step (reducer fold, turnViewFrom, layoutConversation; sim/run.ts `advance`),
// none of the simulator's probes, whose all-rows checks (`check`) grow with the chat on their own.
// Prints, per turn count: mean ms a step, the last 1000 steps' mean (the cost at that length) and the worst step.
// From webviews with dependencies installed: cmux-ci test -- bun ../scripts/measure/chat-sim-step-cost.ts 850 4000
const { createSimulation } = await import(`${process.env.SIMROOT}/src/agent-session/acpmux/sim/run.ts`);
const { longRun } = await import(`${process.env.SIMROOT}/src/agent-session/acpmux/sim/scenarios.ts`);

const sizes = process.argv.slice(2).map(Number);
for (const turns of sizes.length > 0 ? sizes : [850, 4000]) {
  const scenario = longRun(turns);
  const sim = createSimulation(scenario, { rowsInTraceUpTo: 0 });
  const steps = scenario.steps.length;
  const tailFrom = Math.max(0, steps - 1000);
  const started = performance.now();
  let tailStarted = started;
  let worst = 0;
  let rows = 0;
  for (let index = 0; index < steps; index += 1) {
    if (index === tailFrom) tailStarted = performance.now();
    const before = performance.now();
    rows = sim.advance(index)?.length ?? rows;
    worst = Math.max(worst, performance.now() - before);
  }
  const ended = performance.now();
  console.log(
    `turns=${turns} steps=${steps} rows=${rows} mean=${((ended - started) / steps).toFixed(3)}ms ` +
      `last1000=${((ended - tailStarted) / (steps - tailFrom)).toFixed(3)}ms worst=${worst.toFixed(1)}ms`,
  );
}
