// What a refused or failed start means, in words a person can act on. The codes are the control
// plane's (packages/protocol/src/ext/plan.ts) and its host's; any other keeps the server's message.

export type RefusalWords = {
  title: string;
  body: string;
  /** Where the person can do something about it. */
  to?: "plans" | "machines";
};

const LIMIT: RefusalWords = {
  title: "All machines of the plan are in use",
  body: "A machine that is asleep counts too. Delete one you do not need, then try again.",
  to: "machines",
};
const WORDS: Record<string, RefusalWords> = {
  cloud_plan_required: { title: "Cloud needs a plan", body: "This team has no plan with Cloud machines. Choose a plan, or pick another team.", to: "plans" },
  cloud_size_locked: { title: "This machine size is not in the plan", body: "Pick a smaller size, or choose a larger plan.", to: "plans" },
  cloud_machine_limit: LIMIT,
  cloud_saved_limit: LIMIT,
  cloud_hours_exhausted: { title: "The machine time of this period is used", body: "Choose a larger plan, or wait for the next period.", to: "plans" },
  cloud_spend_cap: { title: "The spending limit is reached", body: "An owner of the team can raise it." },
  cloud_member_budget: { title: "Your budget in this team is used", body: "An owner of the team can raise it." },
  cloud_plan_unavailable: { title: "The plan could not be checked", body: "Try again in a moment." },
  cloud_team_switching: { title: "You are not in this team now", body: "Pick another team." },
  cloud_start_failed: { title: "The machine did not start", body: "Send the message again." },
  cloud_model_login_needed: {
    title: "This agent is not signed in on the machine",
    body: "Open the chat's terminal and sign in to the agent there, then send the message again.",
  },
  cloud_inference_limit: { title: "The included model use is spent", body: "Try again later, or sign in to the agent with your own account in the chat's terminal." },
  cloud_disabled: { title: "Cloud is not available now", body: "Try again later." },
};

export const refusalWords = (code: string | undefined): RefusalWords | undefined => (code && Object.hasOwn(WORDS, code) ? WORDS[code] : undefined);

export const PLANS_URL = "https://cmux.com/pricing";

const MACHINE_WORDS: Record<string, string> = {
  creating: "starting",
  booting: "starting",
  resuming: "waking up",
  ready: "running",
  busy: "running",
  pausing: "going to sleep",
  paused: "asleep",
};
/** A machine's state as a person says it. */
export const machineWords = (state: string): string => MACHINE_WORDS[state] ?? state;
