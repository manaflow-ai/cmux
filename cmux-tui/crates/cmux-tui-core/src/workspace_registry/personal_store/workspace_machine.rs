//! The Cloud machine that owns one workspace (`personal-workspace-machine-v1`): the home
//! session's record of which cmux Cloud machine a Cmd-N workspace booted, from which
//! environment, and where that machine is in its life.
//!
//! The life is a typestate: [`WorkspaceMachine`] carries its state in its type, and each
//! transition consumes the value and returns the next state's type, so an illegal transition
//! does not compile.
//!
//! ```text
//! (no record | deleted) --claim--> starting --running(session)--> running --pause--> paused
//!                                     ^                                                 |
//!                                     +--------------------- resume --------------------+
//! starting | running | paused --delete--> deleted (no transitions)
//! ```
//!
//! A stored row is read back into [`StoredWorkspaceMachine`], and [`apply`] runs one wire step
//! on it, or refuses with a "bad request:" error that names the illegal transition. The delete
//! step removes the row; it answers the record with state `deleted`.

use std::marker::PhantomData;

use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde::Serialize;
use serde_json::json;

use super::{commit_personal, subject, validate_personal_workspace_key};
use crate::workspace_registry::WorkspaceRegistry;

/// Longest machine, environment or session id, in bytes.
const MAX_ID_BYTES: usize = 128;

/// The machine is booting (claimed, or resumed from a pause).
#[derive(Debug)]
pub struct Starting;
/// The machine runs and its daemon session is known.
#[derive(Debug)]
pub struct Running;
/// The machine is paused; its session is kept for the resume.
#[derive(Debug)]
pub struct Paused;
/// The machine is gone. A deleted machine has no transitions.
#[derive(Debug)]
pub struct Deleted;

/// The states a machine can be deleted from.
pub trait Live: sealed::Sealed {}
impl Live for Starting {}
impl Live for Running {}
impl Live for Paused {}

mod sealed {
    pub trait Sealed {}
    impl Sealed for super::Starting {}
    impl Sealed for super::Running {}
    impl Sealed for super::Paused {}
}

/// The machine of one workspace, in state `S`.
#[derive(Debug)]
pub struct WorkspaceMachine<S> {
    workspace_key: String,
    machine: String,
    environment: String,
    session_id: Option<String>,
    state: PhantomData<S>,
}

impl<S> WorkspaceMachine<S> {
    fn into_state<T>(self) -> WorkspaceMachine<T> {
        WorkspaceMachine {
            workspace_key: self.workspace_key,
            machine: self.machine,
            environment: self.environment,
            session_id: self.session_id,
            state: PhantomData,
        }
    }

    fn record(&self, state: &'static str) -> PersonalWorkspaceMachine {
        PersonalWorkspaceMachine {
            workspace_key: self.workspace_key.clone(),
            machine: self.machine.clone(),
            environment: self.environment.clone(),
            state,
            session_id: self.session_id.clone(),
        }
    }
}

impl WorkspaceMachine<Starting> {
    /// A new machine of `workspace_key`, booting from `environment`.
    pub fn claim(workspace_key: String, machine: String, environment: String) -> Self {
        WorkspaceMachine {
            workspace_key,
            machine,
            environment,
            session_id: None,
            state: PhantomData,
        }
    }

    /// The machine booted and its daemon session is `session_id`.
    pub fn running(self, session_id: String) -> WorkspaceMachine<Running> {
        let mut next = self.into_state::<Running>();
        next.session_id = Some(session_id);
        next
    }
}

impl WorkspaceMachine<Running> {
    pub fn pause(self) -> WorkspaceMachine<Paused> {
        self.into_state()
    }
}

impl WorkspaceMachine<Paused> {
    /// Boot the paused machine again. Its session is kept.
    pub fn resume(self) -> WorkspaceMachine<Starting> {
        self.into_state()
    }
}

impl<S: Live> WorkspaceMachine<S> {
    pub fn delete(self) -> WorkspaceMachine<Deleted> {
        self.into_state()
    }
}

/// A machine read back from its row, in whichever state the row names.
#[derive(Debug)]
pub enum StoredWorkspaceMachine {
    Starting(WorkspaceMachine<Starting>),
    Running(WorkspaceMachine<Running>),
    Paused(WorkspaceMachine<Paused>),
    Deleted(WorkspaceMachine<Deleted>),
}

