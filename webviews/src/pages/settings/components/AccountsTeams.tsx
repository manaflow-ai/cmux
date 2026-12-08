// Settings > Accounts, Teams: invitations addressed to you (Join Team, Decline), then your teams as
// one list where the checked row is the active team, each with your role and Details (members with
// their pictures, your role, member count and plan, pending invitations for admins, Rename and
// Delete). No New Team: people cannot make teams for now (the host keeps `team.new`). Like the rest
// of Accounts, the host sends every text and decides what each person may do (members get no Rename
// or Delete); the page draws it and forwards `team.*` gestures. A typed name lives in the form's
// own state until it is submitted.
import { useId, useState, type KeyboardEvent } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { useStore } from "../context";
import { Icon } from "../icons";
import type {
  AccountsButton,
  AccountsReceivedInvitations,
  AccountsTeamDetails,
  AccountsTeamForm,
  AccountsTeamList,
  AccountsTeamRow,
  AccountsTeams,
} from "../ops";

/**
 * Your teams as one list: the active team is the checked row (a radio group; picking another runs
 * `selectTeam`, as the old Active Team menu did), each with your role and Details. A host without
 * the roles list (`teamList` null) still lists the teams to pick from.
 */
export function TeamsGroup({ list, teams }: { list: AccountsTeamList | null; teams: AccountsTeams | null }) {
  const store = useStore();
  const titleId = useId();
  const helpId = useId();
  const name = useId();
  const rows: TeamListRow[] = list
    ? list.rows
    : (teams?.options ?? []).map((team) => ({
        id: team.id,
        name: team.name,
        role: null,
        roleKind: "unknown",
        detail: null,
      }));
  const activeID = teams?.options.find((team) => team.active)?.id ?? list?.rows.find((row) => row.active)?.id ?? null;
  // A managed device pins the team, a switch being saved holds it, and one team is nothing to pick.
  const pickDisabled = !teams || teams.disabled || rows.length < 2;
  const title = list?.title ?? teams?.title ?? "";
  return (
    <section className="group" data-accounts-team-list="" data-accounts-teams={teams ? "" : undefined}>
      <h3 className="group-title" id={titleId}>
        {title}
      </h3>
      {teams && (
        <p className="row-help accounts-team-help" id={helpId}>
          {teams.note ?? teams.help}
        </p>
      )}
      {teams?.error && (
        <div className="row-error" role="alert">
          {teams.error}
        </div>
      )}
      {list?.notice && (
        <output className="row-help block" data-team-notice={list.notice.kind}>
          {list.notice.text}
        </output>
      )}
      {list?.received && <ReceivedGroup received={list.received} />}
      <div className="rows" role="radiogroup" aria-labelledby={titleId} aria-describedby={teams ? helpId : undefined}>
        {rows.map((row) => (
          <TeamRow
            key={row.id}
            row={row}
            name={name}
            active={row.id === activeID}
            pickDisabled={pickDisabled}
            onPick={() => void store.runAccounts({ action: "selectTeam", team: row.id })}
          />
        ))}
        {list?.empty && (
          <div className="row" data-team-empty="">
            <div className="row-help">{list.empty}</div>
          </div>
        )}
      </div>
    </section>
  );
}

/** A team row as the list draws it: the roles list's row, or a bare team from the active-team menu. */
type TeamListRow = Pick<AccountsTeamRow, "id" | "name" | "detail"> &
  Partial<Pick<AccountsTeamRow, "open" | "toggle">> & { role: string | null; roleKind: AccountsTeamRow["roleKind"] };

// Invitations to You: each team that invited one of your verified emails, with Join Team and
// Decline. The host sends the texts; the invitation's id goes as `team`.
function ReceivedGroup({ received }: { received: AccountsReceivedInvitations }) {
  const store = useStore();
  return (
    <div className="accounts-team-list" data-team-received="">
      <div className="row-title">{received.title}</div>
      {received.error && (
        <div className="row-error" role="alert">
          {received.error}
        </div>
      )}
      <div className="rows">
        {received.rows.map((invitation) => (
          <div className="row accounts-row" key={invitation.id} data-team-received-invitation={invitation.id}>
            <div className="row-main">
              <div className="row-label">
                <div className="row-title accounts-team-title">{invitation.team}</div>
                <div className="row-help">{invitation.detail}</div>
                {invitation.expires && <div className="row-help">{invitation.expires}</div>}
              </div>
              <div className="row-control accounts-buttons">
                <TeamButton
                  button={invitation.accept}
                  onRun={() => void store.runAccounts({ action: invitation.accept.id, team: invitation.id })}
                />
                <TeamButton
                  button={invitation.decline}
                  onRun={() => void store.runAccounts({ action: invitation.decline.id, team: invitation.id })}
                />
              </div>
            </div>
          </div>
        ))}
      </div>
    </div>
  );
}

