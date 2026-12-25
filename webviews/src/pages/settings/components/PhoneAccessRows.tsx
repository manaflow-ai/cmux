// Settings > Mobile: "Allow Everything Your iPhone Needs", the one place on this Mac where the person
// gives, up front, the macOS grants the iPhone's folder browser, uploads and previews need, so the
// phone never waits on a prompt here. The rows are the app's permission checklist (host lists
// `phone_access`, CmuxNextAgentPermissions PermissionChecklist), every text localized by the host;
// Allow raises macOS's prompt on this Mac, Open System Settings opens Files & Folders.
import { Button } from "../../../ui/Button";
import { deepEqual, useSettingsSelector, useStore } from "../context";
import { ActionRow } from "./ActionRow";

export function PhoneAccessRows() {
  const store = useStore();
  const access = useSettingsSelector((s) => s.host?.phone_access, deepEqual);
  if (!access || access.rows.length === 0) return null;
  return (
    <>
      <h3 className="group-title">{access.title}</h3>
      <div className="rows" data-phone-access="">
        <div className="row">
          <div className="row-help block">{access.help}</div>
        </div>
        {access.rows.map((row) => (
          <div key={row.kind} data-phone-access-kind={row.kind} data-status={row.status}>
            <ActionRow title={row.title} help={row.detail}>
              <span className="computer-use-status-text" data-granted={row.status === "granted" ? "true" : "false"}>
                {row.status_text}
              </span>
              {row.action && row.action_title && (
                <Button
                  type="button"
                  className="button"
                  data-phone-access-grant={row.kind}
                  data-grant-action={row.action}
                  onClick={() => void store.grantPhoneAccess(row.kind)}
                >
                  {row.action_title}
                </Button>
              )}
            </ActionRow>
          </div>
        ))}
      </div>
    </>
  );
}
