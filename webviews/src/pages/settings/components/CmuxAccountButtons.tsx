// cmux's own account row buttons, one look for every surface that draws them (Settings > Account,
// Cloud > Environments' sign-in prompt).
import { Button } from "../../../ui/Button";
import { cx } from "../../../ui/cx";
import type { AccountsButton } from "../ops";
import { cmuxButtonLook } from "./cmuxAccountView";

/** cmux's row buttons, in the look `cmuxButtonLook` gives each; Cloud > Environments' prompt draws them too. */
export function CmuxAccountButtons({
  buttons,
  onRun,
  disabled,
}: {
  buttons: AccountsButton[];
  onRun: (id: string) => void;
  disabled?: (button: AccountsButton) => boolean;
}) {
  return buttons.map((button) => {
    const look = cmuxButtonLook(button);
    return (
      <Button
        variant={look.variant}
        danger={look.danger}
        type="button"
        key={button.id}
        className={cx(
          "button",
          look.variant === "solid" && "accounts-primary-btn",
          look.danger && "danger",
          look.link && "accounts-link-btn",
        )}
        disabled={button.disabled || disabled?.(button)}
        data-account-button={button.id}
        onClick={() => onRun(button.id)}
      >
        {button.title}
      </Button>
    );
  });
}
