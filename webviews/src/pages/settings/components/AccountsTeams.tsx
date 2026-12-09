// Settings > Accounts, Teams: invitations addressed to you (Join Team, Decline), one row per team
// with your role, the open team's details (members, pending invitations for admins, plan), and the
// create, rename and delete forms. Like the rest of
// Accounts, the host sends every text and decides what each person may do (members get no Rename
// or Delete); the page draws it and forwards `team.*` gestures. A typed name lives in the form's
// own state until it is submitted.
import { useEffect, useRef, useState, type KeyboardEvent } from "react";
import { Button } from "../../../ui/Button";
import { focusRoute } from "../../../ui/focusRoute";
import { Input } from "../../../ui/Input";
import { useStore } from "../context";
import type {
  AccountsButton,
  AccountsReceivedInvitations,
  AccountsTeamDetails,
  AccountsTeamForm,
  AccountsTeamList,
  AccountsTeamRow,
} from "../ops";

export function TeamsGroup({ list }: { list: AccountsTeamList }) {
  const store = useStore();
  return (
    <section className="group" data-accounts-team-list="">
      <div className="accounts-sec-head">
        <h3 className="group-title">{list.title}</h3>
        <Button
          type="button"
          variant="ghost"
          size="sm"
          className="accounts-sec-action"
          disabled={list.newTeam.disabled}
          title={list.newTeam.help ?? undefined}
          data-team-button={list.newTeam.id}
          onClick={() => void store.runAccounts({ action: "team.new" })}
        >
          {list.newTeam.title}
        </Button>
      </div>
      {list.notice && (
        <output className="row-help block" data-team-notice={list.notice.kind}>
          {list.notice.text}
        </output>
      )}
      {list.received && <ReceivedGroup received={list.received} />}
      <div className="rows">
        {list.create && (
          <div className="row accounts-row" data-team-create="">
            <div className="accounts-body accounts-team-body accounts-team-create">
              <TeamNameForm form={list.create} />
            </div>
          </div>
        )}
        {list.rows.map((row) => (
          <TeamRow key={row.id} row={row} />
        ))}
        {list.empty && (
          <div className="row" data-team-empty="">
            <div className="row-help">{list.empty}</div>
          </div>
        )}
      </div>
    </section>
  );
}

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

function TeamRow({ row }: { row: AccountsTeamRow }) {
  const store = useStore();
  return (
    <div className="row accounts-row" data-team={row.id} data-team-open={row.open || undefined}>
      <div className="row-main">
        <div className="row-label">
          <div className="row-title accounts-team-title">
            {row.name}
            {row.active && <span className="accounts-badge">{row.active}</span>}
          </div>
          <div className="row-help" data-team-role={row.roleKind}>
            {row.role}
          </div>
        </div>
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
      </div>
      {row.detail && <TeamDetails team={row.id} detail={row.detail} />}
    </div>
  );
}

function TeamDetails({ team, detail }: { team: string; detail: AccountsTeamDetails }) {
  const store = useStore();
  const confirmButtonRef = useRef<HTMLButtonElement | null>(null);
  const confirmOpen = Boolean(detail.confirm);
  useEffect(() => {
    if (confirmOpen) {
      focusRoute(confirmButtonRef.current, "person", "team delete confirmation opened", { preventScroll: true });
    }
  }, [confirmOpen]);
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
          {detail.members.map((member) => (
            <div className="accounts-linked" key={member.id} data-team-member={member.id}>
              <span>{member.name}</span>
              {member.you && <span className="accounts-badge">{member.you}</span>}
              {member.detail && <span className="row-help">{member.detail}</span>}
              <span className="row-help accounts-team-role">{member.role}</span>
            </div>
          ))}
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
        <div
          className="accounts-form"
          data-team-confirm={team}
          role="alertdialog"
          aria-label={detail.confirm.confirm}
          tabIndex={-1}
          onKeyDown={(event) => {
            if (event.defaultPrevented || event.repeat || event.nativeEvent.isComposing) return;
            if (event.key === "Escape") {
              event.preventDefault();
              if (!detail.confirm?.busy) run("team.cancel");
              return;
            }
            if (
              event.key === "Enter" &&
              !event.metaKey &&
              !event.ctrlKey &&
              !event.altKey &&
              !event.shiftKey &&
              !(event.target instanceof Element && event.target.closest("button, a[href]"))
            ) {
              event.preventDefault();
              if (!detail.confirm?.busy) run("team.confirmDelete");
            }
          }}
        >
          <span>{detail.confirm.text}</span>
          {detail.confirm.error && (
            <div className="row-error" role="alert">
              {detail.confirm.error}
            </div>
          )}
          <div className="accounts-buttons">
            <Button
              ref={confirmButtonRef}
              danger
              type="button"
              className="button danger"
              aria-keyshortcuts="Enter"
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

// New Team (no team) and Rename Team (the team's id): the name starts at the host's value, Return
// submits, Escape cancels. Submit stays off while the name is blank or a save runs; the host
// checks the length again and its refusal shows under the field.
function TeamNameForm({ form, team }: { form: AccountsTeamForm; team?: string }) {
  const store = useStore();
  const [name, setName] = useState(form.value);
  const blank = name.trim() === "";
  const submit = () => {
    if (blank || form.busy) return;
    void store.runAccounts(
      form.kind === "create" ? { action: "team.create", name } : { action: "team.saveName", team, name },
    );
  };
  const cancel = () => void store.runAccounts({ action: "team.cancel" });
  const keyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.nativeEvent.isComposing || event.keyCode === 229) return;
    if (event.key === "Enter" && !event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey) {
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
