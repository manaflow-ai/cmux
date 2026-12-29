//! Optional Ratatui wrapper for a cmux [`SidebarView`].
//!
//! This crate owns a typed attachment stream on a worker thread, moves updates
//! through a bounded queue, renders the latest frame, and forwards Crossterm
//! input through the resource API. Dropping [`SidebarRuntime`] cancels only its
//! stream lease; it never deletes or disables the sidebar view.

use cmux::{
    ColorHex, Document, Error, RenderCursor, RenderPatch, RenderRow, RenderRun, RenderScroll,
    RenderSnapshot, Result, SidebarInputOptions, SidebarView, SidebarViewItem, SidebarViewStream,
    Size, StreamEnd,
};
use crossterm::event::{
    Event, KeyCode, KeyEvent, KeyEventKind, KeyModifiers, MediaKeyCode, ModifierKeyCode,
    MouseButton, MouseEvent, MouseEventKind,
};
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Paragraph, Widget, Wrap};
use serde_json::{Value, json};
use std::borrow::Cow;
use std::sync::mpsc::{self, Receiver, SyncSender, TryRecvError, TrySendError};
use std::thread::{self, JoinHandle};

/// Runtime limits and initial rendering state.
#[derive(Clone, Debug)]
pub struct SidebarConfig {
    pub queue_capacity: usize,
    pub initial_columns: Option<u16>,
    pub initial_rows: Option<u16>,
    pub fallback_title: String,
}

impl Default for SidebarConfig {
    fn default() -> Self {
        Self {
            queue_capacity: 64,
            initial_columns: None,
            initial_rows: None,
            fallback_title: "cmux".to_string(),
        }
    }
}

/// Latest renderable sidebar state.
#[derive(Clone, Debug, PartialEq)]
pub struct SidebarModel {
    pub title: String,
    pub size: Option<Size>,
    pub cursor: Option<RenderCursor>,
    pub default_fg: Option<ColorHex>,
    pub default_bg: Option<ColorHex>,
    pub scrollback_rows: u32,
    pub rows: Vec<RenderRow>,
    pub scroll: Option<RenderScroll>,
    pub status: Option<String>,
    pub error: Option<String>,
    pub unknown_events: u64,
    pub last_unknown: Option<UnknownSidebarEvent>,
}

/// Preserved payload for a future sidebar event unknown to this SDK version.
#[derive(Clone, Debug, PartialEq)]
pub struct UnknownSidebarEvent {
    pub kind: String,
    pub raw: Document,
}

impl SidebarModel {
    pub fn new(title: impl Into<String>) -> Self {
        Self {
            title: title.into(),
            size: None,
            cursor: None,
            default_fg: None,
            default_bg: None,
            scrollback_rows: 0,
            rows: Vec::new(),
            scroll: None,
            status: None,
            error: None,
            unknown_events: 0,
            last_unknown: None,
        }
    }

    /// Reconciles one typed attachment item into the latest renderable frame.
    ///
    /// Applications that own stream recovery can use this reducer without
    /// using [`SidebarRuntime`].
    pub fn apply_item(&mut self, item: SidebarViewItem) {
        match item {
            SidebarViewItem::Snapshot { render, .. } => {
                self.apply_snapshot(render);
                self.error = None;
            }
            SidebarViewItem::Patch { render, .. } => {
                self.apply_patch(render);
                self.error = None;
            }
            SidebarViewItem::Scroll { scroll, .. } => {
                self.scroll = Some(scroll);
            }
            SidebarViewItem::Unknown { kind, raw } => {
                self.status = Some(format!("unknown event: {kind}"));
                self.unknown_events = self.unknown_events.saturating_add(1);
                self.last_unknown = Some(UnknownSidebarEvent { kind, raw });
            }
        }
    }

    fn apply_snapshot(&mut self, snapshot: RenderSnapshot) {
        self.size = Some(snapshot.size);
        self.cursor = Some(snapshot.cursor);
        self.default_fg = Some(snapshot.default_fg);
        self.default_bg = Some(snapshot.default_bg);
        self.scrollback_rows = snapshot.scrollback_rows;
        self.rows = snapshot.rows;
        if !self.rows.is_sorted_by_key(|row| row.row) {
            self.rows.sort_by_key(|row| row.row);
        }
    }

