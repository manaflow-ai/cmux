import type { ThreadInfo } from "@cloud-ts/protocol";
import { harnessName } from "./catalog.ts";

/** Thread search: every word must appear in the title, harness, model, repo or status. */
export function searchThreads(threads: ThreadInfo[], query: string): ThreadInfo[] {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  if (!words.length) return threads;
  return threads.filter((t) => {
    const hay = `${t.title} ${t.agent} ${harnessName(undefined, t.agent)} ${t.model ?? ""} ${t.repo ? `${t.repo.owner}/${t.repo.name}` : ""} ${t.status}`.toLowerCase();
    return words.every((w) => hay.includes(w));
  });
}
