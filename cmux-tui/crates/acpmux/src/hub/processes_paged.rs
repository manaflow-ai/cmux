//! Ordered, state-filtered, lightweight (`summary`) paginated listing for `_acpmux/process/list`.
//! Keeps `hub/processes.rs` under its line budget while streaming finished background commands
//! newest-first in O(limit) time with zero per-file `stat()` syscalls.
use super::{PROCESS_PAGE_BUDGET, Process, ProcessState, ProcessTable, output_len, process_stub};
use crate::hub::Hub;
use crate::hub::session::Session;
use crate::rpc::RpcError;
use serde_json::{Value, json};

/// Page traversal order for `_acpmux/process/list`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) enum ProcessListOrder {
    #[default]
    Oldest,
    Newest,
}

/// Optional state filter for paged `_acpmux/process/list`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) enum ProcessListState {
    #[default]
    All,
    Running,
    Finished,
}

impl ProcessTable {
    /// A narrow window from the process table in either append order (`Oldest`) or reverse order
    /// (`Newest`), optionally filtered by running vs finished state. `Newest` walks backward from
    /// the cursor in O(limit) time regardless of total history size.
    pub(super) fn page_snapshot_filtered(
        &self,
        limit: usize,
        cursor: Option<&str>,
        order: ProcessListOrder,
        state: ProcessListState,
    ) -> Result<(Vec<Process>, bool, usize), RpcError> {
        let matches = |p: &Process| match state {
            ProcessListState::All => true,
            ProcessListState::Running => p.state == ProcessState::Running,
            ProcessListState::Finished => p.state != ProcessState::Running,
        };
        let total_finished = self.dropped.count
            + self.processes.iter().filter(|p| p.state != ProcessState::Running).count();
        match order {
            ProcessListOrder::Oldest => {
                let start = match cursor {
                    Some(id) => self
                        .by_id
                        .get(id)
                        .copied()
                        .ok_or_else(|| {
                            RpcError::invalid_params("cursor is not a process ID in this session")
                        })?
                        .saturating_add(1),
                    None => 0,
                };
                let mut window = Vec::with_capacity(limit.min(self.processes.len()));
                let mut has_more = false;
                for process in self.processes.get(start..).unwrap_or_default() {
                    if !matches(process) {
                        continue;
                    }
                    if window.len() == limit {
                        has_more = true;
                        break;
                    }
                    window.push(process.clone());
                }
                Ok((window, has_more, total_finished))
            }
            ProcessListOrder::Newest => {
                let end = match cursor {
                    Some(id) => self.by_id.get(id).copied().ok_or_else(|| {
                        RpcError::invalid_params("cursor is not a process ID in this session")
                    })?,
                    None => self.processes.len(),
                };
                let mut window = Vec::with_capacity(limit.min(end));
                let mut has_more = false;
                for process in self.processes.get(..end).unwrap_or_default().iter().rev() {
                    if !matches(process) {
                        continue;
                    }
                    if window.len() == limit {
                        has_more = true;
                        break;
                    }
                    window.push(process.clone());
                }
                Ok((window, has_more, total_finished))
            }
        }
    }
}

pub(super) fn process_page_values_with_options(
    processes: Vec<Process>,
    has_more: bool,
    budget: usize,
    summary: bool,
    total_finished: Option<usize>,
    length: impl Fn(&str) -> u64,
) -> Result<Value, RpcError> {
    let mut rows = Vec::new();
    let (mut used, mut last_id, mut next) = (96_usize, None::<String>, has_more);
    for mut process in processes {
        let id = process.id.clone();
        let cursor_bytes = serde_json::to_string(&id)
            .map_err(|e| RpcError::internal(format!("cannot encode process cursor: {e}")))?
            .len();
        if summary {
            // Lightweight listing mode: skip per-file stat() syscalls and output file metadata.
            // Full output is loaded lazily via `_acpmux/process/tail` when a task is opened.
            process.output_file = None;
            process.output_bytes = None;
        } else {
            process.output_bytes = process.output_file.as_deref().map(&length);
        }
        let mut row = serde_json::to_value(process)
            .map_err(|e| RpcError::internal(format!("cannot encode process row: {e}")))?;
        if summary && let Some(obj) = row.as_object_mut() {
            obj.remove("outputBytes");
        }
        let mut bytes = row.to_string().len();
        if bytes.saturating_add(cursor_bytes).saturating_add(64) > budget {
            let full_bytes = bytes;
            row = process_stub(&row, full_bytes);
            bytes = row.to_string().len();
            if bytes.saturating_add(cursor_bytes).saturating_add(64) > budget {
                return Err(RpcError::too_large(full_bytes));
            }
        }
        if !rows.is_empty() && used.saturating_add(bytes).saturating_add(cursor_bytes) > budget {
            next = true;
            break;
        }
        used = used.saturating_add(bytes).saturating_add(1);
        last_id = Some(id);
        rows.push(row);
    }
    let next_cursor = if next { last_id } else { None };
    let mut reply = serde_json::Map::new();
    reply.insert("processes".into(), Value::Array(rows));
    reply.insert("nextCursor".into(), next_cursor.map(Value::String).unwrap_or(Value::Null));
    if let Some(total) = total_finished {
        reply.insert("hasMore".into(), Value::Bool(next));
        reply.insert("totalFinished".into(), json!(total));
    }
    Ok(Value::Object(reply))
}

impl Hub {
    /// Ordered, state-filtered, optionally lightweight (`summary`) paginated process listing.
    pub(crate) fn list_processes_page_filtered(
        &self,
        session: &Session,
        limit: usize,
        cursor: Option<&str>,
        order: ProcessListOrder,
        state: ProcessListState,
        summary: bool,
    ) -> Result<Value, RpcError> {
        self.bg_reconcile(session);
        let (window, has_more, total_finished) = self
            .whole_process_table(session)
            .page_snapshot_filtered(limit, cursor, order, state)?;
        process_page_values_with_options(
            window,
            has_more,
            PROCESS_PAGE_BUDGET,
            summary,
            Some(total_finished),
            output_len,
        )
    }
}
