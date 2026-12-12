//! Per-subscriber mux event delivery with bounded coalesced state.

use crate::panic_free::RecoverPoison;
use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::mpsc::{RecvError, RecvTimeoutError, TryRecvError};
use std::sync::{Arc, Condvar, Mutex, Weak};
use std::time::{Duration, Instant};

use crate::{MuxEvent, PaneId, ScreenId, SurfaceId, TreeDelta, TreeDeltaKind, WorkspaceId};

// A subscriber may drain accepted events after crossing this limit, then observes a disconnect.
pub(crate) const MAX_PENDING_EVENTS: usize = 4_096;

type SessionPathUpdate = (SurfaceId, WorkspaceId, ScreenId, PaneId);

thread_local! {
    /// Session path updates held back while a resource mutation is staged
    /// on a candidate state. `None` outside [`defer_session_paths`].
    static DEFERRED_SESSION_PATHS: RefCell<Option<Vec<SessionPathUpdate>>> =
        const { RefCell::new(None) };
}

/// Session path updates recorded by [`defer_session_paths`]. Pass them to
/// [`MuxEventBroadcaster::publish_deferred_session_paths`] after the change
/// commits; drop them when it does not.
#[must_use]
pub(crate) struct DeferredSessionPaths(Vec<SessionPathUpdate>);

/// Run `f` and hold back every surface session path update it makes on this
/// thread. A resource mutation prepares and stages its state change before
/// the durable commit; subscribers must see the new path only after that
/// commit succeeds.
pub(crate) fn defer_session_paths<R>(f: impl FnOnce() -> R) -> (R, DeferredSessionPaths) {
    struct Restore(Option<Option<Vec<SessionPathUpdate>>>);
    impl Drop for Restore {
        fn drop(&mut self) {
            if let Some(previous) = self.0.take() {
                DEFERRED_SESSION_PATHS.with(|cell| *cell.borrow_mut() = previous);
            }
        }
    }
    let previous = DEFERRED_SESSION_PATHS.with(|cell| cell.borrow_mut().replace(Vec::new()));
    let mut restore = Restore(Some(previous));
    let output = f();
    let previous = restore.0.take().flatten();
    let recorded = DEFERRED_SESSION_PATHS
        .with(|cell| std::mem::replace(&mut *cell.borrow_mut(), previous))
        .unwrap_or_default();
    (output, DeferredSessionPaths(recorded))
}

#[derive(Default)]
pub struct MuxEventBroadcaster {
    subscribers: Mutex<Vec<MuxEventSubscriber>>,
}

struct MuxEventSubscriber {
    mailbox: Weak<MuxEventMailbox>,
    filter: MuxEventFilter,
}

enum MuxEventFilter {
    All,
    ConfigReload,
    /// Events that can change which terminals have zero placements.
    TerminalTopology,
    /// Events that change the launch snapshot's layout or projections. Title
    /// changes alone are left out: a busy terminal retitles itself many
    /// times a second, and the live tree corrects a stale title at once.
    LaunchSnapshot,
    /// Local conversation changes (the host replica's Chief stream).
    Conversations,
    /// The events a predicate takes: an internal consumer that reads only a
    /// few kinds never gets (or clones) the others.
    Matching(fn(&MuxEvent) -> bool),
    /// The events a connection's own predicate takes (a page relay: its
    /// page's event names, server/cmd_subscribe.rs). The rest never reach
    /// its mailbox, so its writer thread neither wakes nor renders them.
    Where(Box<dyn Fn(&MuxEvent) -> bool + Send>),
    AttachedSurface(SurfaceId),
    SurfaceSession(SurfaceSessionScope),
}

struct SurfaceSessionScope {
    surface: SurfaceId,
    workspace: WorkspaceId,
    screen: ScreenId,
    pane: PaneId,
}

#[derive(Clone)]
pub struct MuxEventReceiver {
    mailbox: Arc<MuxEventMailbox>,
}

