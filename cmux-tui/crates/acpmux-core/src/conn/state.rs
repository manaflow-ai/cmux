//! One byte budget, including the frame currently being written.
use super::{ConnError, Offer};
use crate::wire::{
    CONNECTION_BUDGET_BYTES, CREDIT_WINDOW_BYTES, Credit, Cursor, Dropped, Frame, FrameKind,
    MAX_FRAME_BYTES, MAX_SUBSCRIPTIONS,
};
use std::collections::{HashMap, VecDeque};
use std::sync::{
    Arc,
    atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
};
use tokio::sync::Notify;

#[derive(Debug, Default)]
pub struct ConnectionMetrics {
    queued: AtomicUsize,
    outside: AtomicUsize,
    notices: AtomicUsize,
    peak_queued: AtomicUsize,
    peak_outside: AtomicUsize,
    unanswered: AtomicUsize,
    peak_unanswered: AtomicUsize,
    failed_replies: AtomicUsize,
    after_end: AtomicUsize,
    ends_forgotten: AtomicUsize,
}
impl ConnectionMetrics {
    pub fn queued_bytes(&self) -> usize {
        self.queued.load(Ordering::Relaxed)
    }
    pub fn outside_budget_bytes(&self) -> usize {
        self.outside.load(Ordering::Relaxed)
    }
    pub fn notices(&self) -> usize {
        self.notices.load(Ordering::Relaxed)
    }
    pub fn peak_queued_bytes(&self) -> usize {
        self.peak_queued.load(Ordering::Relaxed)
    }
    pub fn peak_outside_budget_bytes(&self) -> usize {
        self.peak_outside.load(Ordering::Relaxed)
    }
    /// Chat `page` and `blob` requests taken and not yet answered: at most one.
    pub fn unanswered(&self) -> usize {
        self.unanswered.load(Ordering::Relaxed)
    }
    pub fn peak_unanswered(&self) -> usize {
        self.peak_unanswered.load(Ordering::Relaxed)
    }
    /// Later replies that did not fit the budget; each ended its connection.
    pub fn failed_replies(&self) -> usize {
        self.failed_replies.load(Ordering::Relaxed)
    }
    /// `unsub` and `credit` requests for a sid this connection ended itself, answered with
    /// nothing: the client sent them before it read the end.
    pub fn after_end(&self) -> usize {
        self.after_end.load(Ordering::Relaxed)
    }
    /// Sids the connection ended itself and stopped remembering, the oldest first, once
    /// [`MAX_SUBSCRIPTIONS`] were kept. A late request for one is `unknown_sid` again.
    pub fn ends_forgotten(&self) -> usize {
        self.ends_forgotten.load(Ordering::Relaxed)
    }
}