impl StoredWorkspaceMachine {
    pub fn state(&self) -> &'static str {
        match self {
            Self::Starting(_) => "starting",
            Self::Running(_) => "running",
            Self::Paused(_) => "paused",
            Self::Deleted(_) => "deleted",
        }
    }

    pub fn record(&self) -> PersonalWorkspaceMachine {
        let state = self.state();
        match self {
            Self::Starting(machine) => machine.record(state),
            Self::Running(machine) => machine.record(state),
            Self::Paused(machine) => machine.record(state),
            Self::Deleted(machine) => machine.record(state),
        }
    }

    fn from_row(row: PersonalWorkspaceMachine) -> anyhow::Result<Self> {
        let PersonalWorkspaceMachine { workspace_key, machine, environment, state, session_id } =
            row;
        let running_without_session = state == "running" && session_id.is_none();
        anyhow::ensure!(
            !running_without_session,
            "workspace machine of {workspace_key} is running without a session"
        );
        let stored = WorkspaceMachine::<Starting> {
            workspace_key,
            machine,
            environment,
            session_id,
            state: PhantomData,
        };
        Ok(match state {
            "starting" => Self::Starting(stored),
            "running" => Self::Running(stored.into_state()),
            "paused" => Self::Paused(stored.into_state()),
            _ => Self::Deleted(stored.into_state()),
        })
    }
}

/// One wire step of `set-workspace-machine`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WorkspaceMachineStep {
    Claim { machine: String, environment: String },
    Running { session_id: String },
    Pause,
    Resume,
    Delete,
}

impl WorkspaceMachineStep {
    /// The step from its wire fields. `claim` needs `machine` and `environment`; `running`
    /// needs `session_id`. Every id given is checked, even when the step ignores it.
    pub fn from_wire(
        step: &str,
        machine: Option<String>,
        environment: Option<String>,
        session_id: Option<String>,
    ) -> anyhow::Result<Self> {
        for (field, value) in
            [("machine", &machine), ("environment", &environment), ("session_id", &session_id)]
        {
            if let Some(value) = value {
                validate_id(field, value)?;
            }
        }
        match step {
            "claim" => match (machine, environment) {
                (Some(machine), Some(environment)) => Ok(Self::Claim { machine, environment }),
                _ => anyhow::bail!("bad request: step claim needs machine and environment"),
            },
            "running" => match session_id {
                Some(session_id) => Ok(Self::Running { session_id }),
                None => anyhow::bail!("bad request: step running needs session_id"),
            },
            "pause" => Ok(Self::Pause),
            "resume" => Ok(Self::Resume),
            "delete" => Ok(Self::Delete),
            other => anyhow::bail!(
                "bad request: unknown step {other:?}; expected claim, running, pause, resume or delete"
            ),
        }
    }

    pub fn name(&self) -> &'static str {
        match self {
            Self::Claim { .. } => "claim",
            Self::Running { .. } => "running",
            Self::Pause => "pause",
            Self::Resume => "resume",
            Self::Delete => "delete",
        }
    }
}

/// A machine, session or environment id: 1-128 bytes without control characters.
fn validate_id(field: &str, value: &str) -> anyhow::Result<()> {
    anyhow::ensure!(
        !value.is_empty() && value.len() <= MAX_ID_BYTES && !value.chars().any(char::is_control),
        "bad request: {field} must be 1-{MAX_ID_BYTES} bytes without control characters"
    );
    Ok(())
}

/// Applies `step` to the stored machine of `workspace_key` (`None`: no row). Returns the new
/// machine, or a "bad request:" refusal that names the illegal transition.
pub fn apply(
    workspace_key: &str,
    current: Option<StoredWorkspaceMachine>,
    step: WorkspaceMachineStep,
) -> anyhow::Result<StoredWorkspaceMachine> {
    use StoredWorkspaceMachine as Stored;
    let from = current.as_ref().map_or("none", Stored::state);
    let step_name = step.name();
    let illegal = || {
        anyhow::anyhow!(
            "bad request: workspace machine of {workspace_key} cannot take step {step_name} from state {from}"
        )
    };
    match (current, step) {
        (None | Some(Stored::Deleted(_)), WorkspaceMachineStep::Claim { machine, environment }) => {
            Ok(Stored::Starting(WorkspaceMachine::claim(
                workspace_key.to_string(),
                machine,
                environment,
            )))
        }
        (Some(Stored::Starting(machine)), WorkspaceMachineStep::Running { session_id }) => {
            Ok(Stored::Running(machine.running(session_id)))
        }
        (Some(Stored::Running(machine)), WorkspaceMachineStep::Pause) => {
            Ok(Stored::Paused(machine.pause()))
        }
        (Some(Stored::Paused(machine)), WorkspaceMachineStep::Resume) => {
            Ok(Stored::Starting(machine.resume()))
        }
        (Some(Stored::Starting(machine)), WorkspaceMachineStep::Delete) => {
            Ok(Stored::Deleted(machine.delete()))
        }
        (Some(Stored::Running(machine)), WorkspaceMachineStep::Delete) => {
            Ok(Stored::Deleted(machine.delete()))
        }
        (Some(Stored::Paused(machine)), WorkspaceMachineStep::Delete) => {
            Ok(Stored::Deleted(machine.delete()))
        }
        _ => Err(illegal()),
    }
}

