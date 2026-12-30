//! Zero-DOM RFC 8259 JSON-RPC scanner for daemon transcript messages.

use std::borrow::Cow;

const MAX_DEPTH: usize = 128;

#[inline(always)]
fn has_str_special_swar(word: u64) -> bool {
    const LO: u64 = 0x0101_0101_0101_0101;
    const HI: u64 = 0x8080_8080_8080_8080;
    let q = word ^ 0x2222_2222_2222_2222;
    let has_quote = q.wrapping_sub(LO) & !q & HI;
    let bs = word ^ 0x5C5C_5C5C_5C5C_5C5C;
    let has_bs = bs.wrapping_sub(LO) & !bs & HI;
    let has_ctrl = word.wrapping_sub(0x2020_2020_2020_2020) & !word & HI;
    (has_quote | has_bs | has_ctrl) != 0
}

#[inline(always)]
fn skip_plain_str_bytes(bytes: &[u8], mut pos: usize) -> usize {
    while let Some(chunk) = bytes.get(pos..pos.saturating_add(8)) {
        let Ok(arr): Result<[u8; 8], _> = chunk.try_into() else { break };
        if has_str_special_swar(u64::from_ne_bytes(arr)) {
            break;
        }
        pos = pos.saturating_add(8);
    }
    pos
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum EventKind {
    UserMessage,
    AgentMessageChunk,
    AgentThoughtChunk,
    ToolCall,
    ToolCallUpdate,
    Other,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ToolStatus {
    Failed,
    Completed,
}

impl ToolStatus {
    #[inline]
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Failed => "failed",
            Self::Completed => "completed",
        }
    }
}

#[derive(Default)]
pub(crate) struct ParsedEvent<'a> {
    pub(crate) kind: Option<EventKind>,
    pub(crate) user_text: Option<Cow<'a, str>>,
    pub(crate) message_id: Option<Cow<'a, str>>,
    pub(crate) chunk_text: Option<Cow<'a, str>>,
    pub(crate) tool_call_id: Option<Cow<'a, str>>,
    pub(crate) title: Option<Cow<'a, str>>,
    pub(crate) tool: Option<Cow<'a, str>>,
    pub(crate) status: Option<ToolStatus>,
}

