//! Exhaustive typestate model for sidebar placement, pinning, and drag transitions.
//!
//! Every sidebar section has a single [`SectionRole`], every item has a single [`ItemPinState`],
//! every drop slot is a [`DropDestination`], and every move resolves to a single
//! [`WorkspaceMoveEffect`]. Both [`super::accept`] (drag-begin acceptance table) and
//! [`super::reduce`] (state reducer) switch exhaustively on these types so acceptance and
//! execution cannot drift apart.

use super::doc::Doc;
use super::model::*;

/// Exhaustive role of a sidebar section for placement and drag rules.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SectionRole<'a> {
    /// Non-Pinned `Region::Top` section (e.g. `sec_top` / Home / Add to Top).
    /// Isolated tier: workspaces and groups neither enter nor leave it by drag.
    LockedTop { section_id: &'a str },
    /// The Pinned band (`sec_pinned`): Position = State.
    /// Top-level items here are pinned; dragging in pins, dragging out unpins.
    PinnedBand,
    /// A machine workspace list (`sec_m_<session>`): Position = State, owned by `machine`.
    MachineList { machine: &'a str },
    /// A user custom section outside `Region::Top`.
    CustomSection { section_id: &'a str },
    /// Provider-owned app section: refuses all drops.
    ProviderOwned,
}

impl<'a> SectionRole<'a> {
    /// Classifies `section_id` in `doc`, including stand-in `sec_pinned` and `sec_m_<session>`
    /// sections that do not yet exist in `doc.sections()`.
    pub fn classify(doc: &'a Doc, section_id: &'a str) -> Option<Self> {
        if let Some(section) = doc.section(section_id) {
            return Some(Self::of_section(section));
        }
        if section_id == PINNED_SECTION_ID {
            return Some(Self::PinnedBand);
        }
        section_id.strip_prefix(MACHINE_SECTION_PREFIX).map(|machine| Self::MachineList { machine })
    }

    pub fn of_section(section: &'a Section) -> Self {
        if matches!(section.kind, SectionKind::App { .. }) {
            return Self::ProviderOwned;
        }
        if let Some(machine) = section.kind.machine() {
            return Self::MachineList { machine };
        }
        if section.id == PINNED_SECTION_ID {
            return Self::PinnedBand;
        }
        if matches!(section.region, Region::Top) {
            return Self::LockedTop { section_id: &section.id };
        }
        Self::CustomSection { section_id: &section.id }
    }

    /// The owning machine session if this section is a machine list.
    pub const fn machine(self) -> Option<&'a str> {
        match self {
            Self::MachineList { machine } => Some(machine),
            Self::LockedTop { .. }
            | Self::PinnedBand
            | Self::CustomSection { .. }
            | Self::ProviderOwned => None,
        }
    }
}

/// Exhaustive placement & pin state of an item in the sidebar document.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ItemPinState<'a> {
    /// Top-level workspace or group in a non-Pinned `Region::Top` section (`sec_top` / Add to Top).
    LockedTop { section_id: &'a str },
    /// Top-level workspace or group in `sec_pinned` (already placed, non-empty order key).
    PinnedInBand,
    /// Workspace or item pinned inside a group (`extra.pinned == true`).
    PinnedInGroup,
    /// Unpinned member of a group (`parent.is_some()`, `extra.pinned == false`).
    UnpinnedInGroup,
    /// Unpinned top-level workspace or group in a machine/custom section, or unplaced live workspace.
    UnpinnedTopLevel,
    /// Link, tab, app, builtin, or other non-workspace/non-group item (not locked to top tier).
    Untiered,
}

impl<'a> ItemPinState<'a> {
    /// Classifies an existing document item.
    pub fn classify(doc: &'a Doc, item: &'a Item) -> Self {
        let is_ws_or_group = item.body.is_group() || item.body.workspace().is_some();
        if !is_ws_or_group {
            return Self::Untiered;
        }
        if item.archived() {
            return if item.parent.is_some() {
                Self::UnpinnedInGroup
            } else {
                Self::UnpinnedTopLevel
            };
        }
        if item.parent.is_some() {
            return if item.pinned_in_group() {
                Self::PinnedInGroup
            } else {
                Self::UnpinnedInGroup
            };
        }
        match SectionRole::classify(doc, &item.section) {
            Some(SectionRole::LockedTop { section_id }) => Self::LockedTop { section_id },
            Some(SectionRole::PinnedBand) if !item.order.is_empty() => Self::PinnedInBand,
            Some(SectionRole::PinnedBand)
            | Some(SectionRole::MachineList { .. })
            | Some(SectionRole::CustomSection { .. })
            | Some(SectionRole::ProviderOwned)
            | None => Self::UnpinnedTopLevel,
        }
    }

    /// Whether a workspace in this state keeps a group pin (`extra.pinned`) when dropped into a group.
    pub const fn keeps_pin_in_group(self) -> bool {
        match self {
            Self::PinnedInBand | Self::PinnedInGroup => true,
            Self::LockedTop { .. }
            | Self::UnpinnedInGroup
            | Self::UnpinnedTopLevel
            | Self::Untiered => false,
        }
    }
}

/// Exhaustive destination of a drop or move.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DropDestination<'a> {
    TopLevel(SectionRole<'a>),
    IntoGroup { section: SectionRole<'a> },
}

impl<'a> DropDestination<'a> {
    pub fn classify(doc: &'a Doc, section_id: &'a str, parent: Option<&'a str>) -> Option<Self> {
        let role = SectionRole::classify(doc, section_id)?;
        Some(match parent {
            Some(_) => Self::IntoGroup { section: role },
            None => Self::TopLevel(role),
        })
    }

    pub const fn section_role(self) -> SectionRole<'a> {
        match self {
            Self::TopLevel(role) | Self::IntoGroup { section: role } => role,
        }
    }

    pub const fn locked_top_section(self) -> Option<&'a str> {
        match self {
            Self::TopLevel(SectionRole::LockedTop { section_id }) => Some(section_id),
            Self::TopLevel(
                SectionRole::PinnedBand
                | SectionRole::MachineList { .. }
                | SectionRole::CustomSection { .. }
                | SectionRole::ProviderOwned,
            )
            | Self::IntoGroup { .. } => None,
        }
    }
}

