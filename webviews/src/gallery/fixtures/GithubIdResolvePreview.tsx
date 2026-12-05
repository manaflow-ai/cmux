// l10n-allow-file: public gallery sample prose, not shipped UI.
import { useState } from "react";
import { Markdown } from "../../agent-session/acpmux/conversation/Markdown";
import { setChipHost } from "../../agent-session/acpmux/chips/host";
import { resetIdResolutions } from "../../agent-session/acpmux/chips/githubIdStore";

export type GithubIdResolveLook = "before" | "after" | "both";

const FOLDER = "acme/workspace";
const CMUX = "manaflow-ai/cmux";
const RUN = "47442234064";
const REPLY = `Nightly run ${RUN} failed at the notarize step.`;

/// Which repositories the stand-in host says have the run: none answer before this change.
const FOUND: Record<GithubIdResolveLook, string[] | undefined> = {
  before: undefined,
  after: [CMUX],
  both: [FOLDER, CMUX],
};

/// The real reply renderer in a chat whose folder is another repository; the host stands in for
/// acpmux's `ids.resolve`.
export function GithubIdResolvePreview({ look }: { look: GithubIdResolveLook }) {
  useState(() => {
    resetIdResolutions();
    const found = FOUND[look];
    setChipHost(async (method, params) => {
      if (method !== "github.resolve" || !found) return undefined;
      const repos = params.repos as string[];
      return {
        candidates: found
          .filter((repo) => repos.includes(repo))
          .map((repo) => ({
            repo,
            url: `https://github.com/${repo}/actions/runs/${RUN}`,
            title: repo === CMUX ? "Nightly macOS build" : "Deploy workspace",
          })),
        unknown: [],
      };
    });
  });
  return <Markdown githubRepository={FOLDER}>{REPLY}</Markdown>;
}