#[derive(Default)]
struct MuxEventMailbox {
    state: Mutex<MuxEventMailboxState>,
    changed: Condvar,
    /// Signalled, while an [`EventFence`] waits, when its consumer takes the next event or runs dry.
    handled: Condvar,
}

#[derive(Default)]
struct MuxEventMailboxState {
    next_sequence: u128,
    events: VecDeque<(u128, MuxEvent)>,
    coalesced_sequences: HashMap<CoalescedEventKey, u128>,
    coalesced: BTreeMap<u128, (CoalescedEventKey, MuxEvent)>,
    closed: bool,
    overflowed: bool,
    /// The sequence of the event the consumer took last and may still be handling: taking the
    /// next one, or finding none, says it is done with it.
    in_flight: Option<u128>,
    /// [`EventFence`] waits in progress: only then does a take signal `handled`.
    fence_waiters: usize,
}

/// The events of one subscription that were emitted before a point, for a reply that must reach
/// its connection after them (server/message_writer.rs, `send_reply`). Holds no strong reference.
#[derive(Clone)]
pub(crate) struct EventFence {
    mailbox: Weak<MuxEventMailbox>,
}

impl EventFence {
    /// Waits until the consumer has taken and handled every event this subscription accepted
    /// before the call: none of them is still queued, none is still in its hands. False at
    /// `deadline` (the consumer is slow or blocked); true at once for a closed subscription.
    pub(crate) fn wait_for_emitted(&self, deadline: Instant) -> bool {
        let Some(mailbox) = self.mailbox.upgrade() else { return true };
        let mut state = mailbox.state.lock().recover_poison();
        let fence = state.next_sequence;
        state.fence_waiters += 1;
        let reached = loop {
            if state.closed || !state.holds_before(fence) {
                break true;
            }
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                break false;
            };
            state = mailbox.handled.wait_timeout(state, remaining).recover_poison().0;
        };
        state.fence_waiters -= 1;
        reached
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
enum CoalescedEventKey {
    ConfigReload,
    Agent(SurfaceId),
    Title(SurfaceId),
    ProgramStatus(SurfaceId),
    SurfaceOutput(SurfaceId),
    Scroll(SurfaceId),
    Bell(SurfaceId),
}

impl MuxEventBroadcaster {
    pub fn subscribe(&self) -> MuxEventReceiver {
        self.subscribe_with_filter(MuxEventFilter::All)
    }

    pub fn subscribe_config_reload(&self) -> MuxEventReceiver {
        self.subscribe_with_filter(MuxEventFilter::ConfigReload)
    }

    pub(crate) fn subscribe_terminal_topology(&self) -> MuxEventReceiver {
        self.subscribe_with_filter(MuxEventFilter::TerminalTopology)
    }

    pub(crate) fn subscribe_launch_snapshot(&self) -> MuxEventReceiver {
        self.subscribe_with_filter(MuxEventFilter::LaunchSnapshot)
    }

    pub(crate) fn subscribe_conversations(&self) -> MuxEventReceiver {
        self.subscribe_with_filter(MuxEventFilter::Conversations)
    }

    /// A receiver of the events `accepts` takes.
    pub(crate) fn subscribe_matching(&self, accepts: fn(&MuxEvent) -> bool) -> MuxEventReceiver {
        self.subscribe_with_filter(MuxEventFilter::Matching(accepts))
    }

    /// A receiver of the events `accepts` takes, where the predicate holds
    /// state (`subscribe_matching` takes only a plain function).
    pub(crate) fn subscribe_where(
        &self,
        accepts: impl Fn(&MuxEvent) -> bool + Send + 'static,
    ) -> MuxEventReceiver {
        self.subscribe_with_filter(MuxEventFilter::Where(Box::new(accepts)))
    }

    pub fn subscribe_attached_surface(&self, surface: SurfaceId) -> MuxEventReceiver {
        self.subscribe_with_filter(MuxEventFilter::AttachedSurface(surface))
    }

