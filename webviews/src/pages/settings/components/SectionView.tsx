import { categoryById, type CategoryCard } from "../categories";
import { text, t } from "../strings";
import { GroupList } from "./GroupList";
import { NotificationPreview } from "./NotificationPreview";
import { APPEARANCE_CATEGORIES } from "../appearanceUndo";
import { AppearanceBar } from "./AppearanceBar";
import { DENSITY_CARD_ROWS } from "../density";
import { SectionActions } from "./SectionActions";
import {
  ACCENT_KEY,
  APP_THEME_KEY,
  BACKDROP_ROWS,
  CHIEFS_ROWS,
  CLOUD_SECTION_ROWS,
  COMPUTER_USE_ROWS,
  FAVORITE_THEMES_KEY,
  HIGHLIGHT_COLOR_KEY,
  MACHINE_COLORS_KEY,
  ROTATE_FAVORITES_KEY,
  SPACE_ROWS,
  THEME_EDITS_KEY,
  THEME_FILE_KEY,
  THEME_KEY,
  useBackdropsShown,
  useSeveralSpaces,
  SELECTION_KEY,
  DOCTOR_NOTICE_KEY,
  APPEARANCE_MODE_KEY,
} from "../cardRows";
import { arrangeGroups } from "../rowLevels";
import { PHASE1_CARDS } from "../phase1Overhaul";
import { Card } from "./cardModules";
import { LinkMissing } from "./LinkLanding";
import { useLinkLanding } from "./linkLandingModel";
import { useReleaseFlag } from "../../../experiments/releaseFlags";
import { releasedCard } from "../releaseCards";

const STUDIO_DRAWN_ROWS: ReadonlySet<string> = new Set([
  THEME_KEY,
  APP_THEME_KEY,
  ACCENT_KEY,
  SELECTION_KEY,
  HIGHLIGHT_COLOR_KEY,
  ROTATE_FAVORITES_KEY,
  THEME_FILE_KEY,
  DOCTOR_NOTICE_KEY,
  APPEARANCE_MODE_KEY,
]);
const EMPTY_ROW_SET: ReadonlySet<string> = new Set();
const EMPTY_ACTIONS: readonly string[] = [];
const LINK_NAME_RE = /="([^"]+)"/;

function hasCard(lead: readonly CategoryCard[], trail: readonly CategoryCard[], card: CategoryCard): boolean {
  return lead.includes(card) || trail.includes(card);
}

function filterReleasedCards(
  cards: readonly CategoryCard[],
  flags: { cloudOn: boolean; pricingOn: boolean },
): readonly CategoryCard[] {
  let out: CategoryCard[] | undefined;
  for (let i = 0; i < cards.length; i += 1) {
    const card = cards[i]!;
    if (!releasedCard(card, flags)) {
      if (!out) out = cards.slice(0, i);
    } else if (out) {
      out.push(card);
    }
  }
  return out ?? cards;
}