    fn apply_patch(&mut self, patch: RenderPatch) {
        self.cursor = Some(patch.cursor);
        if let Some(size) = patch.size {
            self.size = Some(size);
        }
        if let Some(default_fg) = patch.default_fg {
            self.default_fg = Some(default_fg);
        }
        if let Some(default_bg) = patch.default_bg {
            self.default_bg = Some(default_bg);
        }
        if let Some(scrollback_rows) = patch.scrollback_rows {
            self.scrollback_rows = scrollback_rows;
        }
        if patch.full_reset {
            self.rows = patch.rows;
            if !self.rows.is_sorted_by_key(|row| row.row) {
                self.rows.sort_by_key(|row| row.row);
            }
        } else {
            for row in patch.rows {
                match self.rows.binary_search_by_key(&row.row, |current| current.row) {
                    Ok(index) => {
                        if let Some(slot) = self.rows.get_mut(index) {
                            *slot = row;
                        }
                    }
                    Err(index) => self.rows.insert(index, row),
                }
            }
        }
    }
}

enum WorkerUpdate {
    Item(Box<SidebarViewItem>),
}

enum WorkerLifecycle {
    Failed(String),
    Ended(StreamEnd),
    QueueOverflow,
}

/// Typed state for the current attachment lease.
#[derive(Clone, Debug, PartialEq)]
pub enum SidebarRuntimeState {
    Attached,
    Ended(StreamEnd),
    QueueOverflow,
    Failed(String),
}

/// Live sidebar stream, input forwarder, and Ratatui model.
pub struct SidebarRuntime {
    view: SidebarView,
    receiver: Receiver<WorkerUpdate>,
    lifecycle: Receiver<WorkerLifecycle>,
    model: SidebarModel,
    cancellation: cmux::StreamCancellation,
    state: SidebarRuntimeState,
    queue_capacity: usize,
    worker: Option<JoinHandle<()>>,
}

impl SidebarRuntime {
    pub fn start(view: SidebarView, config: SidebarConfig) -> Result<Self> {
        if config.queue_capacity == 0 {
            return Err(Error::InvalidArgument(
                "sidebar queue_capacity must be greater than zero".to_string(),
            ));
        }
        if config.initial_columns.is_some() != config.initial_rows.is_some() {
            return Err(Error::InvalidArgument(
                "initial_columns and initial_rows must be set together".to_string(),
            ));
        }
        if let Some((columns, rows)) = config.initial_columns.zip(config.initial_rows) {
            view.resize(Size::new(columns, rows)?)?;
        }
        let (receiver, lifecycle, cancellation, worker) =
            spawn_stream_worker(&view, config.queue_capacity)?;
        Ok(Self {
            view,
            receiver,
            lifecycle,
            model: SidebarModel::new(config.fallback_title),
            cancellation,
            state: SidebarRuntimeState::Attached,
            queue_capacity: config.queue_capacity,
            worker: Some(worker),
        })
    }

    pub fn view(&self) -> &SidebarView {
        &self.view
    }

    pub fn model(&self) -> &SidebarModel {
        &self.model
    }

    pub fn state(&self) -> &SidebarRuntimeState {
        &self.state
    }

    /// Drains currently queued updates without blocking.
    pub fn poll_updates(&mut self) -> usize {
        let mut applied = 0usize;
        while let Ok(WorkerUpdate::Item(item)) = self.receiver.try_recv() {
            self.model.apply_item(*item);
            applied = applied.saturating_add(1);
        }
        loop {
            match self.lifecycle.try_recv() {
                Ok(WorkerLifecycle::Ended(end)) => {
                    self.model.status = Some(format!("ended: {:?}", end.reason).to_lowercase());
                    self.model.error = end.error.as_ref().map(|error| error.message.clone());
                    self.state = SidebarRuntimeState::Ended(end);
                    applied = applied.saturating_add(1);
                }
                Ok(WorkerLifecycle::Failed(error)) => {
                    self.model.error = Some(error.clone());
                    self.state = SidebarRuntimeState::Failed(error);
                    applied = applied.saturating_add(1);
                }
                Ok(WorkerLifecycle::QueueOverflow) => {
                    self.model.error = Some(
                        "sidebar update queue overflowed; reopen the attachment to recover"
                            .to_string(),
                    );
                    self.state = SidebarRuntimeState::QueueOverflow;
                    applied = applied.saturating_add(1);
                }
                Err(TryRecvError::Empty | TryRecvError::Disconnected) => break,
            }
        }
        applied
    }

