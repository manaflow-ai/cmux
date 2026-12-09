/**
 * A Chief brain's Durable Object name: its agent and conversation. Its own module so a caller that only names the
 * object (mux wake delivery, the fault route, the automation workflow) does not import brain-do.ts and the Chief
 * code behind it.
 */
export const brainName = (agent: string, conversation: string) => `${agent}/${conversation}`