/** One category: its title, the cards before its groups, the groups, the cards after, actions. */
export function SectionView({
  section,
  focus,
  workspace = null,
  reveal = null,
  target = null,
  targetRequired = false,
  missing = null,
  landingKey,
}: {
  section: string;
  focus: string | null;
  workspace?: string | null;
  /** The card the route opens the page on (`#/settings/machines`), else null. */
  reveal?: CategoryCard | null;
  /** The element the link lands on and highlights (settingsLinks.ts), else null. */
  target?: string | null;
  /** The target's absence is a miss (a connection the host does not draw). */
  targetRequired?: boolean;
  /** The part of the link nothing matched, named at the top of the page. */
  missing?: string | null;
  /** Per-navigation key so jumping to the same setting twice replays the spotlight. */
  landingKey?: string;
}) {
  const absent = useLinkLanding(target, targetRequired, targetRequired, landingKey);
  const unmatched = missing ?? (absent && target ? linkName(target) : null);
  const category = categoryById(section);
  const phase1Cards = PHASE1_CARDS[category.id];
  // Cards behind a release flag (pricing's Billing, cmux Cloud's cards) are left out while it is off.
  const cloudOn = useReleaseFlag("cloudRelease");
  const pricingOn = useReleaseFlag("pricingRelease");
  const releaseFlags = { cloudOn, pricingOn };
  const lead = filterReleasedCards(phase1Cards ? phase1Cards.lead : category.lead, releaseFlags);
  const trail = filterReleasedCards(phase1Cards ? phase1Cards.trail : category.trail, releaseFlags);
  const actions = phase1Cards ? phase1Cards.actions : category.actions;
  // The theme studio draws appearance.mode, appearance.theme, appearance.appTheme, appearance.accent,
  // appearance.selection, appearance.highlightColor, appearance.rotateFavoriteThemes,
  // appearance.themeFile and customize.doctorNotice itself; the schema's group for them would draw each a second time (a second
  // "App Theme" card).
  const drawn = lead.includes("themeStudio") ? STUDIO_DRAWN_ROWS : EMPTY_ROW_SET;
  // The background picker draws appearance.background and its Opacity while it shows.
  const picker = useBackdropsShown() && hasCard(lead, trail, "backdrops");
  // The Chiefs card draws its Engine row (home.chiefEngine).
  const chiefsCard = hasCard(lead, trail, "chiefs");
  // The density card draws appearance.density, the custom density keys and Text Size.
  const densityCard = hasCard(lead, trail, "density");
  // The Computer Use card draws every computerUse.* row (mode, denied apps, switches) itself.
  const computerUseCard = hasCard(lead, trail, "computerUse");
  // CloudSectionCards draws cloud.useMyGitHubLogin inside its GitHub card.
  const cloudSectionCard = hasCard(lead, trail, "cloudModels");
  // The Machines card draws appearance.machineColors: a color well on each machine's row.
  const machinesCard = hasCard(lead, trail, "machines");
  // With one space no row names spaces (Hide Spaces); a second space brings them back.
  const severalSpaces = useSeveralSpaces();
  // appearance.themeEdits is the pickers' "(custom)" themes and appearance.favoriteThemes their
  // stars, never rows of their own.
  const groups: typeof category.groups = [];
  for (let gi = 0; gi < category.groups.length; gi += 1) {
    const group = category.groups[gi]!;
    const sourceRows = group.rows;
    let filteredRows: typeof sourceRows | undefined;
    for (let ri = 0; ri < sourceRows.length; ri += 1) {
      const row = sourceRows[ri]!;
      const keep =
        row.key !== THEME_EDITS_KEY &&
        row.key !== FAVORITE_THEMES_KEY &&
        !drawn.has(row.key) &&
        !(picker && BACKDROP_ROWS.has(row.key)) &&
        !(chiefsCard && CHIEFS_ROWS.has(row.key)) &&
        !(machinesCard && row.key === MACHINE_COLORS_KEY) &&
        !(!severalSpaces && SPACE_ROWS.has(row.key)) &&
        !(computerUseCard && COMPUTER_USE_ROWS.has(row.key)) &&
        !(cloudSectionCard && CLOUD_SECTION_ROWS.has(row.key)) &&
        !(densityCard && DENSITY_CARD_ROWS.has(row.key));
      if (!keep) {
        if (!filteredRows) filteredRows = sourceRows.slice(0, ri);
      } else if (filteredRows) {
        filteredRows.push(row);
      }
    }
    const keptRows = filteredRows ?? sourceRows;
    if (keptRows.length > 0) {
      groups.push(filteredRows ? { ...group, rows: keptRows } : group);
    }
  }
  // Each row's level and the merged cards (rowLevels.ts).
  const cards = arrangeGroups(category.id, groups, focus);
  // Keyboard renders its Open Keyboard Shortcuts action inline as the first row of Shortcuts and Layout.
  const trailingActions = category.id === "keyboard" ? EMPTY_ACTIONS : actions;
  const pageTitle = text(category.title);
  const cloudHelp = category.id === "cloud" ? t("settingsWindow.cloud.workspaces.help") : undefined;
  return (
    <div className="section" data-section={category.id}>
      <h1 className="section-title">{pageTitle}</h1>
      {unmatched && <LinkMissing name={unmatched} />}
      {category.id === "notifications" && <NotificationPreview />}
      {lead.map((card) => (
        <CardSlot key={card} card={card} focus={focus} workspace={workspace} reveal={reveal === card} />
      ))}
      {cards.length > 0 && (
        <GroupList
          groups={cards}
          focus={focus}
          pageTitle={pageTitle}
          groupHelp={
            cloudHelp
              ? {
                  "settings.group.cloudWorkspaces": cloudHelp,
                  "cloud.cloud-workspaces": cloudHelp,
                }
              : undefined
          }
        />
      )}
      {trail.map((card) => (
        <CardSlot key={card} card={card} focus={focus} workspace={workspace} reveal={reveal === card} />
      ))}
      {trailingActions.map((id) => (
        <SectionActions key={id} section={id} />
      ))}
      {APPEARANCE_CATEGORIES.includes(category.id) && !phase1Cards?.hideAppearanceBar && (
        <AppearanceBar section={category.id} />
      )}
    </div>
  );
}

/** One card, loaded with its section (cardModules.tsx). */
function CardSlot(props: { card: CategoryCard; focus: string | null; workspace: string | null; reveal: boolean }) {
  // `display: contents`: no box of its own, so the page's layout is unchanged; a deep link finds the
  // card by it (settingsLinks.ts), whether or not the card marks itself.
  return (
    <div className="card-slot" data-card-slot={props.card}>
      <Card {...props} />
    </div>
  );
}

/** The name a target selector asked for (`[data-hub-connection="linear"]` is "linear"). */
function linkName(target: string): string {
  return LINK_NAME_RE.exec(target)?.[1] ?? target;
}