    pub fn subscribe_surface_session(
        &self,
        surface: SurfaceId,
        workspace: WorkspaceId,
        screen: ScreenId,
        pane: PaneId,
    ) -> MuxEventReceiver {
        self.subscribe_with_filter(MuxEventFilter::SurfaceSession(SurfaceSessionScope {
            surface,
            workspace,
            screen,
            pane,
        }))
    }

    pub(crate) fn update_surface_session_path(
        &self,
        surface: SurfaceId,
        workspace: WorkspaceId,
        screen: ScreenId,
        pane: PaneId,
    ) {
        let deferred = DEFERRED_SESSION_PATHS.with(|cell| {
            cell.borrow_mut()
                .as_mut()
                .map(|updates| updates.push((surface, workspace, screen, pane)))
        });
        if deferred.is_some() {
            return;
        }
        let mut subscribers = self.subscribers.lock().recover_poison();
        subscribers.retain_mut(|subscriber| {
            let Some(mailbox) = subscriber.mailbox.upgrade() else { return false };
            if let MuxEventFilter::SurfaceSession(scope) = &mut subscriber.filter
                && scope.surface == surface
            {
                scope.workspace = workspace;
                scope.screen = screen;
                scope.pane = pane;
                return mailbox.push(MuxEvent::TreeChanged);
            }
            true
        });
    }

    /// Publish session path updates held back while a committed change was
    /// staged.
    pub(crate) fn publish_deferred_session_paths(&self, deferred: DeferredSessionPaths) {
        for (surface, workspace, screen, pane) in deferred.0 {
            self.update_surface_session_path(surface, workspace, screen, pane);
        }
    }

    fn subscribe_with_filter(&self, filter: MuxEventFilter) -> MuxEventReceiver {
        let mailbox = Arc::new(MuxEventMailbox::default());
        self.subscribers
            .lock()
            .recover_poison()
            .push(MuxEventSubscriber { mailbox: Arc::downgrade(&mailbox), filter });
        MuxEventReceiver { mailbox }
    }