/// One workspace's machine on the wire and in `list-personal`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PersonalWorkspaceMachine {
    pub workspace_key: String,
    pub machine: String,
    pub environment: String,
    /// `starting`, `running`, `paused` or `deleted`.
    pub state: &'static str,
    /// The machine's daemon session once it ran; null before.
    pub session_id: Option<String>,
}

pub(crate) const CREATE_TABLE: &str = "CREATE TABLE IF NOT EXISTS personal_workspace_machines (
   workspace_key TEXT PRIMARY KEY NOT NULL,
   machine TEXT NOT NULL,
   environment TEXT NOT NULL,
   state TEXT NOT NULL CHECK(state IN ('starting','running','paused','deleted')),
   session_id TEXT
 );";

fn stored_state(state: &str) -> &'static str {
    match state {
        "starting" => "starting",
        "running" => "running",
        "paused" => "paused",
        _ => "deleted",
    }
}

const SELECT_COLUMNS: &str = "SELECT workspace_key, machine, environment, state, session_id FROM personal_workspace_machines";

fn row_record(row: &rusqlite::Row<'_>) -> rusqlite::Result<PersonalWorkspaceMachine> {
    Ok(PersonalWorkspaceMachine {
        workspace_key: row.get(0)?,
        machine: row.get(1)?,
        environment: row.get(2)?,
        state: stored_state(&row.get::<_, String>(3)?),
        session_id: row.get(4)?,
    })
}

/// Every workspace's machine, by workspace key.
pub(crate) fn read_workspace_machines(
    connection: &Connection,
) -> anyhow::Result<Vec<PersonalWorkspaceMachine>> {
    let mut statement =
        connection.prepare(&format!("{SELECT_COLUMNS} ORDER BY workspace_key ASC"))?;
    let rows = statement.query_map([], row_record)?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}

fn read_one(
    transaction: &Transaction<'_>,
    workspace_key: &str,
) -> anyhow::Result<Option<StoredWorkspaceMachine>> {
    transaction
        .query_row(
            &format!("{SELECT_COLUMNS} WHERE workspace_key = ?1"),
            [workspace_key],
            row_record,
        )
        .optional()?
        .map(StoredWorkspaceMachine::from_row)
        .transpose()
}

impl WorkspaceRegistry {
    /// Runs one life step of the machine that owns `workspace_key`. Returns the machine after the
    /// step (state `deleted` once the delete step removed the row) and whether anything changed;
    /// a legal step always changes the record.
    pub fn set_workspace_machine(
        &mut self,
        workspace_key: &str,
        step: WorkspaceMachineStep,
    ) -> anyhow::Result<(PersonalWorkspaceMachine, bool)> {
        validate_personal_workspace_key(workspace_key)?;
        let db = self.connection.get();
        let tx = db.unchecked_transaction()?;
        let current = read_one(&tx, workspace_key)?;
        let step_name = step.name();
        let next = apply(workspace_key, current, step)?;
        let record = next.record();
        match next {
            StoredWorkspaceMachine::Deleted(_) => tx.execute(
                "DELETE FROM personal_workspace_machines WHERE workspace_key = ?1",
                [workspace_key],
            )?,
            _ => tx.execute(
                "INSERT INTO personal_workspace_machines(workspace_key, machine, environment, state, session_id)
                 VALUES(?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(workspace_key) DO UPDATE SET machine = excluded.machine,
                   environment = excluded.environment, state = excluded.state,
                   session_id = excluded.session_id",
                params![
                    record.workspace_key,
                    record.machine,
                    record.environment,
                    record.state,
                    record.session_id
                ],
            )?,
        };
        commit_personal(
            &tx,
            "personal.workspace_machine.updated",
            vec![subject("workspace_machine", workspace_key)],
            &json!({"step": step_name, "workspace_machine": record}),
        )?;
        tx.commit()?;
        Ok((record, true))
    }
}