#[derive(Debug, Default)]
pub struct SubscriptionControl {
    ended: AtomicBool,
    pub(super) write_start: std::sync::Mutex<()>,
    written: AtomicU64,
    known: AtomicBool,
}
impl SubscriptionControl {
    pub fn ended(&self) -> bool {
        self.ended.load(Ordering::Acquire)
    }
    fn end(&self) {
        // Linearize the drop with the first non-blocking write poll. A write
        // that returned Pending has started no frame and can still be freed.
        let _start = self.write_start.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        self.ended.store(true, Ordering::Release);
    }
}
#[derive(Debug)]
pub(super) struct SubscriptionState {
    sid: Arc<str>,
    sent: u64,
    consumed: u64,
    pub cursor: Cursor,
    pub taken: Cursor,
    not_fed: bool,
    pub control: Arc<SubscriptionControl>,
}
#[derive(Debug)]
enum NoticeKind {
    Dropped,
    SourceFailed,
}
#[derive(Debug)]
enum Queued {
    Data(FrameLease),
    Notice { sid: Arc<str>, control: Arc<SubscriptionControl>, held: usize, kind: NoticeKind },
}
#[derive(Debug)]
pub struct FrameLease {
    sid: Option<Arc<str>>,
    pub(super) control: Option<Arc<SubscriptionControl>>,
    cursor: Cursor,
    exact: bool,
    pub(super) header: [u8; 5],
    pub(super) frame: Frame,
    notice: bool,
    outside: usize,
}
impl FrameLease {
    fn from_frame(
        sid: Option<Arc<str>>,
        control: Option<Arc<SubscriptionControl>>,
        cursor: Cursor,
        exact: bool,
        frame: Frame,
        notice: bool,
        outside: usize,
    ) -> Self {
        let body_len = 1usize.saturating_add(frame.payload().len());
        let [b0, b1, b2, b3] = u32::try_from(body_len).unwrap_or(u32::MAX).to_be_bytes();
        let kind = match frame.kind {
            FrameKind::Hello => 1,
            FrameKind::Window => 2,
            FrameKind::Delta => 3,
            FrameKind::Page => 4,
            FrameKind::Blob => 5,
            FrameKind::Ack => 6,
            FrameKind::Dropped => 7,
            FrameKind::Error => 8,
            FrameKind::Request => 9,
            FrameKind::Unknown(kind) => kind,
        };
        Self { sid, control, cursor, exact, header: [b0, b1, b2, b3, kind], frame, notice, outside }
    }
    pub(super) fn ended(&self) -> bool {
        !self.notice && self.control.as_ref().is_some_and(|c| c.ended())
    }
    #[inline]
    pub(super) fn encoded_len(&self) -> usize {
        self.frame.encoded_len()
    }
    #[cfg(test)]
    pub(super) fn raw(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(self.encoded_len());
        out.extend_from_slice(&self.header);
        out.extend_from_slice(self.frame.payload());
        out
    }
}

