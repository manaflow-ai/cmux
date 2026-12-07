//! The frontend-owned sinks of the mux's own log lines: diagnostics (faults
//! and refusals) and notes (routine records).

use std::sync::OnceLock;

use super::super::{DiagnosticReporter, MAX_PENDING_DIAGNOSTICS, Mux};

/// The sinks a frontend installed, each set once for the mux's lifetime.
#[derive(Default)]
pub(in crate::mux) struct DiagnosticSinks {
    diagnostics: OnceLock<DiagnosticReporter>,
    /// Routine records ([`Mux::report_internal_note`]); none: they go to `diagnostics`.
    notes: OnceLock<DiagnosticReporter>,
}

impl Mux {
    /// Sends a diagnostic to the frontend-owned sink without writing to a
    /// frontend terminal. The first messages are retained when startup races
    /// sink installation, so a later startup message cannot replace an
    /// earlier one (the agent roster restore reports before hook retries).
    pub(crate) fn report_internal_diagnostic(&self, message: impl Into<String>) {
        let message = message.into();
        if let Some(reporter) = self.diagnostic_sinks.diagnostics.get().cloned() {
            reporter(&message);
            return;
        }

        // Mux construction can start hosted-surface readers before the
        // frontend has a chance to install its reporter. Recheck under the
        // pending slot lock so a concurrent setter cannot leave this message
        // stranded between the initial lookup and the store.
        let mut pending = self.pending_diagnostics.lock().unwrap();
        if let Some(reporter) = self.diagnostic_sinks.diagnostics.get().cloned() {
            drop(pending);
            reporter(&message);
        } else if pending.len() < MAX_PENDING_DIAGNOSTICS {
            pending.push(message);
        }
    }

    /// Sends a routine record (work that went as it should, kept so a later
    /// failure can be traced: an accepted location step) to the frontend's
    /// note sink. With no note sink it goes to the diagnostic sink, so a
    /// frontend that installs only that one still gets every line.
    pub(crate) fn report_internal_note(&self, message: impl Into<String>) {
        let message = message.into();
        if let Some(reporter) = self.diagnostic_sinks.notes.get().cloned() {
            reporter(&message);
            return;
        }
        self.report_internal_diagnostic(message);
    }

    /// Installs the frontend-owned sink for routine records
    /// ([`Mux::report_internal_note`]): the first one stays, as with
    /// [`Mux::set_diagnostic_reporter`]. A frontend whose log has levels
    /// writes these below its warnings, so a line per accepted step does not
    /// read as a fault.
    pub fn set_note_reporter(&self, reporter: DiagnosticReporter) -> bool {
        self.diagnostic_sinks.notes.set(reporter).is_ok()
    }

    /// Installs the frontend-owned sink for diagnostics emitted by the mux.
    ///
    /// A mux has one owner for its lifetime, so accepting the first reporter
    /// avoids replacing a sink while a reconnect worker is reporting. A
    /// caller that tries to install a second sink receives `false` and must
    /// keep the original owner unchanged.
    pub fn set_diagnostic_reporter(&self, reporter: DiagnosticReporter) -> bool {
        let pending_reporter = reporter.clone();
        if self.diagnostic_sinks.diagnostics.set(reporter).is_err() {
            return false;
        }
        let pending = std::mem::take(&mut *self.pending_diagnostics.lock().unwrap());
        for message in pending {
            pending_reporter(&message);
        }
        true
    }
}
