import { MenuItem, MenuRadioGroup, MenuRadioItem, MenuSeparator } from "../../../ui/Menu";
import { CLOUD_PLANS, isCloudSize, type CloudPlanId, type CloudPlanView } from "../cloudPlans";
import { LockIcon } from "../GitHubIcons";
import { useT } from "../i18n";
import { cloudPlanBadgeName, cloudSizeCompact, cloudSizeRows } from "./cloudOptionsModel";
import { saveTeamDefaultSize, useTeamDefaultSize } from "./defaultSize";
import type { CloudOptionsSectionProps } from "./types";

/// The machine size submenu: compact one-line CPU / memory rows, the default one tagged Default on its own row
/// (https://github.com/manaflow-ai/cmux/issues/76080: a separate Default row never said which size it was) and checked while the chat picked none.
/// Under them, Make … the default saves the picked size as the team's default for new Cloud chats (defaultSize.ts).
/// Sizes past the plan's largest carry a compact `[lock Tier]` pill and open that tier's upgrade checkout on click.
export function MachineSizeSection({
  value,
  onChange,
  disabled,
  plan,
  onUpgrade,
  team,
  teamName,
}: CloudOptionsSectionProps & {
  plan: CloudPlanView;
  onUpgrade(plan: CloudPlanId): void;
  /// The team the start runs in (its id; none: no team known), whose default the menu shows and saves.
  team?: string;
  /// That team's name when the person has more than one team: Make … the default names it.
  teamName?: string;
}) {
  const t = useT();
  const rows = cloudSizeRows(plan);
  const fallback = useTeamDefaultSize(team, plan).size;
  // The default as a row the plan allows; none when the plan locks it (no plan at all: every row is locked).
  const defaultSize = rows.some((row) => row.size === fallback && !row.locked) ? fallback : undefined;
  const picked =
    isCloudSize(value.size) && rows.some((row) => row.size === value.size && !row.locked) ? value.size : defaultSize;
  // The size Make … the default would save: a pick that is not the default already.
  const toSave = !disabled && picked !== defaultSize ? picked : undefined;
  return (
    <>
      <MenuRadioGroup
        value={picked ?? ""}
        onValueChange={(size) => {
          if (disabled) return;
          // The default's own row clears the pick: the chat starts with the default, whatever it is then.
          if (size === defaultSize) onChange({ size: undefined });
          else if (rows.some((row) => row.size === size && !row.locked)) onChange({ size });
        }}
      >
        {/* visible-only-ok: fixed 5-item cloud size ladder (sm..2xl) */}
        {rows.map((row) =>
          row.locked ? (
            <MenuItem
              key={row.size}
              disabled={disabled || !row.upgradePlan}
              data-value={`cloudOptions.size.${row.size}`}
              {...(row.upgradePlan
                ? {
                    onSelect: () => onUpgrade(row.upgradePlan!),
                    title: t("cloudStart.sizeLocked.upgrade", { plan: CLOUD_PLANS[row.upgradePlan].name }),
                  }
                : {})}
            >
              <span className="acpmux-cloud-size-row" data-cloud-size={row.size} data-locked="">
                <span className="acpmux-menu-label">{cloudSizeCompact(row.size)}</span>
                {row.upgradePlan ? (
                  <span className="acpmux-cloud-size-badge" data-plan-lock={row.upgradePlan}>
                    <LockIcon />
                    <span>{cloudPlanBadgeName(row.upgradePlan)}</span>
                  </span>
                ) : (
                  // Fallback when no self-serve plan includes this size: a bare lock, nothing to buy.
                  <span className="acpmux-cloud-size-badge" data-plan-lock="">
                    <LockIcon />
                  </span>
                )}
              </span>
            </MenuItem>
          ) : (
            <MenuRadioItem key={row.size} value={row.size} disabled={disabled}>
              <span className="acpmux-cloud-size-row" data-cloud-size={row.size}>
                <span className="acpmux-menu-label">{cloudSizeCompact(row.size)}</span>
                {row.size === defaultSize && (
                  <span
                    className="acpmux-cloud-size-default rounded border-[length:var(--cmux-hairline,0.5px)] border-edge px-1 text-caption text-dim"
                    data-cloud-size-default=""
                  >
                    {t("cloudOptions.sizeDefault")}
                  </span>
                )}
              </span>
            </MenuRadioItem>
          ),
        )}
      </MenuRadioGroup>
      {toSave && (
        <>
          <MenuSeparator />
          <MenuItem
            data-value="cloudOptions.sizeMakeDefault"
            onSelect={() => {
              saveTeamDefaultSize(team, toSave);
              // The pick is the default now: the chat follows the default from here.
              onChange({ size: undefined });
            }}
          >
            <span className="acpmux-menu-label">
              {teamName
                ? t("cloudOptions.sizeMakeTeamDefault", { size: cloudSizeCompact(toSave), team: teamName })
                : t("cloudOptions.sizeMakeDefault", { size: cloudSizeCompact(toSave) })}
            </span>
          </MenuItem>
        </>
      )}
    </>
  );
}