#[derive(Debug)]
pub struct ConnectionState {
    queue: VecDeque<Queued>,
    pub(super) subscriptions: HashMap<Arc<str>, SubscriptionState>,
    queued_bytes: usize,
    budget: usize,
    notices: usize,
    outside: usize,
    peak_queued: usize,
    peak_outside: usize,
    peak_unanswered: usize,
    pub(super) metrics: Arc<ConnectionMetrics>,
    ended: Vec<Arc<str>>,
    /// The sids this connection ended itself (`dropped`, `source_failed`) that the client has
    /// not unsubscribed or reused, at most [`MAX_SUBSCRIPTIONS`]: a client's `unsub` or `credit`
    /// may be on the wire when the end is queued, and is not an error.
    ended_here: VecDeque<Arc<str>>,
    reserved: usize,
    /// The room a request answered later holds for its reply until the reply is queued.
    held: usize,
    unanswered: usize,
    /// The room a relayed list page holds for its reply, at most its `max_bytes` (decision
    /// 299): apart from a chat's, so neither waits for the other.
    relay_held: usize,
    /// A relayed page is unanswered: another answers `busy` at once.
    relay_waiting: bool,
    /// A later reply did not fit: the connection ends with `ReplyBudget`, as a reply that
    /// does not fit on the request's own turn ends it.
    broken: bool,
    reply_control: Option<Arc<SubscriptionControl>>,
    identity: Option<Vec<u8>>,
    pub(super) wake: Arc<Notify>,
}
impl Default for ConnectionState {
    fn default() -> Self {
        Self::new(CONNECTION_BUDGET_BYTES)
    }
}
impl ConnectionState {
    pub fn new(budget: usize) -> Self {
        Self {
            queue: VecDeque::new(),
            subscriptions: HashMap::new(),
            queued_bytes: 0,
            budget,
            notices: 0,
            outside: 0,
            peak_queued: 0,
            peak_outside: 0,
            peak_unanswered: 0,
            metrics: Arc::new(ConnectionMetrics::default()),
            ended: Vec::new(),
            ended_here: VecDeque::new(),
            reserved: 0,
            held: 0,
            unanswered: 0,
            relay_held: 0,
            relay_waiting: false,
            broken: false,
            reply_control: None,
            identity: None,
            wake: Arc::new(Notify::new()),
        }
    }
    #[inline]
    fn publish_queued(&mut self) {
        self.metrics.queued.store(self.queued_bytes, Ordering::Relaxed);
        if self.queued_bytes > self.peak_queued {
            self.peak_queued = self.queued_bytes;
            self.metrics.peak_queued.store(self.queued_bytes, Ordering::Relaxed);
        }
    }
    fn publish_metrics(&mut self) {
        self.publish_queued();
        self.metrics.outside.store(self.outside, Ordering::Relaxed);
        self.metrics.notices.store(self.notices, Ordering::Relaxed);
        if self.outside > self.peak_outside {
            self.peak_outside = self.outside;
            self.metrics.peak_outside.store(self.outside, Ordering::Relaxed);
        }
        self.metrics.unanswered.store(self.unanswered, Ordering::Relaxed);
        if self.unanswered > self.peak_unanswered {
            self.peak_unanswered = self.unanswered;
            self.metrics.peak_unanswered.store(self.unanswered, Ordering::Relaxed);
        }
    }
    pub fn queued_bytes(&self) -> usize {
        self.queued_bytes
    }
    pub fn subscription_count(&self) -> usize {
        self.subscriptions.len()
    }
    pub fn identity(&self) -> Option<&[u8]> {
        self.identity.as_deref()
    }
    pub(super) fn set_identity(&mut self, identity: Option<&str>) -> Result<(), ConnError> {
        if identity.is_some_and(|identity| identity.len() > 64) {
            return Err(ConnError::IdentityTooLarge);
        }
        self.identity = identity.map(|s| s.as_bytes().to_vec());
        Ok(())
    }
    pub fn subscribe(&mut self, sid: impl Into<String>, cursor: Cursor) -> Result<(), ConnError> {
        self.subscribe_at(sid, Some(cursor))
    }
    pub fn subscribe_at(
        &mut self,
        sid: impl Into<String>,
        cursor: Option<Cursor>,
    ) -> Result<(), ConnError> {
        // Pending notices reserve their old subscription's slot until written,
        // so repeated sub/drop cycles cannot grow the out-of-budget notice queue.
        if self.subscriptions.len().saturating_add(self.notices) >= MAX_SUBSCRIPTIONS {
            return Err(ConnError::TooManySubscriptions);
        }
        let sid = sid.into();
        if !crate::wire::identifier_fits(&sid) {
            return Err(ConnError::IdentifierTooLong);
        }
        if self.subscriptions.contains_key(sid.as_str()) {
            return Err(ConnError::DuplicateSubscription(sid));
        }
        self.ended_here.retain(|ended| ended.as_ref() != sid.as_str());
        let control = Arc::new(SubscriptionControl::default());
        control.known.store(cursor.is_some(), Ordering::Release);
        let cursor = cursor.unwrap_or_default();
        control.written.store(cursor.0, Ordering::Release);
        let sid: Arc<str> = Arc::from(sid);
        self.subscriptions.insert(
            sid.clone(),
            SubscriptionState {
                sid,
                sent: 0,
                consumed: 0,
                cursor,
                taken: cursor,
                not_fed: false,
                control,
            },
        );
        Ok(())
    }
    pub fn control(&self, sid: &str) -> Option<Arc<SubscriptionControl>> {
        self.subscriptions.get(sid).map(|s| s.control.clone())
    }
    pub fn unsubscribe(&mut self, sid: &str) -> bool {
        if let Some(sub) = self.subscriptions.remove(sid) {
            sub.control.end();
            self.remove_queued_for(&sub.control);
            self.publish_queued();
            true
        } else {
            false
        }
    }
    /// A sid this connection ended itself and still keeps.
    pub(super) fn ended_here(&self, sid: &str) -> bool {
        self.ended_here.iter().any(|ended| ended.as_ref() == sid)
    }
    /// The client's `unsub` of a sid this connection ended itself: it is forgotten, and the
    /// request is answered with nothing. False for a sid the connection never ended.
    pub(super) fn unsubscribe_ended(&mut self, sid: &str) -> bool {
        let Some(at) = self.ended_here.iter().position(|ended| ended.as_ref() == sid) else {
            return false;
        };
        self.ended_here.remove(at);
        self.metrics.after_end.fetch_add(1, Ordering::Relaxed);
        true
    }
    /// Returns a cursor only when new credit revives a stopped source. Credit for a sid this
    /// connection ended itself is taken and does nothing.
    pub fn credit(&mut self, credit: Credit) -> Result<Option<Cursor>, ConnError> {
        let Some(sub) = self.subscriptions.get_mut(credit.sid.as_str()) else {
            if self.ended_here(credit.sid.as_str()) {
                self.metrics.after_end.fetch_add(1, Ordering::Relaxed);
                return Ok(None);
            }
            return Err(ConnError::UnknownSubscription(credit.sid));
        };
        // A client may report consumption ahead of a whole socket write. Credit
        // is bounded by frames taken, not by the writer's current progress.
        let consumed = credit.consumed.min(sub.sent).max(sub.consumed);
        let increased = consumed > sub.consumed;
        sub.consumed = consumed;
        if increased && sub.not_fed && sub.sent.saturating_sub(sub.consumed) < CREDIT_WINDOW_BYTES {
            sub.not_fed = false;
            Ok(Some(sub.taken))
        } else {
            Ok(None)
        }
    }
    pub fn offer(&mut self, sid: &str, frame: Frame, cursor: Cursor) -> Offer {
        let Some(control) = self.control(sid) else { return Offer::UnknownSubscription };
        self.offer_from(sid, &control, frame, cursor)
    }
    pub(super) fn offer_from(
        &mut self,
        sid: &str,
        control: &Arc<SubscriptionControl>,
        frame: Frame,
        cursor: Cursor,
    ) -> Offer {
        let Some(sub) =
            self.subscriptions.get_mut(sid).filter(|s| Arc::ptr_eq(&s.control, control))
        else {
            return Offer::UnknownSubscription;
        };
        let bytes = frame.encoded_len();
        if sub.not_fed || sub.sent.saturating_sub(sub.consumed) >= CREDIT_WINDOW_BYTES {
            sub.not_fed = true;
            return Offer::NotFed;
        }
        let own_reply =
            self.reply_control.as_ref().is_some_and(|reply| Arc::ptr_eq(reply, control));
        let reserve = if own_reply { 0 } else { self.reserved }.saturating_add(self.held);
        if self.queued_bytes.saturating_add(reserve).saturating_add(bytes) > self.budget {
            let cursor = self.drop_subscription(sid);
            self.wake.notify_one();
            return Offer::Dropped { sid: sid.to_owned(), cursor };
        }
        sub.sent = sub.sent.saturating_add(bytes as u64);
        let exact = matches!(frame.kind, FrameKind::Window | FrameKind::Delta);
        if exact {
            sub.taken = cursor;
        }
        let lease_sid = sub.sid.clone();
        self.queued_bytes = self.queued_bytes.saturating_add(bytes);
        if own_reply {
            self.reserved = self.reserved.saturating_sub(bytes);
        }
        self.queue.push_back(Queued::Data(FrameLease::from_frame(
            Some(lease_sid),
            Some(control.clone()),
            cursor,
            exact,
            frame,
            false,
            0,
        )));
        self.publish_queued();
        self.wake.notify_one();
        Offer::Taken
    }
    pub(super) fn request_room(&self) -> bool {
        self.queued_bytes
            .saturating_add(self.held)
            .saturating_add(self.relay_held)
            .saturating_add(MAX_FRAME_BYTES)
            <= self.budget
    }
    /// A chat's `page` or `blob` waits for its actor: the room this request reserved moves to
    /// the request and stays held until its reply is queued.
    pub(super) fn hold_reply(&mut self) {
        self.held = self.held.saturating_add(std::mem::take(&mut self.reserved));
        self.unanswered = self.unanswered.saturating_add(1);
        self.publish_metrics();
    }
    /// The source did not take the request: its room is the request's again.
    pub(super) fn unhold_reply(&mut self) {
        self.reserved = std::mem::take(&mut self.held);
        self.unanswered = self.unanswered.saturating_sub(1);
        self.publish_metrics();
    }
    pub(super) fn has_unanswered(&self) -> bool {
        self.unanswered != 0
    }
    pub(super) fn broken(&self) -> bool {
        self.broken
    }
    /// The reply to a request held by [`Self::hold_reply`], by the budget-checked reply path:
    /// it uses the room the request held, and the room is released with it. Offers leave the
    /// held room free, so a reply up to [`MAX_FRAME_BYTES`] always fits; one that does not
    /// is counted and ends the connection.
    pub(super) fn answer_held(&mut self, frame: Frame) -> Result<(), ConnError> {
        self.held = 0;
        self.unanswered = self.unanswered.saturating_sub(1);
        self.queue_later(frame)
    }
    /// A relayed list page takes up to `max_bytes` of the request's room and holds it until its
    /// reply is queued. False while another relayed page is unanswered: it holds nothing.
    pub(super) fn hold_relay(&mut self, max_bytes: usize) -> bool {
        if self.relay_waiting {
            return false;
        }
        let room = max_bytes.min(self.reserved);
        self.reserved = self.reserved.saturating_sub(room);
        self.relay_held = room;
        self.relay_waiting = true;
        true
    }
    /// The source answered the relayed page at once: its room is the request's again.
    pub(super) fn unhold_relay(&mut self) {
        self.reserved = self.reserved.saturating_add(std::mem::take(&mut self.relay_held));
        self.relay_waiting = false;
    }
    /// The reply to a page held by [`Self::hold_relay`], as [`Self::answer_held`] queues one.
    pub(super) fn answer_relay(&mut self, frame: Frame) -> Result<(), ConnError> {
        self.relay_held = 0;
        self.relay_waiting = false;
        self.queue_later(frame)
    }
    fn queue_later(&mut self, frame: Frame) -> Result<(), ConnError> {
        let len = frame.encoded_len();
        let result = if self.queued_bytes.saturating_add(len) > self.budget {
            self.broken = true;
            self.metrics.failed_replies.fetch_add(1, Ordering::Relaxed);
            Err(ConnError::ReplyBudget)
        } else {
            self.queued_bytes = self.queued_bytes.saturating_add(len);
            self.queue.push_back(Queued::Data(FrameLease::from_frame(
                None,
                None,
                Cursor(0),
                false,
                frame,
                false,
                0,
            )));
            Ok(())
        };
        self.publish_metrics();
        self.wake.notify_one();
        result
    }
    /// Ends a subscription as a full queue does: `dropped {sid, cursor}`, and the source's
    /// `end`. A chat whose actor stopped asks it so its subscribers resume.
    pub(super) fn drop_from(&mut self, sid: &str, control: &Arc<SubscriptionControl>) {
        if self.subscriptions.get(sid).is_some_and(|sub| Arc::ptr_eq(&sub.control, control)) {
            self.drop_subscription(sid);
            self.wake.notify_one();
        }
    }
    pub(super) fn reserve_reply(&mut self) -> bool {
        if !self.request_room() {
            return false;
        }
        self.reserved = MAX_FRAME_BYTES;
        true
    }
    pub(super) fn begin_subscription_reply(&mut self, control: Arc<SubscriptionControl>) {
        self.reply_control = Some(control);
    }
    pub(super) fn release_reply(&mut self) {
        self.reserved = 0;
        self.reply_control = None;
    }
    pub fn offer_reply(&mut self, frame: Frame) -> Result<(), ConnError> {
        let len = frame.encoded_len();
        if self.queued_bytes.saturating_add(len) > self.budget {
            return Err(ConnError::ReplyBudget);
        }
        self.queued_bytes = self.queued_bytes.saturating_add(len);
        // A source on another runtime thread may offer before release_reply.
        // The bytes now queued have consumed this much of the request's reserve.
        self.reserved = self.reserved.saturating_sub(len);
        self.queue.push_back(Queued::Data(FrameLease::from_frame(
            None,
            None,
            Cursor(0),
            false,
            frame,
            false,
            0,
        )));
        self.publish_queued();
        self.wake.notify_one();
        Ok(())
    }
    pub(super) fn take_ended(&mut self) -> Vec<Arc<str>> {
        std::mem::take(&mut self.ended)
    }