pub(crate) enum ParsedMessage<'a> {
    Single(ParsedEvent<'a>),
    Attach(Vec<ParsedEvent<'a>>),
    None,
}

struct Scanner<'a> {
    src: &'a str,
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Scanner<'a> {
    #[inline]
    fn new(src: &'a str) -> Self {
        Self { src, bytes: src.as_bytes(), pos: 0 }
    }

    #[inline]
    fn skip_ws(&mut self) {
        while let Some(&b) = self.bytes.get(self.pos) {
            if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
                self.pos = self.pos.saturating_add(1);
            } else {
                break;
            }
        }
    }

    #[inline]
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    #[inline]
    fn is_eof(&mut self) -> bool {
        self.skip_ws();
        self.pos == self.bytes.len()
    }

    #[inline]
    fn eat(&mut self, expected: u8) -> bool {
        if self.bytes.get(self.pos) == Some(&expected) {
            self.pos = self.pos.saturating_add(1);
            true
        } else {
            false
        }
    }

    fn parse_str(&mut self) -> Option<Cow<'a, str>> {
        self.skip_ws();
        if !self.eat(b'"') {
            return None;
        }
        let start = self.pos;
        let mut has_escape = false;
        self.pos = skip_plain_str_bytes(self.bytes, self.pos);
        while let Some(&b) = self.bytes.get(self.pos) {
            if b == b'"' {
                let end = self.pos;
                self.pos = self.pos.saturating_add(1);
                if !has_escape {
                    return self.src.get(start..end).map(Cow::Borrowed);
                }
                let raw = self.src.get(start.saturating_sub(1)..self.pos)?;
                let unescaped: String = serde_json::from_str(raw).ok()?;
                return Some(Cow::Owned(unescaped));
            }
            if b == b'\\' {
                has_escape = true;
                self.pos = self.pos.saturating_add(2);
                if self.pos > self.bytes.len() {
                    return None;
                }
                self.pos = skip_plain_str_bytes(self.bytes, self.pos);
                continue;
            }
            if b < 0x20 {
                return None;
            }
            self.pos = self.pos.saturating_add(1);
        }
        None
    }

    fn skip_str(&mut self) -> bool {
        self.skip_ws();
        if !self.eat(b'"') {
            return false;
        }
        let start = self.pos;
        let mut has_escape = false;
        self.pos = skip_plain_str_bytes(self.bytes, self.pos);
        while let Some(&b) = self.bytes.get(self.pos) {
            if b == b'"' {
                self.pos = self.pos.saturating_add(1);
                if !has_escape {
                    return true;
                }
                return self
                    .src
                    .get(start.saturating_sub(1)..self.pos)
                    .is_some_and(|raw| serde_json::from_str::<String>(raw).is_ok());
            }
            if b == b'\\' {
                has_escape = true;
                self.pos = self.pos.saturating_add(2);
                if self.pos > self.bytes.len() {
                    return false;
                }
                self.pos = skip_plain_str_bytes(self.bytes, self.pos);
                continue;
            }
            if b < 0x20 {
                return false;
            }
            self.pos = self.pos.saturating_add(1);
        }
        false
    }

    fn skip_number(&mut self) -> bool {
        let start = self.pos;
        let _ = self.eat(b'-');
        let Some(d0) = self.peek() else {
            return false;
        };
        if d0 == b'0' {
            self.pos = self.pos.saturating_add(1);
            if self.peek().is_some_and(|b| b.is_ascii_digit()) {
                return false;
            }
        } else if d0.is_ascii_digit() {
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.saturating_add(1);
            }
        } else {
            return false;
        }
        if self.eat(b'.') {
            let frac_start = self.pos;
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.saturating_add(1);
            }
            if self.pos == frac_start {
                return false;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.pos = self.pos.saturating_add(1);
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos = self.pos.saturating_add(1);
            }
            let exp_start = self.pos;
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos = self.pos.saturating_add(1);
            }
            if self.pos == exp_start {
                return false;
            }
        }
        self.pos > start
    }

    fn eat_literal(&mut self, lit: &[u8]) -> bool {
        let end = self.pos.saturating_add(lit.len());
        if self.bytes.get(self.pos..end) == Some(lit) {
            self.pos = end;
            true
        } else {
            false
        }
    }

    fn skip_value(&mut self, depth: usize) -> bool {
        if depth >= MAX_DEPTH {
            return false;
        }
        self.skip_ws();
        let Some(b) = self.peek() else {
            return false;
        };
        match b {
            b'"' => self.skip_str(),
            b'-' | b'0'..=b'9' => self.skip_number(),
            b't' => self.eat_literal(b"true"),
            b'f' => self.eat_literal(b"false"),
            b'n' => self.eat_literal(b"null"),
            b'[' => {
                self.scan_array(depth.saturating_add(1), |s| s.skip_value(depth.saturating_add(1)))
            }
            b'{' => self.scan_object_skip(depth.saturating_add(1)),
            _ => false,
        }
    }

    fn scan_object_skip(&mut self, depth: usize) -> bool {
        if depth >= MAX_DEPTH || !self.eat(b'{') {
            return false;
        }
        self.skip_ws();
        if self.eat(b'}') {
            return true;
        }
        loop {
            if !self.skip_str() {
                return false;
            }
            self.skip_ws();
            if !self.eat(b':') {
                return false;
            }
            if !self.skip_value(depth) {
                return false;
            }
            self.skip_ws();
            if self.eat(b',') {
                continue;
            }
            return self.eat(b'}');
        }
    }

    fn scan_object(
        &mut self,
        depth: usize,
        mut on_field: impl FnMut(&mut Self, Cow<'a, str>) -> bool,
    ) -> bool {
        if depth >= MAX_DEPTH {
            return false;
        }
        self.skip_ws();
        if !self.eat(b'{') {
            return false;
        }
        self.skip_ws();
        if self.eat(b'}') {
            return true;
        }
        loop {
            let Some(key) = self.parse_str() else {
                return false;
            };
            self.skip_ws();
            if !self.eat(b':') {
                return false;
            }
            if !on_field(self, key) {
                return false;
            }
            self.skip_ws();
            if self.eat(b',') {
                continue;
            }
            return self.eat(b'}');
        }
    }

    fn scan_array(&mut self, depth: usize, mut on_elem: impl FnMut(&mut Self) -> bool) -> bool {
        if depth >= MAX_DEPTH {
            return false;
        }
        self.skip_ws();
        if !self.eat(b'[') {
            return false;
        }
        self.skip_ws();
        if self.eat(b']') {
            return true;
        }
        loop {
            if !on_elem(self) {
                return false;
            }
            self.skip_ws();
            if self.eat(b',') {
                continue;
            }
            return self.eat(b']');
        }
    }

    fn parse_opt_str(&mut self, depth: usize) -> Result<Option<Cow<'a, str>>, ()> {
        self.skip_ws();
        if self.peek() == Some(b'"') {
            self.parse_str().map(Some).ok_or(())
        } else if self.skip_value(depth) {
            Ok(None)
        } else {
            Err(())
        }
    }

    fn parse_update_object(&mut self, depth: usize, ev: &mut ParsedEvent<'a>) -> bool {
        ev.message_id = None;
        ev.chunk_text = None;
        ev.tool_call_id = None;
        ev.title = None;
        ev.tool = None;
        ev.status = None;
        self.skip_ws();
        if self.peek() != Some(b'{') {
            return self.skip_value(depth);
        }
        let d_next = depth.saturating_add(1);
        self.scan_object(depth, |us, ukey| match ukey.as_ref() {
            "messageId" => match us.parse_opt_str(d_next) {
                Ok(v) => {
                    ev.message_id = v;
                    true
                }
                Err(()) => false,
            },
            "toolCallId" => match us.parse_opt_str(d_next) {
                Ok(v) => {
                    ev.tool_call_id = v;
                    true
                }
                Err(()) => false,
            },
            "title" => match us.parse_opt_str(d_next) {
                Ok(v) => {
                    ev.title = v;
                    true
                }
                Err(()) => false,
            },
            "status" => match us.parse_opt_str(d_next) {
                Ok(v) => {
                    ev.status = match v.as_deref() {
                        Some("failed") => Some(ToolStatus::Failed),
                        Some("completed") => Some(ToolStatus::Completed),
                        _ => None,
                    };
                    true
                }
                Err(()) => false,
            },
            "content" => {
                ev.chunk_text = None;
                us.skip_ws();
                if us.peek() != Some(b'{') {
                    return us.skip_value(d_next);
                }
                let d2 = d_next.saturating_add(1);
                us.scan_object(d_next, |cs, ckey| {
                    if ckey.as_ref() == "text" {
                        match cs.parse_opt_str(d2) {
                            Ok(v) => {
                                ev.chunk_text = v;
                                true
                            }
                            Err(()) => false,
                        }
                    } else {
                        cs.skip_value(d2)
                    }
                })
            }
            "_meta" => {
                ev.tool = None;
                us.skip_ws();
                if us.peek() != Some(b'{') {
                    return us.skip_value(d_next);
                }
                let d2 = d_next.saturating_add(1);
                us.scan_object(d_next, |ms, mkey| {
                    if mkey.as_ref() != "claude" {
                        return ms.skip_value(d2);
                    }
                    ev.tool = None;
                    ms.skip_ws();
                    if ms.peek() != Some(b'{') {
                        return ms.skip_value(d2);
                    }
                    let d3 = d2.saturating_add(1);
                    ms.scan_object(d2, |cs, ckey| {
                        if ckey.as_ref() == "tool" {
                            match cs.parse_opt_str(d3) {
                                Ok(v) => {
                                    ev.tool = v;
                                    true
                                }
                                Err(()) => false,
                            }
                        } else {
                            cs.skip_value(d3)
                        }
                    })
                })
            }
            _ => us.skip_value(d_next),
        })
    }

    fn parse_event(&mut self, depth: usize) -> Option<ParsedEvent<'a>> {
        self.skip_ws();
        if self.peek() != Some(b'{') {
            return self.skip_value(depth).then(ParsedEvent::default);
        }
        let mut ev = ParsedEvent::default();
        let d1 = depth.saturating_add(1);
        let ok = self.scan_object(depth, |s, key| match key.as_ref() {
            "kind" => match s.parse_opt_str(d1) {
                Ok(Some(k)) => {
                    ev.kind = Some(match k.as_ref() {
                        "user_message" => EventKind::UserMessage,
                        "agent_message_chunk" => EventKind::AgentMessageChunk,
                        "agent_thought_chunk" => EventKind::AgentThoughtChunk,
                        "tool_call" => EventKind::ToolCall,
                        "tool_call_update" => EventKind::ToolCallUpdate,
                        _ => EventKind::Other,
                    });
                    true
                }
                Ok(None) => {
                    ev.kind = None;
                    true
                }
                Err(()) => false,
            },
            "msg" => {
                ev.user_text = None;
                ev.message_id = None;
                ev.chunk_text = None;
                ev.tool_call_id = None;
                ev.title = None;
                ev.tool = None;
                ev.status = None;
                s.skip_ws();
                if s.peek() != Some(b'{') {
                    return s.skip_value(d1);
                }
                let d2 = d1.saturating_add(1);
                s.scan_object(d1, |ms, mkey| match mkey.as_ref() {
                    "text" => match ms.parse_opt_str(d2) {
                        Ok(v) => {
                            ev.user_text = v;
                            true
                        }
                        Err(()) => false,
                    },
                    "params" => {
                        ev.message_id = None;
                        ev.chunk_text = None;
                        ev.tool_call_id = None;
                        ev.title = None;
                        ev.tool = None;
                        ev.status = None;
                        ms.skip_ws();
                        if ms.peek() != Some(b'{') {
                            return ms.skip_value(d2);
                        }
                        let d3 = d2.saturating_add(1);
                        ms.scan_object(d2, |ps, pkey| {
                            if pkey.as_ref() == "update" {
                                ps.parse_update_object(d3, &mut ev)
                            } else {
                                ps.skip_value(d3)
                            }
                        })
                    }
                    _ => ms.skip_value(d2),
                })
            }
            _ => s.skip_value(d1),
        });
        ok.then_some(ev)
    }
}

