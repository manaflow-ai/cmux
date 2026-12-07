//! `set-layout-sizes` (capability `layout-sizes-batch-v1`, R-DAEMON-STATE DESIGN 2.10.1): the divider values a key
//! resize or a drag's release ends with (a column trade's two widths, an Option or Command drag's widths and ratios)
//! applied as one change. Each value means what its single command means (`set-split-ratio`,
//! `set-viewport-pane-width`); a refused value refuses them all.

use std::fmt;

use serde_json::json;

use super::*;

/// The most values one batch takes.
pub const MAX_LAYOUT_SIZE_VALUES: usize = 64;

/// One value of a batch.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum LayoutSizeValue {
    /// `set-split-ratio {split, ratio}`.
    SplitRatio { split: SplitId, ratio: f32 },
    /// `set-viewport-pane-width {pane, width}`: the width of the column holding `pane`.
    PaneWidth { pane: PaneId, width: f32 },
}

/// Why a batch changed nothing.
#[derive(Debug)]
pub enum LayoutSizesError {
    /// No value, or more than [`MAX_LAYOUT_SIZE_VALUES`].
    BadCount { count: usize },
    /// The value at `index` is refused as `set-split-ratio` refuses it.
    Ratio { index: usize, error: LayoutRatioError },
    /// The value at `index` is refused as `set-viewport-pane-width` refuses it.
    Width { index: usize, error: ViewportWidthError },
    /// The value at `index` is on another screen than the first value.
    OtherScreen { index: usize },
    /// The ratio at `index` is not a number (in-process callers; JSON cannot carry one). An infinite ratio is not
    /// refused: it clamps, as `set-split-ratio` clamps it.
    NanRatio { index: usize },
    /// The screen's `layout_revision` moved past the request's
    /// `expected_layout_revision`.
    StaleLayoutRevision { expected: u64, current: u64 },
    /// The commit failed (the store refused it); nothing changed.
    NotPersisted { reason: String },
}

impl LayoutSizesError {
    pub const BAD_COUNT_CODE: &'static str = "invalid-argument";
    pub const OTHER_SCREEN_CODE: &'static str = "layout-sizes-other-screen";
    pub const NAN_RATIO_CODE: &'static str = "invalid-argument";
    pub const NOT_PERSISTED_CODE: &'static str = "layout-sizes-not-persisted";

    /// The single command's error code for a refused value, else the batch's own.
    pub fn code(&self) -> &'static str {
        match self {
            Self::BadCount { .. } => Self::BAD_COUNT_CODE,
            Self::Ratio { error, .. } => error.code(),
            Self::Width { error, .. } => error.code(),
            Self::OtherScreen { .. } => Self::OTHER_SCREEN_CODE,
            Self::NanRatio { .. } => Self::NAN_RATIO_CODE,
            Self::StaleLayoutRevision { .. } => crate::STALE_LAYOUT_REVISION_CODE,
            Self::NotPersisted { .. } => Self::NOT_PERSISTED_CODE,
        }
    }

    /// The index of the refused value, when one value was refused.
    pub fn index(&self) -> Option<usize> {
        match self {
            Self::BadCount { .. }
            | Self::StaleLayoutRevision { .. }
            | Self::NotPersisted { .. } => None,
            Self::Ratio { index, .. }
            | Self::Width { index, .. }
            | Self::OtherScreen { index }
            | Self::NanRatio { index } => Some(*index),
        }
    }
}

impl fmt::Display for LayoutSizesError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::BadCount { count } => write!(
                formatter,
                "set-layout-sizes takes 1 to {MAX_LAYOUT_SIZE_VALUES} values, not {count}"
            ),
            Self::Ratio { index, error } => write!(formatter, "value {index}: {error}"),
            Self::Width { index, error } => write!(formatter, "value {index}: {error}"),
            Self::OtherScreen { index } => {
                write!(formatter, "value {index} is on another screen than value 0")
            }
            Self::NanRatio { index } => {
                write!(formatter, "value {index}: the split ratio is not a number")
            }
            Self::StaleLayoutRevision { expected, current } => {
                write!(formatter, "stale layout revision: expected {expected}, current {current}")
            }
            Self::NotPersisted { reason } => {
                write!(formatter, "could not persist layout sizes: {reason}")
            }
        }
    }
}

impl std::error::Error for LayoutSizesError {}

impl Mux {
    /// Applies `values` as one change of the client-scoped resize transaction `transaction` (one undo step with the
    /// values the transaction sent before), or refuses them all.
    pub fn set_layout_sizes_in_transaction_checked_as(
        self: &Arc<Self>,
        actor: &Actor,
        values: &[LayoutSizeValue],
        client: u64,
        transaction: u64,
    ) -> Result<(), LayoutSizesError> {
        self.set_layout_sizes_in_transaction_checked_fenced_as(
            actor,
            values,
            client,
            transaction,
            None,
        )
    }