    pub fn take(&mut self) -> Option<FrameLease> {
        match self.queue.pop_front()? {
            Queued::Data(lease) => Some(lease),
            Queued::Notice { sid, control, held, kind } => {
                // The previous in-flight frame has finished by now, including
                // a frame that was partly written when this subscription ended.
                let cursor = control
                    .known
                    .load(Ordering::Acquire)
                    .then(|| Cursor(control.written.load(Ordering::Acquire)));
                let frame = notice_frame(&sid, cursor, &kind).ok()?;
                Some(FrameLease::from_frame(
                    Some(sid),
                    Some(control),
                    cursor.unwrap_or_default(),
                    false,
                    frame,
                    true,
                    held,
                ))
            }
        }
    }
    pub fn written(&mut self, lease: &FrameLease) {
        if lease.notice {
            self.notices = self.notices.saturating_sub(1);
            self.outside = self.outside.saturating_sub(lease.outside);
            self.publish_metrics();
        } else {
            self.queued_bytes = self.queued_bytes.saturating_sub(lease.encoded_len());
            if lease.exact
                && let Some(control) = &lease.control
            {
                control.written.store(lease.cursor.0, Ordering::Release);
                control.known.store(true, Ordering::Release);
            }
            if lease.exact
                && let Some(sid) = &lease.sid
                && let Some(sub) = self.subscriptions.get_mut(sid.as_ref())
                && lease.control.as_ref().is_some_and(|c| Arc::ptr_eq(c, &sub.control))
            {
                sub.cursor = lease.cursor;
            }
            self.publish_queued();
        }
    }
    pub(super) fn abandon(&mut self, lease: &FrameLease) {
        self.queued_bytes = self.queued_bytes.saturating_sub(lease.encoded_len());
        self.publish_queued();
    }