/// Parses a daemon socket message without building a `serde_json::Value` DOM.
/// Returns `Ok(ParsedMessage)` on valid JSON, or `Err(())` if syntax failed or exceeded `MAX_DEPTH`.
pub(crate) fn parse_message(text: &str) -> Result<ParsedMessage<'_>, ()> {
    let mut sc = Scanner::new(text);
    sc.skip_ws();
    if sc.peek() != Some(b'{') {
        return if sc.skip_value(0) && sc.is_eof() { Ok(ParsedMessage::None) } else { Err(()) };
    }
    let mut is_event_method = false;
    let mut params_event: Option<ParsedEvent<'_>> = None;
    let mut attach_events: Option<Vec<ParsedEvent<'_>>> = None;

    let ok = sc.scan_object(0, |s, key| match key.as_ref() {
        "method" => match s.parse_opt_str(1) {
            Ok(v) => {
                is_event_method = v.as_deref() == Some("_acpmux/event");
                true
            }
            Err(()) => false,
        },
        "params" => {
            if let Some(ev) = s.parse_event(1) {
                params_event = Some(ev);
                true
            } else {
                false
            }
        }
        "result" => {
            attach_events = None;
            s.skip_ws();
            if s.peek() != Some(b'{') {
                return s.skip_value(1);
            }
            s.scan_object(1, |rs, rkey| {
                if rkey.as_ref() != "events" {
                    return rs.skip_value(2);
                }
                attach_events = None;
                rs.skip_ws();
                if rs.peek() != Some(b'[') {
                    return rs.skip_value(2);
                }
                let mut list = Vec::with_capacity(64);
                let ok_arr = rs.scan_array(2, |es| {
                    if let Some(ev) = es.parse_event(3) {
                        list.push(ev);
                        true
                    } else {
                        false
                    }
                });
                if ok_arr {
                    attach_events = Some(list);
                }
                ok_arr
            })
        }
        _ => s.skip_value(1),
    });

    if !ok || !sc.is_eof() {
        return Err(());
    }
    if is_event_method {
        Ok(match params_event {
            Some(ev) => ParsedMessage::Single(ev),
            None => ParsedMessage::None,
        })
    } else if let Some(events) = attach_events {
        Ok(ParsedMessage::Attach(events))
    } else {
        Ok(ParsedMessage::None)
    }
}
