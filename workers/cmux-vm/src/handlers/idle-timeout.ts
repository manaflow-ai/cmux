import { Effect } from "effect";
import { VmIdleTimeout } from "../api.ts";
import { badRequest, unavailable, vmNotFound } from "../errors.ts";
import { TenantPolicy, resolveIdleTimeout } from "../policy.ts";
import { UpstreamClient } from "../upstream/client.ts";
import { withOwnedVm } from "./common.ts";

/** POST /v1/vms/{vmId}/idle-timeout: the create's idle rules (resolveIdleTimeout) for a VM that exists. */
export const setVmIdleTimeout = (vmId: string, requested: number) => withOwnedVm(vmId, "vm:write", "write", (caller, vm, proofs) => Effect.gen(function* () {
  const policy = yield* TenantPolicy;
  const idle = resolveIdleTimeout(policy, caller.value.tenantId, requested);
  if (!idle.ok) return yield* Effect.fail(badRequest(idle.message));
  const upstream = yield* UpstreamClient;
  yield* upstream.setIdleTimeout(vm, proofs, idle.seconds).pipe(Effect.mapError((error) => error.status === 404 ? vmNotFound() : unavailable(error)));
  return new VmIdleTimeout({ id: vm.value, idleTimeoutSeconds: idle.seconds });
}));