/// Aggregate tier of a (possibly multi-item) drag payload.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DragTier<'a> {
    /// Only links, tabs, apps, or empty payload: unrestricted by `LockedTop` tier.
    Untiered,
    /// All dragged workspaces/groups live in the single `LockedTop` section `section_id`.
    SingleLockedTop { section_id: &'a str },
    /// All dragged workspaces/groups are outside `LockedTop` (Pinned band, groups, machine lists).
    Movable,
    /// Drag mixes incompatible locked-top tiers (e.g. `sec_top` + `sec_pinned`, or two `LockedTop` sections).
    MixedLockedTop,
}

impl<'a> DragTier<'a> {
    pub fn combine(self, item: ItemPinState<'a>) -> Self {
        match (self, item) {
            (current, ItemPinState::Untiered) => current,
            (Self::MixedLockedTop, _) => Self::MixedLockedTop,
            (Self::Untiered, ItemPinState::LockedTop { section_id }) => {
                Self::SingleLockedTop { section_id }
            }
            (Self::Untiered, _) => Self::Movable,
            (
                Self::SingleLockedTop { section_id: a },
                ItemPinState::LockedTop { section_id: b },
            ) if a == b => Self::SingleLockedTop { section_id: a },
            (Self::SingleLockedTop { .. }, _) => Self::MixedLockedTop,
            (Self::Movable, ItemPinState::LockedTop { .. }) => Self::MixedLockedTop,
            (Self::Movable, _) => Self::Movable,
        }
    }

    /// Validates whether a drag with this tier may land at `destination`.
    pub fn check_destination(self, destination: DropDestination<'a>) -> Result<(), Refusal> {
        if matches!(destination.section_role(), SectionRole::ProviderOwned) {
            return Err(Refusal::ProviderOwned);
        }
        match (self, destination.locked_top_section()) {
            (Self::Untiered, _) => Ok(()),
            (Self::Movable, None) => Ok(()),
            (Self::Movable, Some(_)) => Err(Refusal::Pinned),
            (Self::SingleLockedTop { section_id: src }, Some(dst)) if src == dst => Ok(()),
            (Self::SingleLockedTop { .. }, _) => Err(Refusal::Pinned),
            (Self::MixedLockedTop, _) => Err(Refusal::Pinned),
        }
    }
}