function TeamButton({ button, onRun }: { button: AccountsButton; onRun: () => void }) {
  return (
    <Button
      danger={button.destructive}
      type="button"
      className={button.destructive ? "button danger" : "button"}
      disabled={button.disabled}
      title={button.help ?? undefined}
      data-team-button={button.id}
      onClick={onRun}
    >
      {button.title}
    </Button>
  );
}

function TeamRow({
  row,
  name,
  active,
  pickDisabled,
  onPick,
}: {
  row: TeamListRow;
  name: string;
  active: boolean;
  pickDisabled: boolean;
  onPick: () => void;
}) {
  const store = useStore();
  const nameId = useId();
  return (
    <div
      className="row accounts-row accounts-team-row"
      data-team={row.id}
      data-team-active={active || undefined}
      data-team-open={row.open || undefined}
    >
      <div className="row-main">
        <label className="accounts-team-pick">
          <input
            type="radio"
            className="visually-hidden accounts-team-radio"
            name={name}
            value={row.id}
            checked={active}
            disabled={pickDisabled}
            aria-labelledby={nameId}
            data-team-pick={row.id}
            onChange={onPick}
          />
          <span className="accounts-team-check" aria-hidden="true">
            {active && <Icon name="checkmark" />}
          </span>
          <span className="row-label">
            <span className="row-title accounts-team-title" id={nameId}>
              {row.name}
            </span>
            {/* An unknown role says nothing useful; the row shows only what the API reported. */}
            {row.role && row.roleKind !== "unknown" && (
              <span className="row-help" data-team-role={row.roleKind}>
                {row.role}
              </span>
            )}
          </span>
        </label>
        {row.toggle && (
          <div className="row-control">
            <Button
              type="button"
              className="button"
              aria-expanded={row.open}
              data-team-button={row.toggle.id}
              disabled={row.toggle.disabled}
              onClick={() => void store.runAccounts({ action: "team.details", team: row.id })}
            >
              {row.toggle.title}
            </Button>
          </div>
        )}
      </div>
      {row.detail && <TeamDetails team={row.id} detail={row.detail} />}
    </div>
  );
}