    pub fn emit(&self, event: MuxEvent) {
        let mut subscribers = self.subscribers.lock().recover_poison();
        subscribers.retain_mut(|subscriber| {
            let Some(mailbox) = subscriber.mailbox.upgrade() else { return false };
            !subscriber.filter.accepts(&event) || mailbox.push(event.clone())
        });
    }
}

impl MuxEventFilter {
    fn accepts(&mut self, event: &MuxEvent) -> bool {
        match self {
            Self::All => true,
            Self::ConfigReload => matches!(event, MuxEvent::ConfigReloadRequested),
            Self::TerminalTopology => matches!(
                event,
                MuxEvent::TreeChanged
                    | MuxEvent::TreeDelta(_)
                    | MuxEvent::TerminalRegistryChanged { .. }
                    | MuxEvent::SurfaceExited(..)
                    | MuxEvent::Empty
            ),
            Self::LaunchSnapshot => matches!(
                event,
                MuxEvent::TreeChanged
                    | MuxEvent::TreeSelectionChanged(_)
                    | MuxEvent::WorkspacePresentationChanged(_)
                    | MuxEvent::TreeDelta(_)
                    | MuxEvent::LayoutChanged(..)
                    | MuxEvent::PersonalChanged { .. }
                    | MuxEvent::FrontendProjectionChanged { .. }
                    | MuxEvent::Empty
            ),
            Self::Conversations => matches!(event, MuxEvent::Conversation(_) | MuxEvent::Empty),
            Self::Matching(accepts) => accepts(event),
            Self::Where(accepts) => accepts(event),
            Self::AttachedSurface(surface) => match event {
                MuxEvent::Notification(notification) => notification.surface == Some(*surface),
                MuxEvent::ScrollChanged { surface: event_surface, .. } => {
                    *event_surface == *surface
                }
                _ => false,
            },
            Self::SurfaceSession(scope) => scope.accepts(event),
        }
    }
}

impl SurfaceSessionScope {
    fn accepts(&mut self, event: &MuxEvent) -> bool {
        match event {
            MuxEvent::SurfaceOutput(surface)
            | MuxEvent::SurfaceExited(surface, _)
            | MuxEvent::ProgramStatusChanged { surface, .. }
            | MuxEvent::Bell(surface) => *surface == self.surface,
            MuxEvent::SurfaceResized { surface, .. }
            | MuxEvent::SurfaceResizeFailed { surface, .. }
            | MuxEvent::AgentChanged { surface, .. }
            | MuxEvent::AgentPresenceChanged { surface, .. }
            | MuxEvent::TitleChanged { surface, .. }
            | MuxEvent::ScrollChanged { surface, .. }
            | MuxEvent::SizeStateChanged { surface, .. } => *surface == self.surface,
            MuxEvent::Notification(notification) => {
                notification.surface.is_none_or(|surface| surface == self.surface)
            }
            MuxEvent::TreeDelta(delta) => self.accepts_tree_delta(delta),
            // A surface-only client always renders its target across the full
            // host terminal. Screen layout churn therefore carries no useful
            // state and would only force repeated whole-tree refreshes. Host
            // screen identity also belongs to the GUI's opted-in subscription.
            MuxEvent::LayoutChanged(..) | MuxEvent::ScreenDeviceChanged(_) => false,
            MuxEvent::ClientAttached { .. }
            | MuxEvent::ClientChanged { .. }
            | MuxEvent::ClientDetached(_)
            | MuxEvent::ClientListInvalidated
            | MuxEvent::TreeChanged
            | MuxEvent::TreeSelectionChanged(_)
            | MuxEvent::WorkspacePresentationChanged(_) => false,
            MuxEvent::GraphicsStatus(_)
            | MuxEvent::Status(_)
            | MuxEvent::ConfigReloadRequested
            | MuxEvent::WindowTitleRequested(_)
            | MuxEvent::FrontendProjectionChanged { .. }
            | MuxEvent::PersonalChanged { .. }
            | MuxEvent::BookmarksChanged(_)
            | MuxEvent::HistoryChanged { .. }
            | MuxEvent::FeedViewChanged { .. }
            | MuxEvent::FeedReportsChanged { .. }
            | MuxEvent::GitHubChanged { .. }
            | MuxEvent::WindowRecordsChanged
            | MuxEvent::SettingsChanged(_)
            | MuxEvent::KeybindingsChanged(_)
            | MuxEvent::AgentSessionShareChanged { .. }
            | MuxEvent::Conversation(_)
            | MuxEvent::CloudConversation(_)
            | MuxEvent::TerminalRegistryChanged { .. }
            | MuxEvent::TerminalReaped { .. }
            | MuxEvent::PairingRequested(_)
            | MuxEvent::PairingResolved { .. }
            | MuxEvent::MachineUsageChanged(_)
            | MuxEvent::AppsChanged(_)
            | MuxEvent::StashChanged { .. }
            | MuxEvent::TasksChanged(_)
            | MuxEvent::ComputerUseActivity(_)
            | MuxEvent::ComputerUsePreview(_)
            | MuxEvent::SwapDone(_)
            | MuxEvent::AgentResumeOffer(_)
            | MuxEvent::ChatsChanged { .. }
            | MuxEvent::Empty => true,
        }
    }