    /// [`Self::set_layout_sizes_in_transaction_checked_as`] with an optional
    /// `expected_layout_revision` fence.
    pub fn set_layout_sizes_in_transaction_checked_fenced_as(
        self: &Arc<Self>,
        actor: &Actor,
        values: &[LayoutSizeValue],
        client: u64,
        transaction: u64,
        expected_layout_revision: Option<u64>,
    ) -> Result<(), LayoutSizesError> {
        if values.is_empty() || values.len() > MAX_LAYOUT_SIZE_VALUES {
            return Err(LayoutSizesError::BadCount { count: values.len() });
        }
        // Select by the first value's pane (for a width) or screen (for a split ratio, avoiding
        // reading a transient `screen.active_pane` across a lock drop). The plan checks every value
        // against the live screen under the commit lock.
        let selectors = match values.first().copied() {
            Some(LayoutSizeValue::PaneWidth { pane, .. }) => {
                self.ordinary_pane_selectors(pane).ok_or(LayoutSizesError::Width {
                    index: 0,
                    error: ViewportWidthError::PaneNotResizable { pane },
                })?
            }
            Some(LayoutSizeValue::SplitRatio { split, .. }) => {
                let screen_id = self
                    .with_state(|state| {
                        let (workspace, screen, owner) =
                            state.split_screens.get(&split).copied()?;
                        state
                            .workspaces
                            .get(workspace)
                            .and_then(|item| item.screens.get(screen))
                            .filter(|screen| screen.id == owner)
                            .map(|screen| screen.id)
                    })
                    .ok_or(LayoutSizesError::Ratio {
                        index: 0,
                        error: LayoutRatioError::UnknownSplit { split },
                    })?;
                self.ordinary_screen_selectors(screen_id).ok_or(LayoutSizesError::Ratio {
                    index: 0,
                    error: LayoutRatioError::UnknownSplit { split },
                })?
            }
            None => return Err(LayoutSizesError::BadCount { count: 0 }),
        };
        let wire_values: Vec<Value> = values
            .iter()
            .map(|value| match *value {
                LayoutSizeValue::SplitRatio { split, ratio } => {
                    json!({"split": split, "ratio": ratio})
                }
                LayoutSizeValue::PaneWidth { pane, width } => json!({"pane": pane, "width": width}),
            })
            .collect();
        let mut fields = json!({
            "values": wire_values,
            "resize_owner_kind": "control-client",
            "resize_owner": client,
            "resize_transaction": transaction,
        });
        if let Some(expected) = expected_layout_revision
            && let Some(object) = fields.as_object_mut()
        {
            object.insert(
                crate::state::layout_sizing::EXPECTED_LAYOUT_REVISION_FIELD.into(),
                Value::from(expected),
            );
        }
        let fingerprint = json!({
            "operation": "screen.layout_sizes.set",
            "selectors": selectors,
            "fields": fields,
        });
        let coalesce = Some(LayoutMutationKey::Resize {
            owner: LayoutResizeOwner::ControlClient(client),
            transaction,
        });
        let mutation = WorkspaceMutation::local("cmux-tui", actor.clone());
        // An agent's batch is an agent's layout change as its single width or ratio command is: the views it can make
        // smaller are marked before the commit (a view's report can arrive before the commit returns). The plan
        // finds a refused value or an unchanged layout only inside the commit, so those two ends give the marks back.
        let agent_layout =
            self.mark_agent_layout_change(actor, ResourceOperation::PaneViewportWidthSet);
        let commit = match self.resource_set_layout_sizes(
            selectors,
            values.to_vec(),
            coalesce,
            expected_layout_revision,
            &mutation,
            &fingerprint,
        ) {
            Ok(commit) => commit,
            Err(error) => {
                if let Some(marks) = &agent_layout {
                    self.drop_agent_layout_marks(marks);
                }
                if error.is::<resource_topology::LayoutSizesUnchanged>() {
                    return Ok(());
                }
                return Err(error.downcast::<LayoutSizesError>().unwrap_or_else(|error| {
                    self.emit(MuxEvent::Status(format!(
                        "could not persist layout sizes: {error:#}"
                    )));
                    LayoutSizesError::NotPersisted { reason: format!("{error:#}") }
                }));
            }
        };
        if let Some(marks) = &agent_layout {
            self.narrow_agent_layout_marks(marks, &commit.result);
        }
        // The echo names the request's transaction as its decimal form.
        let echo = Some(Arc::<str>::from(transaction.to_string()));
        if let Some(screen) = commit
            .result
            .get("screen")
            .and_then(Value::as_str)
            .and_then(|id| ScreenPublicId::parse(id.to_string()).ok())
            .and_then(|id| {
                self.with_state(|state| state.resource_indexes.screens.get(&id).copied())
            })
        {
            self.emit_layout_changed(screen, echo);
        }
        Ok(())
    }
}
