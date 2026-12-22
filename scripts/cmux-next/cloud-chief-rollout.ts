// A staged host stays on its image. Require the updater's decision for this exact
// channel and the running image version, even when the published share is zero.
export function verifiedRolloutHold(
  channel: { commit: string; rollout?: { pct: number; rings?: { internal?: { pct: number } } } },
  ring: string, imageVersion: string, version: string, status: any,
): boolean {
  const { commit, rollout } = channel;
  const pct = ring === "internal" ? rollout?.rings?.internal?.pct ?? rollout?.pct : rollout?.pct;
  if (pct == null || !Number.isInteger(pct) || pct < 0 || pct >= 100) return false;
  const state = status?.state;
  if (status?.off || status?.pending || state?.look?.outcome !== "held" || state.look.reason !== "rollout") return false;
  if (state.first_ready?.channel_commit !== commit || state.first_ready.outcome !== "on_image") return false;
  const match = /^staged rollout at (\d+)%: this host's bucket for ([0-9a-f]{40}) is (\d+)$/.exec(state.last ?? "");
  if (!match || match[2] !== commit || Number(match[1]) !== pct || Number(match[3]) < pct || Number(match[3]) >= 100) return false;
  const image = /\+([0-9a-f]{7,40})$/.exec(imageVersion)?.[1];
  const running = /\(([0-9a-f]{7,40})\b/.exec(version)?.[1];
  return !!image && !!running && (image.startsWith(running) || running.startsWith(image));
}