    pub fn widget(&self) -> SidebarWidget<'_> {
        SidebarWidget::new(&self.model)
    }

    pub fn resize(&self, columns: u16, rows: u16) -> Result<()> {
        self.view.resize(Size::new(columns, rows)?).map(|_| ())
    }

    /// Forwards one Crossterm event. Returns `false` for unsupported events.
    pub fn handle_event(&self, event: &Event) -> Result<bool> {
        match event {
            Event::Resize(columns, rows) => {
                self.resize(*columns, *rows)?;
                Ok(true)
            }
            _ => {
                let Some(data) = encode_event_bytes(event)? else {
                    return Ok(false);
                };
                self.view.input(SidebarInputOptions { data }).map(|_| true)
            }
        }
    }

    /// Opens a fresh attachment after a terminal end or local queue overflow.
    ///
    /// The latest frame is retained until the new stream supplies a snapshot.
    pub fn reattach(&mut self) -> Result<()> {
        if matches!(self.state, SidebarRuntimeState::Attached) {
            return Err(Error::InvalidArgument("sidebar attachment is still active".to_string()));
        }
        if let Some(worker) = self.worker.take() {
            worker.join().map_err(|_| Error::Connection("sidebar worker panicked".to_string()))?;
        }
        let (receiver, lifecycle, cancellation, worker) =
            spawn_stream_worker(&self.view, self.queue_capacity)?;
        self.receiver = receiver;
        self.lifecycle = lifecycle;
        self.cancellation = cancellation;
        self.worker = Some(worker);
        self.state = SidebarRuntimeState::Attached;
        self.model.status = None;
        self.model.error = None;
        Ok(())
    }

    /// Cancels the attachment and waits for the worker to stop.
    pub fn shutdown(mut self) -> Result<()> {
        if matches!(self.state, SidebarRuntimeState::Attached) {
            self.cancellation.cancel()?;
        }
        if let Some(worker) = self.worker.take() {
            worker.join().map_err(|_| Error::Connection("sidebar worker panicked".to_string()))?;
        }
        self.poll_updates();
        Ok(())
    }
}

impl Drop for SidebarRuntime {
    fn drop(&mut self) {
        if matches!(self.state, SidebarRuntimeState::Attached) {
            let _ = self.cancellation.cancel();
        }
        // A blocking join in Drop could stall terminal teardown if a peer is
        // unresponsive. Dropping JoinHandle detaches the already-canceled
        // worker; explicit shutdown waits and reports errors.
        self.worker.take();
    }
}

type SpawnedWorker =
    (Receiver<WorkerUpdate>, Receiver<WorkerLifecycle>, cmux::StreamCancellation, JoinHandle<()>);

fn spawn_stream_worker(view: &SidebarView, queue_capacity: usize) -> Result<SpawnedWorker> {
    let stream = view.attach()?;
    let cancellation = stream.cancellation();
    let (sender, receiver) = mpsc::sync_channel(queue_capacity);
    let (lifecycle_sender, lifecycle) = mpsc::channel();
    let worker = thread::Builder::new()
        .name("cmux-sidebar-stream".to_string())
        .spawn(move || stream_worker(stream, sender, lifecycle_sender))
        .map_err(|error| Error::Connection(format!("cannot start sidebar worker: {error}")))?;
    Ok((receiver, lifecycle, cancellation, worker))
}