/// Aggregate pin-side classification of dragged workspaces when dropping inside a group.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DraggedPinKind {
    /// Empty payload: no pinned-run constraint.
    None,
    /// Every dragged workspace keeps a pin inside a group (`PinnedInBand` or `PinnedInGroup`).
    AllPinned,
    /// Every dragged item is unpinned inside a group (a dragged group counts as unpinned).
    AllUnpinned,
    /// Drag mixes pinned and unpinned workspaces: only the exact pinned/unpinned boundary is legal.
    Mixed,
}

/// Aggregate archive classification of a dragged payload.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DraggedArchiveKind {
    /// Empty payload.
    None,
    /// Every dragged item is active (not archived).
    AllActive,
    /// Every dragged item is archived.
    AllArchived,
    /// Drag mixes active and archived items.
    Mixed,
}

impl DraggedArchiveKind {
    pub const fn combine(self, archived: bool) -> Self {
        match (self, archived) {
            (Self::None, false) => Self::AllActive,
            (Self::None, true) => Self::AllArchived,
            (Self::AllActive, false) => Self::AllActive,
            (Self::AllArchived, true) => Self::AllArchived,
            (Self::AllActive, true) | (Self::AllArchived, false) | (Self::Mixed, _) => Self::Mixed,
        }
    }
}

impl DraggedPinKind {
    pub const fn combine(self, item: ItemPinState<'_>, is_workspace: bool) -> Self {
        // A dragged group never keeps a pin: `reduce::place` puts it on the unpinned side.
        let pinned = is_workspace && item.keeps_pin_in_group();
        match (self, pinned) {
            (Self::None, true) => Self::AllPinned,
            (Self::None, false) => Self::AllUnpinned,
            (Self::AllPinned, true) => Self::AllPinned,
            (Self::AllUnpinned, false) => Self::AllUnpinned,
            (Self::AllPinned, false) | (Self::AllUnpinned, true) | (Self::Mixed, _) => Self::Mixed,
        }
    }

    /// Computes `(before, after)` side acceptance for a staying sibling at `index` inside a
    /// container with:
    /// - `pinned_count`: count of leading pinned-in-group items (`0` for top-level lists),
    /// - `active_end`: count of leading non-archived items (`pinned_count <= active_end <= total`),
    /// - `total`: total staying siblings,
    /// - `in_group`: whether this container is a group,
    /// - `into_pinned_band`: whether this container is `sec_pinned` top-level (which auto-unarchives).
    #[allow(clippy::too_many_arguments)] // one positional input per container fact, as the doc above lists
    pub const fn container_sibling_sides(
        self,
        archive_kind: DraggedArchiveKind,
        index: usize,
        pinned_count: usize,
        active_end: usize,
        total: usize,
        in_group: bool,
        into_pinned_band: bool,
    ) -> (bool, bool) {
        let (min_idx, max_idx) = if into_pinned_band {
            (0, active_end)
        } else {
            match archive_kind {
                DraggedArchiveKind::AllArchived => (active_end, total),
                DraggedArchiveKind::Mixed => (active_end, active_end),
                DraggedArchiveKind::None | DraggedArchiveKind::AllActive => {
                    if !in_group {
                        (0, active_end)
                    } else {
                        match self {
                            Self::None | Self::AllUnpinned => (pinned_count, active_end),
                            Self::AllPinned => (0, pinned_count),
                            Self::Mixed => (pinned_count, pinned_count),
                        }
                    }
                }
            }
        };
        let before = index >= min_idx && index <= max_idx;
        let after = index + 1 >= min_idx && index < max_idx;
        (before, after)
    }
}

