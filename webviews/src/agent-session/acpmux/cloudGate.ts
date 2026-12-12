// Who may use Cloud from the composer: one rule every Cloud control reads, so no row, menu or option can
// choose Cloud, warm a machine or open Cloud settings for a person the app has not signed in.
//
// The app's answer is the only proof: `cloudSignedIn` is `cloudMachine.list`'s signedIn (cloudMachines.ts),
// undefined until it answers. Not yet known is not signed in: a pick then signs in rather than choosing
// Cloud on a guess. A plan the server says the team does not have (`none`) holds Cloud too; an unknown plan
// does not, because the server refuses a start without one and its card offers the plans (CloudStartView).
// The server stays the authority: this only keeps the page from asking for what it would refuse.
import { cloudPlanHoldsSend, type CloudPlanView } from "./cloudPlans";

/// `open`: Cloud may be chosen. `signIn`: a pick signs in first. `plan`: a pick opens the plans.
export type CloudGate = "open" | "signIn" | "plan";

export function cloudGate(signedIn: boolean | undefined, plan: CloudPlanView): CloudGate {
  if (signedIn !== true) return "signIn";
  if (cloudPlanHoldsSend(plan)) return "plan";
  return "open";
}