fn stream_worker(
    mut stream: SidebarViewStream,
    sender: SyncSender<WorkerUpdate>,
    lifecycle: mpsc::Sender<WorkerLifecycle>,
) {
    loop {
        let update = match stream.recv() {
            Ok(Some(item)) => WorkerUpdate::Item(Box::new(item.value)),
            Ok(None) => {
                let event = stream.end().cloned().map_or_else(
                    || {
                        WorkerLifecycle::Failed(
                            "sidebar attachment ended without stream_end metadata".to_string(),
                        )
                    },
                    WorkerLifecycle::Ended,
                );
                let _ = lifecycle.send(event);
                return;
            }
            Err(error) => {
                let event = stream.end().cloned().map_or_else(
                    || WorkerLifecycle::Failed(error.to_string()),
                    WorkerLifecycle::Ended,
                );
                let _ = lifecycle.send(event);
                return;
            }
        };
        match sender.try_send(update) {
            Ok(()) => {}
            Err(TrySendError::Full(_)) => {
                match stream.cancel() {
                    Ok(()) => {
                        let _ = lifecycle.send(WorkerLifecycle::QueueOverflow);
                    }
                    Err(error) => {
                        let _ = lifecycle.send(WorkerLifecycle::Failed(error.to_string()));
                    }
                }
                return;
            }
            Err(TrySendError::Disconnected(_)) => {
                let _ = stream.cancel();
                return;
            }
        }
    }
}

/// Borrowed Ratatui widget for the latest [`SidebarModel`].
pub struct SidebarWidget<'a> {
    model: &'a SidebarModel,
    block: Option<Block<'a>>,
    footer: Vec<Line<'a>>,
}

impl<'a> SidebarWidget<'a> {
    pub fn new(model: &'a SidebarModel) -> Self {
        Self {
            model,
            block: Some(Block::default().borders(Borders::ALL).title(model.title.as_str())),
            footer: Vec::new(),
        }
    }

    /// Replaces the default titled border with an application-owned block.
    pub fn block(mut self, block: Block<'a>) -> Self {
        self.block = Some(block);
        self
    }

    /// Renders only the sidebar contents for composition inside an outer widget.
    pub fn without_block(mut self) -> Self {
        self.block = None;
        self
    }

    /// Appends an application-owned status or control line after cmux content.
    pub fn footer(mut self, line: impl Into<Line<'a>>) -> Self {
        self.footer.push(line.into());
        self
    }
}

impl Widget for SidebarWidget<'_> {
    fn render(self, area: Rect, buffer: &mut Buffer) {
        let row_count =
            self.model.size.map_or_else(|| self.model.rows.len(), |size| usize::from(size.rows));
        let mut lines =
            Vec::with_capacity(row_count.saturating_add(self.footer.len()).saturating_add(2));
        let mut rows_iter = self.model.rows.iter().peekable();
        for row_idx in 0..row_count {
            while rows_iter.peek().is_some_and(|candidate| usize::from(candidate.row) < row_idx) {
                rows_iter.next();
            }
            if let Some(row) = rows_iter.next_if(|candidate| usize::from(candidate.row) == row_idx)
            {
                lines.push(render_row(row, self.model));
            } else {
                lines.push(Line::from(""));
            }
        }
        if let Some(status) = self.model.status.as_deref() {
            lines.push(Line::from(Span::styled(status, Style::default().fg(Color::DarkGray))));
        }
        if let Some(error) = self.model.error.as_deref() {
            lines.push(Line::from(Span::styled(error, Style::default().fg(Color::Red))));
        }
        lines.extend(self.footer);
        let paragraph = Paragraph::new(lines).wrap(Wrap { trim: false });
        match self.block {
            Some(block) => paragraph.block(block).render(area, buffer),
            None => paragraph.render(area, buffer),
        }
    }
}

fn render_row<'a>(row: &'a RenderRow, model: &'a SidebarModel) -> Line<'a> {
    Line::from(
        row.runs
            .iter()
            .map(|run| Span::styled(run.text.as_str(), render_style(run, model)))
            .collect::<Vec<_>>(),
    )
}

fn render_style(run: &RenderRun, model: &SidebarModel) -> Style {
    let mut style = Style::default();
    if let Some(color) = run.fg.as_ref().or(model.default_fg.as_ref()) {
        style = style.fg(ratatui_color(color));
    }
    if let Some(color) = run.bg.as_ref().or(model.default_bg.as_ref()) {
        style = style.bg(ratatui_color(color));
    }
    let mut modifiers = Modifier::empty();
    for (attribute, modifier) in [
        (RenderRun::ATTR_BOLD, Modifier::BOLD),
        (RenderRun::ATTR_ITALIC, Modifier::ITALIC),
        (RenderRun::ATTR_STRIKETHROUGH, Modifier::CROSSED_OUT),
        (RenderRun::ATTR_INVERSE, Modifier::REVERSED),
        (RenderRun::ATTR_FAINT, Modifier::DIM),
        (RenderRun::ATTR_INVISIBLE, Modifier::HIDDEN),
        (RenderRun::ATTR_BLINK, Modifier::SLOW_BLINK),
    ] {
        if run.has_attr(attribute) {
            modifiers |= modifier;
        }
    }
    if run.underline.is_some() {
        modifiers |= Modifier::UNDERLINED;
    }
    style.add_modifier(modifiers)
}