    fn accepts_tree_delta(&mut self, delta: &TreeDelta) -> bool {
        let relevant = match delta.kind {
            TreeDeltaKind::TabAdded
            | TreeDeltaKind::TabClosed
            | TreeDeltaKind::TabRenamed
            | TreeDeltaKind::TabChanged => delta.surface == Some(self.surface),
            TreeDeltaKind::PaneClosed => delta.pane == Some(self.pane),
            TreeDeltaKind::ScreenClosed => delta.screen == Some(self.screen),
            TreeDeltaKind::WorkspaceClosed => delta.workspace == self.workspace,
            TreeDeltaKind::WorkspaceAdded
            | TreeDeltaKind::WorkspaceRenamed
            | TreeDeltaKind::WorkspaceMoved
            | TreeDeltaKind::WorkspaceChanged
            | TreeDeltaKind::ScreenAdded
            | TreeDeltaKind::ScreenRenamed
            | TreeDeltaKind::ScreenChanged
            | TreeDeltaKind::PaneAdded => false,
        };
        if delta.surface == Some(self.surface) && delta.kind == TreeDeltaKind::TabAdded {
            self.workspace = delta.workspace;
            if let Some(screen) = delta.screen {
                self.screen = screen;
            }
            if let Some(pane) = delta.pane {
                self.pane = pane;
            }
        }
        relevant
    }
}

impl Drop for MuxEventBroadcaster {
    fn drop(&mut self) {
        for subscriber in self.subscribers.get_mut().recover_poison().drain(..) {
            if let Some(mailbox) = subscriber.mailbox.upgrade() {
                mailbox.close();
            }
        }
    }
}

impl MuxEventMailbox {
    fn push(&self, event: MuxEvent) -> bool {
        let mut state = self.state.lock().recover_poison();
        if state.closed {
            return false;
        }
        let sequence = state.next_sequence;
        state.next_sequence = state.next_sequence.saturating_add(1);
        let accepted = match event {
            event @ MuxEvent::AgentChanged { surface, .. } => {
                state.push_coalesced(sequence, CoalescedEventKey::Agent(surface), event)
            }
            event @ MuxEvent::TitleChanged { surface, .. } => {
                state.push_coalesced(sequence, CoalescedEventKey::Title(surface), event)
            }
            event @ MuxEvent::ProgramStatusChanged { surface, .. } => {
                state.push_coalesced(sequence, CoalescedEventKey::ProgramStatus(surface), event)
            }
            event @ MuxEvent::SurfaceOutput(surface) => {
                state.push_coalesced(sequence, CoalescedEventKey::SurfaceOutput(surface), event)
            }
            event @ MuxEvent::ScrollChanged { surface, .. } => {
                state.push_coalesced(sequence, CoalescedEventKey::Scroll(surface), event)
            }
            // A bell that is still pending says all a later one would: a burst of them
            // takes one slot, so it can never overflow the subscriber.
            event @ MuxEvent::Bell(surface) => {
                state.push_coalesced(sequence, CoalescedEventKey::Bell(surface), event)
            }
            MuxEvent::ConfigReloadRequested => state.push_coalesced(
                sequence,
                CoalescedEventKey::ConfigReload,
                MuxEvent::ConfigReloadRequested,
            ),
            event @ MuxEvent::SurfaceExited(surface, _) => {
                state.discard_surface_state(surface);
                if !state.reserve_pending_slot() {
                    false
                } else {
                    state.events.push_back((sequence, event));
                    true
                }
            }
            MuxEvent::Empty => {
                let mut terminal_events = state
                    .events
                    .iter()
                    .filter(|(_, event)| {
                        matches!(event, MuxEvent::SurfaceExited(..))
                            || matches!(
                                event,
                                MuxEvent::TreeDelta(delta)
                                    if delta.kind == TreeDeltaKind::WorkspaceClosed
                            )
                    })
                    .cloned()
                    .collect::<Vec<_>>();
                let keep = MAX_PENDING_EVENTS.saturating_sub(1);
                if terminal_events.len() > keep {
                    terminal_events.drain(..terminal_events.len() - keep);
                }
                state.events.clear();
                state.coalesced_sequences.clear();
                state.coalesced.clear();
                state.events.extend(terminal_events);
                state.events.push_back((sequence, MuxEvent::Empty));
                true
            }
            // A client re-reads the whole tree on `tree-changed`, when it
            // takes the event: a second one right behind an unread one asks
            // for the same read again. Only an adjacent one is dropped, so
            // no other event moves across it.
            MuxEvent::TreeChanged if state.ends_with_tree_changed() => true,
            event => {
                if !state.reserve_pending_slot() {
                    false
                } else {
                    state.events.push_back((sequence, event));
                    true
                }
            }
        };
        if !accepted {
            self.changed.notify_all();
            return false;
        }
        self.changed.notify_one();
        true
    }

    fn close(&self) {
        self.state.lock().recover_poison().closed = true;
        self.changed.notify_all();
        self.handled.notify_all();
    }

