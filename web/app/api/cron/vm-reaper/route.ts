import { authorizeCronRequest } from "../../../../services/cronAuth";
import { reportCronFailure, runMonitoredCron } from "../../../../services/observability/cronMonitor";
import { captureVmReaperSummary } from "../../../../services/vms/observability";
import { reapVmResources } from "../../../../services/vms/reaper";
import { reapIdleVmNetworks, runVmWorkflow } from "../../../../services/vms/workflows";

// Bounded batches keep a run well under this budget; the cap only guards a
// hung provider call.
export const maxDuration = 300;

export async function GET(request: Request): Promise<Response> {
  if (!authorizeCronRequest(request).ok) {
    return Response.json({ error: "unauthorized" }, { status: 401 });
  }

  return runMonitoredCron("vm-reaper", async () => {
    try {
      const summary = await runVmWorkflow(reapVmResources());
      // Best effort and bounded; never turns a successful run into a 500.
      await captureVmReaperSummary(summary);
      const networkReap = await reapNetworks();
      return Response.json({ ok: true, ...summary, networkReap });
    } catch (err) {
      reportCronFailure("vm-reaper", err);
      return Response.json({ error: "vm_reaper_failed" }, { status: 500 });
    }
  });
}

/**
 * Deletes personal private networks nothing has used for the idle window
 * (dry run unless CMUX_VM_NETWORK_REAP=on); its failure never fails the run.
 */
async function reapNetworks() {
  try {
    const result = await runVmWorkflow(reapIdleVmNetworks());
    console.info("[VM] cron idle network reap", JSON.stringify(result));
    return result;
  } catch (err) {
    reportCronFailure("vm-reaper", err, {}, { stage: "network_reap", level: "warning" });
    return { error: "network_reap_failed" };
  }
}