#[inline]
fn hex_nibble(byte: u8) -> u8 {
    match byte {
        b'0'..=b'9' => byte.wrapping_sub(b'0'),
        b'a'..=b'f' => byte.wrapping_sub(b'a').wrapping_add(10),
        b'A'..=b'F' => byte.wrapping_sub(b'A').wrapping_add(10),
        _ => 0,
    }
}

#[inline]
fn hex_pair(hi: u8, lo: u8) -> u8 {
    (hex_nibble(hi) << 4) | hex_nibble(lo)
}

fn ratatui_color(color: &ColorHex) -> Color {
    match *color.as_str().as_bytes() {
        [b'#', r1, r2, g1, g2, b1, b2] => {
            Color::Rgb(hex_pair(r1, r2), hex_pair(g1, g2), hex_pair(b1, b2))
        }
        _ => Color::Reset,
    }
}

/// Converts supported Crossterm events to stable sidebar input records.
#[allow(unreachable_patterns)]
pub fn encode_event(event: &Event) -> Option<Value> {
    match event {
        Event::Key(key) => Some(encode_key(*key)),
        Event::Mouse(mouse) => Some(encode_mouse(*mouse)),
        Event::Paste(text) => Some(json!({"kind": "paste", "text": text})),
        Event::FocusGained => Some(json!({"kind": "focus", "focused": true})),
        Event::FocusLost => Some(json!({"kind": "focus", "focused": false})),
        Event::Resize(_, _) => None,
        // cmux's application workspace carries a private Crossterm extension.
        // Public consumers use upstream Crossterm, so unknown future variants
        // remain unsupported instead of entering this crate's API.
        _ => None,
    }
}