    /// Takes the next event for the consumer, and tells a waiting [`EventFence`] what it took.
    fn take(&self, state: &mut MuxEventMailboxState) -> Option<MuxEvent> {
        let event = state.pop();
        if state.fence_waiters > 0 {
            self.handled.notify_all();
        }
        event
    }
}

impl MuxEventMailboxState {
    fn push_coalesced(&mut self, sequence: u128, key: CoalescedEventKey, event: MuxEvent) -> bool {
        if let Some(previous) = self.coalesced_sequences.get(&key).copied() {
            self.coalesced.remove(&previous);
        } else if !self.reserve_pending_slot() {
            return false;
        }
        self.coalesced_sequences.insert(key, sequence);
        self.coalesced.insert(sequence, (key, event));
        true
    }

    fn discard_coalesced(&mut self, key: CoalescedEventKey) {
        if let Some(previous) = self.coalesced_sequences.remove(&key) {
            self.coalesced.remove(&previous);
        }
    }

    fn discard_surface_state(&mut self, surface: SurfaceId) {
        self.discard_coalesced(CoalescedEventKey::Agent(surface));
        self.discard_coalesced(CoalescedEventKey::Title(surface));
        self.discard_coalesced(CoalescedEventKey::ProgramStatus(surface));
        self.discard_coalesced(CoalescedEventKey::SurfaceOutput(surface));
        self.discard_coalesced(CoalescedEventKey::Scroll(surface));
        self.discard_coalesced(CoalescedEventKey::Bell(surface));
    }

    /// Whether the newest pending event is a `TreeChanged` (no coalesced
    /// event is newer).
    fn ends_with_tree_changed(&self) -> bool {
        let Some((sequence, MuxEvent::TreeChanged)) = self.events.back() else { return false };
        self.coalesced.last_key_value().is_none_or(|(newest, _)| newest < sequence)
    }

    /// Whether an event accepted before sequence `fence` is still queued or in the consumer's hands.
    fn holds_before(&self, fence: u128) -> bool {
        let queued = [
            self.events.front().map(|(sequence, _)| *sequence),
            self.coalesced.first_key_value().map(|(sequence, _)| *sequence),
        ];
        queued.into_iter().flatten().chain(self.in_flight).any(|sequence| sequence < fence)
    }

    fn reserve_pending_slot(&mut self) -> bool {
        if self.events.len() + self.coalesced.len() < MAX_PENDING_EVENTS {
            true
        } else {
            self.closed = true;
            self.overflowed = true;
            false
        }
    }

    fn pop(&mut self) -> Option<MuxEvent> {
        let event_sequence = self.events.front().map(|(sequence, _)| *sequence);
        let coalesced_sequence = self.coalesced.first_key_value().map(|(sequence, _)| *sequence);
        self.in_flight = [event_sequence, coalesced_sequence].into_iter().flatten().min();
        let next_sequence = self.in_flight?;
        if event_sequence == Some(next_sequence) {
            self.events.pop_front().map(|(_, event)| event)
        } else {
            let (_, (key, event)) = self.coalesced.pop_first()?;
            self.coalesced_sequences.remove(&key);
            Some(event)
        }
    }
}

impl MuxEventReceiver {
    pub fn close(&self) {
        self.mailbox.close();
    }

    /// A fence over the events this receiver accepted before each wait ([`EventFence`]).
    pub(crate) fn fence(&self) -> EventFence {
        EventFence { mailbox: Arc::downgrade(&self.mailbox) }
    }

    /// Wake this receiver alone with a `TreeChanged` token. Owner-internal
    /// consumers use it for state changes that no broadcast event carries.
    pub(crate) fn wake(&self) {
        self.mailbox.push(MuxEvent::TreeChanged);
    }

    /// A waker that calls ``wake`` while this receiver lives (it holds no strong reference).
    pub(crate) fn waker(&self) -> impl Fn() + Send + Sync + 'static {
        let mailbox = Arc::downgrade(&self.mailbox);
        move || {
            if let Some(mailbox) = mailbox.upgrade() {
                mailbox.push(MuxEvent::TreeChanged);
            }
        }
    }