function TeamDetails({ team, detail }: { team: string; detail: AccountsTeamDetails }) {
  const store = useStore();
  const run = (action: string) => void store.runAccounts({ action, team });
  return (
    <div className="accounts-body accounts-team-body" data-team-detail={team}>
      {detail.loading && <div className="row-help">{detail.loading}</div>}
      {detail.error && <div className="row-error">{detail.error}</div>}
      {detail.facts.length > 0 && (
        <dl className="accounts-facts">
          {detail.facts.map((fact) => (
            <div key={fact.label} className="accounts-fact">
              <dt className="row-help">{fact.label}</dt>
              <dd>{fact.value}</dd>
            </div>
          ))}
        </dl>
      )}
      {detail.members.length > 0 && (
        <div className="accounts-team-list" data-team-members="">
          <div className="row-title">{detail.membersTitle}</div>
          <ul className="accounts-team-members">
            {detail.members.map((member) => (
              <li className="accounts-team-member" key={member.id} data-team-member={member.id}>
                <MemberAvatar avatar={member.avatar ?? null} initials={member.initials ?? null} />
                <span className="accounts-team-member-who">
                  <span className="accounts-team-member-name">
                    {member.name}
                    {member.you && <span className="accounts-badge">{member.you}</span>}
                  </span>
                  {member.detail && <span className="row-help">{member.detail}</span>}
                </span>
                <span className="row-help accounts-team-role">{member.role}</span>
              </li>
            ))}
          </ul>
        </div>
      )}
      {detail.invitationsTitle && (
        <div className="accounts-team-list" data-team-invitations="">
          <div className="row-title">{detail.invitationsTitle}</div>
          {detail.noInvitations && <div className="row-help">{detail.noInvitations}</div>}
          {detail.invitations?.map((invitation) => (
            <div className="accounts-linked" key={invitation.id} data-team-invitation={invitation.id}>
              <span>{invitation.email}</span>
              <span className="row-help">{invitation.role}</span>
              {invitation.expires && <span className="row-help">{invitation.expires}</span>}
            </div>
          ))}
        </div>
      )}
      {detail.buttons.length > 0 && (
        <div className="accounts-buttons">
          {detail.buttons.map((button) => (
            <TeamButton key={button.id} button={button} onRun={() => run(button.id)} />
          ))}
        </div>
      )}
      {detail.readOnly && (
        <div className="row-help" data-team-read-only="">
          {detail.readOnly}
        </div>
      )}
      {detail.rename && <TeamNameForm form={detail.rename} team={team} />}
      {detail.confirm && (
        <div className="accounts-form" data-team-confirm={team} role="alertdialog" aria-label={detail.confirm.confirm}>
          <span>{detail.confirm.text}</span>
          {detail.confirm.error && (
            <div className="row-error" role="alert">
              {detail.confirm.error}
            </div>
          )}
          <div className="accounts-buttons">
            <Button
              danger
              type="button"
              className="button danger"
              disabled={detail.confirm.busy}
              data-team-button="team.confirmDelete"
              onClick={() => run("team.confirmDelete")}
            >
              {detail.confirm.confirm}
            </Button>
            <Button
              type="button"
              className="button"
              disabled={detail.confirm.busy}
              data-team-button="team.cancel"
              onClick={() => run("team.cancel")}
            >
              {detail.confirm.cancel}
            </Button>
          </div>
        </div>
      )}
    </div>
  );
}

/** A member's picture (an inline `data:` URL, the only kind the page's CSP allows), else their initials. */
function MemberAvatar({ avatar, initials }: { avatar: string | null; initials: string | null }) {
  const [failed, setFailed] = useState<string | null>(null);
  const shown = avatar?.startsWith("data:image/") && avatar !== failed ? avatar : null;
  return (
    <span className="accounts-team-avatar" data-member-avatar={shown ? "photo" : "initials"} aria-hidden="true">
      {shown ? <img src={shown} alt="" draggable={false} onError={() => setFailed(shown)} /> : (initials ?? "")}
    </span>
  );
}

// Rename Team (the team's id): the name starts at the host's value, Return
// submits, Escape cancels. Submit stays off while the name is blank or a save runs; the host
// checks the length again and its refusal shows under the field.
function TeamNameForm({ form, team }: { form: AccountsTeamForm; team: string }) {
  const store = useStore();
  const [name, setName] = useState(form.value);
  const blank = name.trim() === "";
  const submit = () => {
    if (blank || form.busy) return;
    void store.runAccounts({ action: "team.saveName", team, name });
  };
  const cancel = () => void store.runAccounts({ action: "team.cancel" });
  const keyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.key === "Enter") {
      event.preventDefault();
      submit();
    } else if (event.key === "Escape") {
      event.preventDefault();
      cancel();
    }
  };
  return (
    <div className="accounts-form" data-team-form={form.kind}>
      <div className="row-label">
        <div className="row-title">{form.title}</div>
        <div className="row-help">{form.help}</div>
      </div>
      <Input
        className="field"
        type="text"
        aria-label={form.title}
        autoComplete="off"
        spellCheck={false}
        maxLength={form.maxLength}
        placeholder={form.placeholder}
        value={name}
        onChange={(event) => setName(event.target.value)}
        onKeyDown={keyDown}
      />
      {form.error && (
        <div className="row-error" role="alert">
          {form.error}
        </div>
      )}
      <div className="accounts-buttons">
        <Button
          type="button"
          className="button"
          disabled={blank || form.busy}
          data-team-button="team.submit"
          onClick={submit}
        >
          {form.submit}
        </Button>
        <Button type="button" className="button" disabled={form.busy} data-team-button="team.cancel" onClick={cancel}>
          {form.cancel}
        </Button>
      </div>
    </div>
  );
}
