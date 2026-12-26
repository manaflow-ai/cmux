import { useParams, useRouterState, useSearch } from "@tanstack/react-router";
import { foldedInto, shownSection } from "../categories";
import { useDevBuild, useSettingsRouter } from "../context";
import type { SettingsSearch } from "../router";
import { resolveSettingsLink } from "../settingsLinks";
import { SectionView } from "./SectionView";
import { useReleaseFlag } from "../../../experiments/releaseFlags";

/**
 * A section route's component (and its pending component): where the link resolves
 * (settingsLinks.ts): the category the path, card, row, connection or focused key names. Its loader
 * has put the cards' host reads in the cache, so it draws complete. A DEV-only category
 * (Development) opens the default category outside DEV builds, however it was reached, and then the
 * focused key is dropped. A link that names a card, row or connection opens on it and highlights it;
 * a link that names nothing the page knows says so at the top of the page it opened.
 */
export function SectionRoute() {
  const router = useSettingsRouter();
  const { section } = useParams({ strict: false }) as { section?: string };
  const search = useSearch({ strict: false }) as SettingsSearch;
  const landingKey = useRouterState({
    router,
    select: (routerState) => {
      const state = routerState.location.state as { __TSR_key?: string } | undefined;
      return state?.__TSR_key ?? routerState.location.href;
    },
  });
  const devBuild = useDevBuild();
  // cmux Cloud's categories hide and show with its release flag (categories.ts categoryHidden).
  useReleaseFlag("cloudRelease");
  const link = resolveSettingsLink(section, search.focus);
  const shown = shownSection(link.section, devBuild);
  // A folded category (MCP Servers on Agents) keeps its focus, card and target: its page draws them.
  const same = shown === link.section || foldedInto(link.section) === shown;
  return (
    <SectionView
      key={shown}
      section={shown}
      focus={same ? link.focus : null}
      workspace={search.workspace ?? null}
      reveal={same ? link.card : null}
      target={same ? link.target : null}
      targetRequired={same && link.targetRequired}
      missing={link.missing}
      landingKey={landingKey}
    />
  );
}