    pub fn overflowed(&self) -> bool {
        self.mailbox.state.lock().recover_poison().overflowed
    }

    pub fn recv(&self) -> Result<MuxEvent, RecvError> {
        let mut state = self.mailbox.state.lock().recover_poison();
        loop {
            if let Some(event) = self.mailbox.take(&mut state) {
                return Ok(event);
            }
            if state.closed {
                return Err(RecvError);
            }
            state = self.mailbox.changed.wait(state).recover_poison();
        }
    }

    /// Wakes a blocked `recv_until_interrupted` when `interrupt` fires.
    pub(crate) fn wake_on(&self, interrupt: &crate::stream_interrupt::StreamInterrupt) {
        let mailbox = Arc::downgrade(&self.mailbox);
        interrupt.on_fire(move || {
            if let Some(mailbox) = mailbox.upgrade() {
                let _state = mailbox.state.lock().unwrap_or_else(|error| error.into_inner());
                mailbox.changed.notify_all();
            }
        });
    }

    /// Blocks for an event. Returns `Timeout` once `interrupt` has fired
    /// and nothing is queued.
    pub(crate) fn recv_until_interrupted(
        &self,
        interrupt: &crate::stream_interrupt::StreamInterrupt,
    ) -> Result<MuxEvent, RecvTimeoutError> {
        self.recv_until_interrupted_or(interrupt, None)
    }

    /// [`Self::recv_until_interrupted`] that also returns `Timeout` at
    /// `deadline`.
    pub(crate) fn recv_until_interrupted_or(
        &self,
        interrupt: &crate::stream_interrupt::StreamInterrupt,
        deadline: Option<Instant>,
    ) -> Result<MuxEvent, RecvTimeoutError> {
        let mut state = self.mailbox.state.lock().recover_poison();
        loop {
            if let Some(event) = self.mailbox.take(&mut state) {
                return Ok(event);
            }
            if state.closed {
                return Err(RecvTimeoutError::Disconnected);
            }
            if interrupt.is_fired() {
                return Err(RecvTimeoutError::Timeout);
            }
            state = match deadline {
                None => self.mailbox.changed.wait(state).recover_poison(),
                Some(deadline) => {
                    let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                        return Err(RecvTimeoutError::Timeout);
                    };
                    self.mailbox.changed.wait_timeout(state, remaining).recover_poison().0
                }
            };
        }
    }

    pub fn try_recv(&self) -> Result<MuxEvent, TryRecvError> {
        let mut state = self.mailbox.state.lock().recover_poison();
        if let Some(event) = self.mailbox.take(&mut state) {
            Ok(event)
        } else if state.closed {
            Err(TryRecvError::Disconnected)
        } else {
            Err(TryRecvError::Empty)
        }
    }

    pub fn try_iter(&self) -> impl Iterator<Item = MuxEvent> + '_ {
        std::iter::from_fn(|| self.try_recv().ok())
    }

    pub fn recv_timeout(&self, timeout: Duration) -> Result<MuxEvent, RecvTimeoutError> {
        let started = Instant::now();
        let mut remaining = timeout;
        let mut state = self.mailbox.state.lock().recover_poison();
        loop {
            if let Some(event) = self.mailbox.take(&mut state) {
                return Ok(event);
            }
            if state.closed {
                return Err(RecvTimeoutError::Disconnected);
            }
            let (next, waited) =
                self.mailbox.changed.wait_timeout(state, remaining).recover_poison();
            state = next;
            if waited.timed_out() {
                if let Some(event) = self.mailbox.take(&mut state) {
                    return Ok(event);
                }
                if state.closed {
                    return Err(RecvTimeoutError::Disconnected);
                }
                return Err(RecvTimeoutError::Timeout);
            }
            remaining = timeout.saturating_sub(started.elapsed());
        }
    }
}

#[cfg(test)]
#[path = "event_bus_tests.rs"]
mod tests;