/// Exhaustive state-mutation effect when moving an item from `source` to `destination`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MovePinEffect {
    /// Entering `sec_pinned` top-level from elsewhere: record `unpin_to`, clear `extra.pinned`.
    EnterPinnedBand,
    /// Reordering inside `sec_pinned` top-level: keep existing `unpin_to`, clear `extra.pinned`.
    ReorderInPinnedBand,
    /// Moving a band-pinned or group-pinned workspace into a group: set `extra.pinned = true`, clear `unpin_to`.
    PinInGroup,
    /// Moving an unpinned item into a group: keep `extra.pinned` cleared, clear `unpin_to`.
    UnpinnedInGroup,
    /// Moving to a non-Pinned top-level section (machine list, custom, or locked top): clear `extra.pinned` and `unpin_to`.
    TopLevelUnpinned,
}

impl MovePinEffect {
    pub const fn resolve(
        source: ItemPinState<'_>,
        dest: DropDestination<'_>,
        is_workspace: bool,
        already_in_pinned_band: bool,
    ) -> Self {
        match dest {
            DropDestination::TopLevel(SectionRole::PinnedBand) => {
                if already_in_pinned_band {
                    Self::ReorderInPinnedBand
                } else {
                    match source {
                        ItemPinState::PinnedInBand => Self::ReorderInPinnedBand,
                        ItemPinState::LockedTop { .. }
                        | ItemPinState::PinnedInGroup
                        | ItemPinState::UnpinnedInGroup
                        | ItemPinState::UnpinnedTopLevel
                        | ItemPinState::Untiered => Self::EnterPinnedBand,
                    }
                }
            }
            DropDestination::IntoGroup { .. } => {
                if is_workspace && source.keeps_pin_in_group() {
                    Self::PinInGroup
                } else {
                    Self::UnpinnedInGroup
                }
            }
            DropDestination::TopLevel(
                SectionRole::MachineList { .. }
                | SectionRole::CustomSection { .. }
                | SectionRole::LockedTop { .. }
                | SectionRole::ProviderOwned,
            ) => Self::TopLevelUnpinned,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn drag_tier_allows_pinned_and_unpinned_crossings_while_isolating_locked_top() {
        let pinned_dest = DropDestination::TopLevel(SectionRole::PinnedBand);
        let machine_dest = DropDestination::TopLevel(SectionRole::MachineList { machine: "m1" });
        let group_dest = DropDestination::IntoGroup { section: SectionRole::PinnedBand };
        let locked_dest =
            DropDestination::TopLevel(SectionRole::LockedTop { section_id: "sec_top" });
        let app_dest = DropDestination::TopLevel(SectionRole::ProviderOwned);

        let movable = DragTier::Untiered
            .combine(ItemPinState::PinnedInBand)
            .combine(ItemPinState::UnpinnedTopLevel);
        assert_eq!(movable, DragTier::Movable);
        assert_eq!(movable.check_destination(pinned_dest), Ok(()));
        assert_eq!(movable.check_destination(machine_dest), Ok(()));
        assert_eq!(movable.check_destination(group_dest), Ok(()));
        assert_eq!(movable.check_destination(locked_dest), Err(Refusal::Pinned));
        assert_eq!(movable.check_destination(app_dest), Err(Refusal::ProviderOwned));

        let locked = DragTier::Untiered.combine(ItemPinState::LockedTop { section_id: "sec_top" });
        assert_eq!(locked.check_destination(locked_dest), Ok(()));
        assert_eq!(locked.check_destination(pinned_dest), Err(Refusal::Pinned));
        assert_eq!(locked.check_destination(machine_dest), Err(Refusal::Pinned));
        assert_eq!(locked.check_destination(group_dest), Err(Refusal::Pinned));

        let mixed = locked.combine(ItemPinState::PinnedInBand);
        assert_eq!(mixed, DragTier::MixedLockedTop);
        assert_eq!(mixed.check_destination(locked_dest), Err(Refusal::Pinned));
        assert_eq!(mixed.check_destination(pinned_dest), Err(Refusal::Pinned));
    }

    #[test]
    fn move_pin_effect_covers_every_transition() {
        let band = DropDestination::TopLevel(SectionRole::PinnedBand);
        let list = DropDestination::TopLevel(SectionRole::MachineList { machine: "m1" });
        let group = DropDestination::IntoGroup { section: SectionRole::PinnedBand };

        assert_eq!(
            MovePinEffect::resolve(ItemPinState::UnpinnedTopLevel, band, true, false),
            MovePinEffect::EnterPinnedBand
        );
        assert_eq!(
            MovePinEffect::resolve(ItemPinState::PinnedInGroup, band, true, false),
            MovePinEffect::EnterPinnedBand
        );
        assert_eq!(
            MovePinEffect::resolve(ItemPinState::PinnedInBand, band, true, true),
            MovePinEffect::ReorderInPinnedBand
        );
        // Untiered item already in sec_pinned (or freshly adopted into sec_pinned) does not overwrite unpin_to.
        assert_eq!(
            MovePinEffect::resolve(ItemPinState::Untiered, band, false, true),
            MovePinEffect::ReorderInPinnedBand
        );
        assert_eq!(
            MovePinEffect::resolve(ItemPinState::UnpinnedTopLevel, band, true, true),
            MovePinEffect::ReorderInPinnedBand
        );
        assert_eq!(
            MovePinEffect::resolve(ItemPinState::PinnedInBand, group, true, true),
            MovePinEffect::PinInGroup
        );
        assert_eq!(
            MovePinEffect::resolve(ItemPinState::PinnedInGroup, group, true, false),
            MovePinEffect::PinInGroup
        );
        assert_eq!(
            MovePinEffect::resolve(ItemPinState::UnpinnedTopLevel, group, true, false),
            MovePinEffect::UnpinnedInGroup
        );
        assert_eq!(
            MovePinEffect::resolve(ItemPinState::PinnedInBand, list, true, true),
            MovePinEffect::TopLevelUnpinned
        );
        assert_eq!(
            MovePinEffect::resolve(ItemPinState::PinnedInGroup, list, true, false),
            MovePinEffect::TopLevelUnpinned
        );
    }

    #[test]
    fn moving_archived_workspace_into_pinned_unarchives_it_and_adopt_creates_pinned_cleanly() {
        use super::super::reduce::{apply_in_place, check};
        use super::super::{Op, Target, WorkspaceRef};
        let mut doc = Doc::default();
        let mut n = 0;
        let mut mint = || {
            n += 1;
            format!("itm_{n}")
        };
        let w1 = WorkspaceRef::new("m1", "w1");
        let w2 = WorkspaceRef::new("m1", "w2");

        // Adopt w2 directly into sec_pinned before sec_pinned exists: creates sec_pinned without bogus unpin_to.
        apply_in_place(
            &mut doc,
            &[Op::Adopt { refs: vec![w2.clone()], to: Some(Target::end(PINNED_SECTION_ID)) }],
            &mut mint,
        )
        .expect("adopt directly into sec_pinned before sec_pinned exists");
        check(&doc).expect("valid after adopt into sec_pinned");
        let adopted = doc.workspace_item(&w2).expect("w2 present");
        assert_eq!(adopted.section, PINNED_SECTION_ID);
        assert!(
            adopted.extra.get("unpin_to").is_none(),
            "adopt into sec_pinned must not write bogus unpin_to"
        );

        // Adopt w1 into machine list, archive it, then drag it into sec_pinned -> unarchives and pins cleanly.
        apply_in_place(&mut doc, &[Op::Adopt { refs: vec![w1.clone()], to: None }], &mut mint)
            .expect("adopt w1");
        let w1_id = doc.workspace_item(&w1).expect("w1").id.clone();
        apply_in_place(&mut doc, &[Op::Archive { items: vec![w1_id.clone()] }], &mut mint)
            .expect("archive w1");
        assert!(doc.item(&w1_id).expect("w1").archived());
        apply_in_place(
            &mut doc,
            &[Op::Move { items: vec![w1_id.clone()], to: Target::end(PINNED_SECTION_ID) }],
            &mut mint,
        )
        .expect("move archived w1 into sec_pinned");
        check(&doc).expect("valid after moving archived item into sec_pinned");
        let moved = doc.item(&w1_id).expect("w1");
        assert_eq!(moved.section, PINNED_SECTION_ID);
        assert!(!moved.archived(), "moving into sec_pinned must unarchive");
    }
}