    pub(super) fn fail_from(&mut self, sid: &str, control: &Arc<SubscriptionControl>) {
        if self.subscriptions.get(sid).is_some_and(|sub| Arc::ptr_eq(&sub.control, control)) {
            self.end_with_notice(sid, NoticeKind::SourceFailed);
            self.wake.notify_one();
        }
    }
    fn drop_subscription(&mut self, sid: &str) -> Cursor {
        self.end_with_notice(sid, NoticeKind::Dropped)
    }
    fn end_with_notice(&mut self, sid: &str, kind: NoticeKind) -> Cursor {
        let Some(sub) = self.subscriptions.remove(sid) else { return Cursor(0) };
        sub.control.end();
        self.remove_queued_for(&sub.control);
        let cursor = Cursor(sub.control.written.load(Ordering::Acquire));
        self.notices = self.notices.saturating_add(1);
        self.ended.push(sub.sid.clone());
        if self.ended_here.len() == MAX_SUBSCRIPTIONS {
            self.ended_here.pop_front();
            self.metrics.ends_forgotten.fetch_add(1, Ordering::Relaxed);
        }
        self.ended_here.push_back(sub.sid.clone());
        let held =
            notice_frame(&sub.sid, Some(Cursor(u64::MAX)), &kind).map_or(0, |f| f.encoded_len());
        self.outside = self.outside.saturating_add(held);
        self.queue.push_back(Queued::Notice { sid: sub.sid, control: sub.control, held, kind });
        self.publish_metrics();
        cursor
    }
    fn remove_queued_for(&mut self, control: &Arc<SubscriptionControl>) {
        self.queue.retain(|queued| {
            if let Queued::Data(lease) = queued
                && lease.control.as_ref().is_some_and(|c| Arc::ptr_eq(c, control))
            {
                self.queued_bytes = self.queued_bytes.saturating_sub(lease.encoded_len());
                false
            } else {
                true
            }
        });
    }
}

impl Drop for ConnectionState {
    fn drop(&mut self) {
        self.metrics.queued.store(0, Ordering::Relaxed);
        self.metrics.outside.store(0, Ordering::Relaxed);
        self.metrics.notices.store(0, Ordering::Relaxed);
    }
}

fn notice_frame(
    sid: &str,
    cursor: Option<Cursor>,
    kind: &NoticeKind,
) -> Result<Frame, crate::wire::FrameError> {
    match kind {
        NoticeKind::Dropped => {
            Frame::json(FrameKind::Dropped, &Dropped { sid: sid.to_owned(), cursor })
        }
        NoticeKind::SourceFailed => Frame::json(
            FrameKind::Error,
            &serde_json::json!({
                "method": "sub", "sid": sid, "code": "source_failed",
            }),
        ),
    }
}
