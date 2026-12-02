import {
  jsonResponse,
  resolveVmRouteAccountScope,
  vmErrorResponse,
  withAuthedVmApiRoute,
} from "../../../../../services/vms/routeHelpers";
import { setSpanAttributes } from "../../../../../services/telemetry";
import { runVmRoute } from "../../../../../services/vms/routeWorkflow";
import { execAnswerBudgetMs, execVm } from "../../../../../services/vms/workflows";
import { vmModelPlaneRevoker } from "../../../../../services/vms/modelPlaneGateway";
import {
  FREESTYLE_MAX_COMMAND_BYTES,
  freestyleExecCommand,
} from "../../../../../services/vms/drivers/freestyle";


// Exec accepts client timeouts up to 15 minutes (MAX_EXEC_TIMEOUT_MS below).
// The function budget must outlive that ceiling or the platform kills the
// invocation mid-command; 960s = the 900s command ceiling plus attach and
// auth overhead.
export const maxDuration = 960;

export async function POST(
  request: Request,
  { params }: { params: Promise<{ id: string }> },
): Promise<Response> {
  return withAuthedVmApiRoute(
    request,
    "/api/vm/[id]/exec",
    { "cmux.vm.operation": "exec" },
    "/api/vm/[id]/exec POST failed",
    async ({ user, span, routeStartedAtMs }) => {
      let rawBody: unknown;
      try {
        rawBody = await request.json();
      } catch {
        return vmErrorResponse({
          error: "vm_invalid_json",
          status: 400,
          message: "Cloud VM exec expected a JSON object body.",
          action: "Send JSON like `{ \"command\": \"pwd\" }`. From the CLI, use `cmux vm exec <id> -- pwd`.",
        });
      }
      if (rawBody === null || typeof rawBody !== "object" || Array.isArray(rawBody)) {
        return vmErrorResponse({
          error: "vm_invalid_request",
          status: 400,
          message: "Cloud VM exec body must be a JSON object.",
          action: "Send JSON like `{ \"command\": \"pwd\" }`. From the CLI, use `cmux vm exec <id> -- pwd`.",
        });
      }
      const body = rawBody as { command?: unknown; timeoutMs?: unknown };
      const command = typeof body.command === "string" ? body.command.trim() : "";
      if (command.length === 0) {
        return vmErrorResponse({
          error: "vm_invalid_command",
          status: 400,
          message: "`command` is required and must be a non-empty string.",
          action: "Pass a shell command, for example `cmux vm exec <id> -- uname -a`.",
          details: { field: "command" },
        });
      }
      const commandBytes = Buffer.byteLength(command, "utf8");
      // Freestyle's limit applies to the command it receives: public exec
      // wraps the caller's command in a home-normalizing shell and quotes it,
      // and every single quote grows to four bytes. Measure that wire form so
      // an oversized command answers 413 here instead of reaching the
      // provider's BAD_REQUEST, which surfaces as a retryable 502.
      const providerCommandBytes = Buffer.byteLength(freestyleExecCommand(command), "utf8");
      if (providerCommandBytes > FREESTYLE_MAX_COMMAND_BYTES) {
        return vmErrorResponse({
          error: "vm_command_too_large",
          status: 413,
          message: `Cloud VM commands must be 64 KiB or smaller once quoted for the machine. This command is ${providerCommandBytes} bytes quoted (${commandBytes} bytes as sent).`,
          action: "Split the command into smaller requests or upload a script and execute the script path.",
          phase: "exec",
          retryable: false,
          details: { commandBytes, providerCommandBytes, maxCommandBytes: FREESTYLE_MAX_COMMAND_BYTES },
        });
      }
      // Clamp the timeout so a client can't tie up provider quota on a runaway exec. Upper
      // bound matches the provider defaults (15 min on Freestyle); negative / non-number
      // values fall back to 30s.
      const MAX_EXEC_TIMEOUT_MS = 15 * 60 * 1000;
      const rawTimeout = body.timeoutMs;
      const timeoutMs = typeof rawTimeout === "number" && Number.isFinite(rawTimeout) && rawTimeout > 0
        ? Math.min(Math.floor(rawTimeout), MAX_EXEC_TIMEOUT_MS)
        : 30_000;

      const { id } = await params;
      const account = resolveVmRouteAccountScope(user, request);
      if (!account.ok) return account.response;
      setSpanAttributes(span, {
        "cmux.vm.id": id,
        "cmux.command_length": commandBytes,
        "cmux.timeout_ms": timeoutMs,
      });
      const run = await runVmRoute(execVm({
        userId: user.id,
        billingTeamId: account.entitlements.billingTeamId,
        maxActiveVms: account.entitlements.maxActiveVms,
        entitlementOverride: account.entitlements.entitlementOverride,
        callerPlanId: account.entitlements.planId,
        teamIds: user.teamIds,
        providerVmId: id,
        command,
        timeoutMs,
        // Measured from the request's start: the client's budget is its
        // timeout plus 5 s from when it sent the request.
        answerWithinMs: execAnswerBudgetMs(timeoutMs, performance.now() - routeStartedAtMs),
        modelPlane: vmModelPlaneRevoker(),
      }), { request });
      if (!run.ok) return run.response;
      const result = run.value;
      setSpanAttributes(span, { "cmux.exec.exit_code": result.exitCode });
      return jsonResponse(result);
    },
    { requireFreshTeamMembership: true },
  );
}