/// Direct zero-DOM JSON encoding for [`SidebarRuntime::handle_event`],
/// matching `serde_json::to_vec(&encode_event(event))` byte-for-byte in structure.
#[allow(unreachable_patterns)]
fn encode_event_bytes(event: &Event) -> Result<Option<Vec<u8>>> {
    let mut out = Vec::with_capacity(96);
    match event {
        Event::Key(key) => {
            let mut char_buf = [0u8; 4];
            let mut fn_buf = [0u8; 4];
            let code = key_code_str(key.code, &mut char_buf, &mut fn_buf);
            out.extend_from_slice(br#"{"code":"#);
            serde_json::to_writer(&mut out, code)
                .map_err(|error| Error::Decode(error.to_string()))?;
            out.extend_from_slice(br#","event":""#);
            out.extend_from_slice(key_kind_str(key.kind).as_bytes());
            out.extend_from_slice(br#"","kind":"key","modifiers":"#);
            write_modifiers_json(&mut out, key.modifiers);
            out.push(b'}');
            Ok(Some(out))
        }
        Event::Mouse(mouse) => {
            let (action, button) = mouse_action_button(mouse.kind);
            out.extend_from_slice(br#"{"action":""#);
            out.extend_from_slice(action.as_bytes());
            out.extend_from_slice(br#"","button":"#);
            match button {
                Some(name) => {
                    out.push(b'"');
                    out.extend_from_slice(name.as_bytes());
                    out.push(b'"');
                }
                None => out.extend_from_slice(b"null"),
            }
            out.extend_from_slice(br#","column":"#);
            push_u16(&mut out, mouse.column);
            out.extend_from_slice(br#","kind":"mouse","modifiers":"#);
            write_modifiers_json(&mut out, mouse.modifiers);
            out.extend_from_slice(br#","row":"#);
            push_u16(&mut out, mouse.row);
            out.push(b'}');
            Ok(Some(out))
        }
        Event::Paste(text) => {
            out.reserve(text.len().saturating_add(32));
            out.extend_from_slice(br#"{"kind":"paste","text":"#);
            serde_json::to_writer(&mut out, text)
                .map_err(|error| Error::Decode(error.to_string()))?;
            out.push(b'}');
            Ok(Some(out))
        }
        Event::FocusGained => Ok(Some(br#"{"focused":true,"kind":"focus"}"#.to_vec())),
        Event::FocusLost => Ok(Some(br#"{"focused":false,"kind":"focus"}"#.to_vec())),
        Event::Resize(_, _) => Ok(None),
        _ => Ok(None),
    }
}

fn push_u16(out: &mut Vec<u8>, value: u16) {
    use std::io::Write as _;
    let _ = write!(out, "{value}");
}

fn write_modifiers_json(out: &mut Vec<u8>, mods: KeyModifiers) {
    out.push(b'[');
    let mut first = true;
    for (flag, name) in MODIFIER_NAMES {
        if mods.contains(flag) {
            if !first {
                out.push(b',');
            }
            first = false;
            out.push(b'"');
            out.extend_from_slice(name.as_bytes());
            out.push(b'"');
        }
    }
    out.push(b']');
}

fn key_kind_str(kind: KeyEventKind) -> &'static str {
    match kind {
        KeyEventKind::Press => "press",
        KeyEventKind::Repeat => "repeat",
        KeyEventKind::Release => "release",
    }
}

fn key_code_str<'a>(code: KeyCode, char_buf: &'a mut [u8; 4], fn_buf: &'a mut [u8; 4]) -> &'a str {
    match code {
        KeyCode::Backspace => "backspace",
        KeyCode::Enter => "enter",
        KeyCode::Left => "left",
        KeyCode::Right => "right",
        KeyCode::Up => "up",
        KeyCode::Down => "down",
        KeyCode::Home => "home",
        KeyCode::End => "end",
        KeyCode::PageUp => "page_up",
        KeyCode::PageDown => "page_down",
        KeyCode::Tab => "tab",
        KeyCode::BackTab => "back_tab",
        KeyCode::Delete => "delete",
        KeyCode::Insert => "insert",
        KeyCode::F(number) => {
            let (bytes, len) = if number >= 100 {
                let hundreds = number.wrapping_div(100);
                let tens = number.wrapping_div(10).wrapping_rem(10);
                let ones = number.wrapping_rem(10);
                (
                    [
                        b'f',
                        b'0'.wrapping_add(hundreds),
                        b'0'.wrapping_add(tens),
                        b'0'.wrapping_add(ones),
                    ],
                    4,
                )
            } else if number >= 10 {
                let tens = number.wrapping_div(10);
                let ones = number.wrapping_rem(10);
                ([b'f', b'0'.wrapping_add(tens), b'0'.wrapping_add(ones), 0], 3)
            } else {
                ([b'f', b'0'.wrapping_add(number), 0, 0], 2)
            };
            *fn_buf = bytes;
            std::str::from_utf8(fn_buf.get(..len).unwrap_or(&[])).unwrap_or("")
        }
        KeyCode::Char(character) => character.encode_utf8(char_buf),
        KeyCode::Null => "null",
        KeyCode::Esc => "escape",
        KeyCode::CapsLock => "caps_lock",
        KeyCode::ScrollLock => "scroll_lock",
        KeyCode::NumLock => "num_lock",
        KeyCode::PrintScreen => "print_screen",
        KeyCode::Pause => "pause",
        KeyCode::Menu => "menu",
        KeyCode::KeypadBegin => "keypad_begin",
        KeyCode::Media(media) => media_key(media),
        KeyCode::Modifier(modifier) => modifier_key(modifier),
    }
}

fn encode_key(key: KeyEvent) -> Value {
    let mut char_buf = [0u8; 4];
    let mut fn_buf = [0u8; 4];
    let code: Cow<'_, str> = Cow::Borrowed(key_code_str(key.code, &mut char_buf, &mut fn_buf));
    json!({
        "kind": "key",
        "code": code,
        "modifiers": modifiers(key.modifiers),
        "event": key_kind_str(key.kind),
    })
}

fn media_key(key: MediaKeyCode) -> &'static str {
    match key {
        MediaKeyCode::Play => "media_play",
        MediaKeyCode::Pause => "media_pause",
        MediaKeyCode::PlayPause => "media_play_pause",
        MediaKeyCode::Reverse => "media_reverse",
        MediaKeyCode::Stop => "media_stop",
        MediaKeyCode::FastForward => "media_fast_forward",
        MediaKeyCode::Rewind => "media_rewind",
        MediaKeyCode::TrackNext => "media_track_next",
        MediaKeyCode::TrackPrevious => "media_track_previous",
        MediaKeyCode::Record => "media_record",
        MediaKeyCode::LowerVolume => "media_volume_down",
        MediaKeyCode::RaiseVolume => "media_volume_up",
        MediaKeyCode::MuteVolume => "media_mute",
    }
}

fn modifier_key(key: ModifierKeyCode) -> &'static str {
    match key {
        ModifierKeyCode::LeftShift => "left_shift",
        ModifierKeyCode::LeftControl => "left_control",
        ModifierKeyCode::LeftAlt => "left_alt",
        ModifierKeyCode::LeftSuper => "left_super",
        ModifierKeyCode::LeftHyper => "left_hyper",
        ModifierKeyCode::LeftMeta => "left_meta",
        ModifierKeyCode::RightShift => "right_shift",
        ModifierKeyCode::RightControl => "right_control",
        ModifierKeyCode::RightAlt => "right_alt",
        ModifierKeyCode::RightSuper => "right_super",
        ModifierKeyCode::RightHyper => "right_hyper",
        ModifierKeyCode::RightMeta => "right_meta",
        ModifierKeyCode::IsoLevel3Shift => "iso_level3_shift",
        ModifierKeyCode::IsoLevel5Shift => "iso_level5_shift",
    }
}

const MODIFIER_NAMES: [(KeyModifiers, &str); 6] = [
    (KeyModifiers::SHIFT, "shift"),
    (KeyModifiers::CONTROL, "control"),
    (KeyModifiers::ALT, "alt"),
    (KeyModifiers::SUPER, "super"),
    (KeyModifiers::HYPER, "hyper"),
    (KeyModifiers::META, "meta"),
];

fn modifiers(modifiers: KeyModifiers) -> Vec<&'static str> {
    MODIFIER_NAMES
        .into_iter()
        .filter_map(|(flag, name)| modifiers.contains(flag).then_some(name))
        .collect()
}

fn mouse_action_button(kind: MouseEventKind) -> (&'static str, Option<&'static str>) {
    match kind {
        MouseEventKind::Down(button) => ("down", Some(mouse_button(button))),
        MouseEventKind::Up(button) => ("up", Some(mouse_button(button))),
        MouseEventKind::Drag(button) => ("drag", Some(mouse_button(button))),
        MouseEventKind::Moved => ("move", None),
        MouseEventKind::ScrollDown => ("scroll_down", None),
        MouseEventKind::ScrollUp => ("scroll_up", None),
        MouseEventKind::ScrollLeft => ("scroll_left", None),
        MouseEventKind::ScrollRight => ("scroll_right", None),
    }
}

fn encode_mouse(mouse: MouseEvent) -> Value {
    let (action, button) = mouse_action_button(mouse.kind);
    json!({
        "kind": "mouse",
        "action": action,
        "button": button,
        "column": mouse.column,
        "row": mouse.row,
        "modifiers": modifiers(mouse.modifiers),
    })
}

fn mouse_button(button: MouseButton) -> &'static str {
    match button {
        MouseButton::Left => "left",
        MouseButton::Right => "right",
        MouseButton::Middle => "middle",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crossterm::event::{KeyEventState, MouseButton};

    #[test]
    fn encode_event_bytes_matches_encode_event_across_all_variants() {
        let events = vec![
            Event::Key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE)),
            Event::Key(KeyEvent::new(
                KeyCode::Char('a'),
                KeyModifiers::CONTROL | KeyModifiers::SHIFT,
            )),
            Event::Key(KeyEvent::new(KeyCode::Char('"'), KeyModifiers::ALT)),
            Event::Key(KeyEvent::new(KeyCode::Char('中'), KeyModifiers::META)),
            Event::Key(KeyEvent::new(KeyCode::F(1), KeyModifiers::NONE)),
            Event::Key(KeyEvent::new(KeyCode::F(12), KeyModifiers::SUPER)),
            Event::Key(KeyEvent::new(KeyCode::F(128), KeyModifiers::HYPER)),
            Event::Key(KeyEvent {
                code: KeyCode::BackTab,
                modifiers: KeyModifiers::SHIFT,
                kind: KeyEventKind::Repeat,
                state: KeyEventState::NONE,
            }),
            Event::Key(KeyEvent {
                code: KeyCode::Media(MediaKeyCode::PlayPause),
                modifiers: KeyModifiers::NONE,
                kind: KeyEventKind::Release,
                state: KeyEventState::NONE,
            }),
            Event::Mouse(MouseEvent {
                kind: MouseEventKind::Down(MouseButton::Left),
                column: 0,
                row: 65535,
                modifiers: KeyModifiers::CONTROL,
            }),
            Event::Mouse(MouseEvent {
                kind: MouseEventKind::Moved,
                column: 42,
                row: 19,
                modifiers: KeyModifiers::NONE,
            }),
            Event::Mouse(MouseEvent {
                kind: MouseEventKind::ScrollDown,
                column: 7,
                row: 3,
                modifiers: KeyModifiers::SHIFT | KeyModifiers::ALT,
            }),
            Event::Paste("hello \"world\"\nline2".to_string()),
            Event::FocusGained,
            Event::FocusLost,
            Event::Resize(80, 24),
        ];

        for event in &events {
            let expected = encode_event(event);
            let actual_bytes = encode_event_bytes(event).unwrap();
            match (expected, actual_bytes) {
                (None, None) => {}
                (Some(expected_val), Some(bytes)) => {
                    let expected_bytes = serde_json::to_vec(&expected_val).unwrap();
                    assert_eq!(bytes, expected_bytes, "exact byte parity mismatch for {event:?}");
                }
                (exp, act) => panic!("presence mismatch for {event:?}: {exp:?} vs {act:?}"),
            }
        }
    }

    #[test]
    fn ratatui_color_decodes_hex_without_panicking() {
        let c1 = ColorHex::parse("#1a2b3c").unwrap();
        assert_eq!(ratatui_color(&c1), Color::Rgb(0x1a, 0x2b, 0x3c));
        let c2 = ColorHex::parse("#00ff80").unwrap();
        assert_eq!(ratatui_color(&c2), Color::Rgb(0x00, 0xff, 0x80));
    }

    #[test]
    fn widget_render_handles_sparse_and_unsorted_snapshot_rows() {
        let mut model = SidebarModel::new("sidebar");
        let snapshot = RenderSnapshot {
            size: Size::new(20, 4).unwrap(),
            cursor: RenderCursor {
                x: 0,
                y: 0,
                style: cmux::RenderCursorStyle::Block,
                blink: false,
                visible: false,
                color: None,
            },
            default_fg: ColorHex::parse("#ffffff").unwrap(),
            default_bg: ColorHex::parse("#000000").unwrap(),
            scrollback_rows: 0,
            rows: vec![
                RenderRow {
                    row: 2,
                    runs: vec![RenderRun {
                        text: "row2".to_string(),
                        fg: None,
                        bg: None,
                        attrs: RenderRun::ATTR_BOLD,
                        underline: None,
                        width_hint: None,
                    }],
                },
                RenderRow {
                    row: 0,
                    runs: vec![RenderRun {
                        text: "row0".to_string(),
                        fg: None,
                        bg: None,
                        attrs: 0,
                        underline: None,
                        width_hint: None,
                    }],
                },
            ],
        };
        model.apply_snapshot(snapshot);
        assert_eq!(model.rows.iter().map(|r| r.row).collect::<Vec<_>>(), vec![0, 2]);
        let area = Rect::new(0, 0, 20, 6);
        let mut buf = Buffer::empty(area);
        SidebarWidget::new(&model).without_block().render(area, &mut buf);
        let row_text = |y: u16| (0..4).map(|x| buf[(x, y)].symbol()).collect::<String>();
        assert_eq!(row_text(0), "row0");
        assert_eq!(row_text(1), "    ");
        assert_eq!(row_text(2), "row2");
    }
}
