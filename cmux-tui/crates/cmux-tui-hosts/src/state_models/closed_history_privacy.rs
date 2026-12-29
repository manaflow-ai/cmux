//! What closed history never stores (plans/cmux-next/reopen-closed.md 3.0,
//! 7.5 and 7.17): URL query keys that look like secrets, and the windows of
//! incognito (ephemeral) workspaces. Content of an ephemeral workspace is
//! already left out where groups are captured (`closed_history_store`).

use std::borrow::Cow;

use rusqlite::{Connection, Transaction, params};
use serde_json::Value;

/// Words of a query key that make it a secret wherever they appear. A key
/// splits into words at `_`, `-`, `.` and lower-to-upper case changes, so
/// `X-Amz-Security-Token` and `accessToken` both have the word `token`, while
/// `authuser`, `author` and `monkey` have no secret word.
#[inline]
fn is_secret_word(word: &str) -> bool {
    matches!(
        word,
        "token"
            | "secret"
            | "password"
            | "passwd"
            | "pass"
            | "pwd"
            | "pw"
            | "signature"
            | "sig"
            | "hmac"
            | "credential"
            | "credentials"
            | "auth"
            | "apikey"
            | "jwt"
            | "otp"
            | "ticket"
            | "cookie"
            | "sid"
            | "sessid"
            | "phpsessid"
            | "sessionid"
            | "jsessionid"
            | "aspsessionid"
    )
}

/// Words that make a following `token` a page cursor, not a credential.
#[inline]
fn is_cursor_word(word: &str) -> bool {
    matches!(word, "page" | "next" | "continuation" | "cursor")
}

/// Words that make a following `key` a credential (`api_key`, `accessKey`),
/// unlike `sort_key` or `cache_key`. A key named just `key` is one too.
#[inline]
fn is_key_owner(word: &str) -> bool {
    matches!(word, "api" | "access" | "private" | "secret" | "client" | "signing" | "license")
}

/// Keys whose value is a URL a page sends the user to next; their value is
/// stripped too, one level deep.
#[inline]
fn is_redirect_key(norm: &str) -> bool {
    matches!(
        norm,
        "redirect"
            | "redirecturi"
            | "redirecturl"
            | "returnto"
            | "returnurl"
            | "return"
            | "next"
            | "continue"
            | "callback"
            | "callbackurl"
            | "target"
            | "destination"
            | "goto"
            | "successurl"
    )
}

/// Secrets matched on the key normalized (lower case, without `_`, `-`,
/// `.` and spaces), anywhere in it: run-together keys (`accesstoken`,
/// `IDTOKEN`) have no word boundary to split at. Only words too long to
/// occur by chance inside an ordinary key are here; short ones (`pw`,
/// `sig`, `sid`) stay word matches.
const NORMALIZED_SECRETS: [&str; 18] = [
    "token",
    "secret",
    "password",
    "passwd",
    "credential",
    "signature",
    "apikey",
    "accesskey",
    "privatekey",
    "signingkey",
    "sessionid",
    "sessid",
    "codeverifier",
    "oauthverifier",
    "samlresponse",
    "samlrequest",
    "authorization",
    "cookie",
];

/// Normalized keys that end in a page cursor, not a credential token.
const CURSOR_TOKENS: [&str; 4] = ["pagetoken", "nexttoken", "continuationtoken", "cursortoken"];

/// Stack-allocated short ASCII word buffer: every word in `is_secret_word`,
/// `is_cursor_word`, `is_key_owner`, `"code"`, `"key"`, `"session"`, and `"id"`
/// is pure ASCII and at most 12 bytes, so longer or non-ASCII words can never
/// match any word-list rule.
#[derive(Clone, Copy, Default)]
struct ShortWord {
    buf: [u8; 16],
    len: u8,
    overflow: bool,
}

impl ShortWord {
    #[inline]
    fn is_empty(&self) -> bool {
        self.len == 0 && !self.overflow
    }

    #[inline]
    fn push_char(&mut self, ch: char) {
        if !ch.is_ascii() {
            self.overflow = true;
            return;
        }
        let idx = usize::from(self.len);
        if let Some(slot) = self.buf.get_mut(idx) {
            *slot = (ch as u8).to_ascii_lowercase();
            self.len = self.len.saturating_add(1);
        } else {
            self.overflow = true;
        }
    }

    #[inline]
    fn as_str(&self) -> Option<&str> {
        if self.overflow {
            return None;
        }
        let slice = self.buf.get(..usize::from(self.len))?;
        std::str::from_utf8(slice).ok()
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum KeyClass {
    Secret,
    Redirect,
    Other,
}

/// Classify a decoded query/fragment/matrix key in a single zero-allocation
/// pass (heap fallback only for keys longer than 128 bytes): checks word-level
/// secret rules first (short-circuiting immediately on hit), then normalized
/// secret substrings, and finally whether it is a redirect key.
fn classify_key(key: &str, check_redirect: bool) -> KeyClass {
    let mut word_count = 0usize;
    let mut first_word = ShortWord::default();
    let mut prev_word = ShortWord::default();
    let mut curr_word = ShortWord::default();
    let mut previous_lower = false;

    let mut norm_stack = [0u8; 128];
    let mut norm_len = 0usize;
    let mut norm_heap: Option<String> = None;

    let check_word = |word: &ShortWord, prev: Option<&ShortWord>| -> bool {
        let Some(w) = word.as_str() else { return false };
        let before = prev.and_then(ShortWord::as_str);
        match w {
            "token" => !before.is_some_and(is_cursor_word),
            "key" => before.is_some_and(is_key_owner),
            "id" => before == Some("session"),
            other => is_secret_word(other),
        }
    };

    if key.is_ascii() {
        for &b in key.as_bytes() {
            if matches!(b, b'_' | b'-' | b'.' | b' ') {
                if !curr_word.is_empty() {
                    word_count = word_count.saturating_add(1);
                    if word_count == 1 {
                        first_word = curr_word;
                    }
                    if check_word(&curr_word, (word_count > 1).then_some(&prev_word)) {
                        return KeyClass::Secret;
                    }
                    prev_word = curr_word;
                    curr_word = ShortWord::default();
                }
                previous_lower = false;
                continue;
            }
            if b.is_ascii_uppercase() && previous_lower && !curr_word.is_empty() {
                word_count = word_count.saturating_add(1);
                if word_count == 1 {
                    first_word = curr_word;
                }
                if check_word(&curr_word, (word_count > 1).then_some(&prev_word)) {
                    return KeyClass::Secret;
                }
                prev_word = curr_word;
                curr_word = ShortWord::default();
            }
            previous_lower = b.is_ascii_lowercase() || b.is_ascii_digit();
            let lb = b.to_ascii_lowercase();
            let idx = usize::from(curr_word.len);
            if let Some(slot) = curr_word.buf.get_mut(idx) {
                *slot = lb;
                curr_word.len = curr_word.len.saturating_add(1);
            } else {
                curr_word.overflow = true;
            }
            if let Some(heap) = norm_heap.as_mut() {
                heap.push(char::from(lb));
            } else if let Some(slot) = norm_stack.get_mut(norm_len) {
                *slot = lb;
                norm_len = norm_len.saturating_add(1);
            } else {
                let mut heap = String::with_capacity(key.len());
                if let Some(head) =
                    norm_stack.get(..norm_len).and_then(|s| std::str::from_utf8(s).ok())
                {
                    heap.push_str(head);
                }
                heap.push(char::from(lb));
                norm_heap = Some(heap);
            }
        }
    } else {
        for ch in key.chars() {
            if matches!(ch, '_' | '-' | '.' | ' ') {
                if !curr_word.is_empty() {
                    word_count = word_count.saturating_add(1);
                    if word_count == 1 {
                        first_word = curr_word;
                    }
                    if check_word(&curr_word, (word_count > 1).then_some(&prev_word)) {
                        return KeyClass::Secret;
                    }
                    prev_word = curr_word;
                    curr_word = ShortWord::default();
                }
                previous_lower = false;
                continue;
            }
            if ch.is_ascii_uppercase() && previous_lower && !curr_word.is_empty() {
                word_count = word_count.saturating_add(1);
                if word_count == 1 {
                    first_word = curr_word;
                }
                if check_word(&curr_word, (word_count > 1).then_some(&prev_word)) {
                    return KeyClass::Secret;
                }
                prev_word = curr_word;
                curr_word = ShortWord::default();
            }
            previous_lower = ch.is_ascii_lowercase() || ch.is_ascii_digit();
            curr_word.push_char(ch);

            let lower_ch = ch.to_ascii_lowercase();
            if let Some(heap) = norm_heap.as_mut() {
                heap.push(lower_ch);
            } else {
                let mut tmp = [0u8; 4];
                let enc = lower_ch.encode_utf8(&mut tmp).as_bytes();
                let next_len = norm_len.saturating_add(enc.len());
                if let Some(dst) = norm_stack.get_mut(norm_len..next_len) {
                    dst.copy_from_slice(enc);
                    norm_len = next_len;
                } else {
                    let mut heap = String::with_capacity(key.len());
                    if let Some(head) =
                        norm_stack.get(..norm_len).and_then(|b| std::str::from_utf8(b).ok())
                    {
                        heap.push_str(head);
                    }
                    heap.push(lower_ch);
                    norm_heap = Some(heap);
                }
            }
        }
    }
    if !curr_word.is_empty() {
        word_count = word_count.saturating_add(1);
        if word_count == 1 {
            first_word = curr_word;
        }
        if check_word(&curr_word, (word_count > 1).then_some(&prev_word)) {
            return KeyClass::Secret;
        }
    }
    if word_count == 1 && matches!(first_word.as_str(), Some("code" | "key" | "session")) {
        return KeyClass::Secret;
    }

    let norm: &str = match &norm_heap {
        Some(heap) => heap.as_str(),
        None => norm_stack.get(..norm_len).and_then(|b| std::str::from_utf8(b).ok()).unwrap_or(""),
    };
    if norm.len() >= 5 {
        let cursor = norm.ends_with("token")
            && CURSOR_TOKENS.iter().any(|cursor_tok| norm.ends_with(cursor_tok));
        if NORMALIZED_SECRETS
            .iter()
            .any(|secret| !(*secret == "token" && cursor) && norm.contains(secret))
        {
            return KeyClass::Secret;
        }
    }
    if check_redirect && is_redirect_key(norm) { KeyClass::Redirect } else { KeyClass::Other }
}

/// Whether query, fragment or matrix key `key` names a secret.
///
/// `session` is one: a bare `session=` value is a session id far more
/// often than anything else. OAuth `state` is not: it is a one-time CSRF
/// nonce that grants nothing by itself, and pages also use it for their
/// own UI state, which a reopened tab needs.
#[inline]
fn is_secret_key(key: &str) -> bool {
    classify_key(key, false) == KeyClass::Secret
}

#[inline]
fn hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte.wrapping_sub(b'0')),
        b'a'..=b'f' => Some(byte.wrapping_sub(b'a').wrapping_add(10)),
        b'A'..=b'F' => Some(byte.wrapping_sub(b'A').wrapping_add(10)),
        _ => None,
    }
}

fn percent_decode(input: &str, plus_as_space: bool) -> Cow<'_, str> {
    let bytes = input.as_bytes();
    let needs_decode = if plus_as_space {
        bytes.iter().any(|&b| b == b'%' || b == b'+')
    } else {
        bytes.contains(&b'%')
    };
    if !needs_decode {
        return Cow::Borrowed(input);
    }
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0usize;
    while let Some(&byte) = bytes.get(index) {
        if byte == b'%'
            && let Some(high) = bytes.get(index.saturating_add(1)).copied().and_then(hex_nibble)
            && let Some(low) = bytes.get(index.saturating_add(2)).copied().and_then(hex_nibble)
        {
            out.push((high << 4) | low);
            index = index.saturating_add(3);
        } else if plus_as_space && byte == b'+' {
            out.push(b' ');
            index = index.saturating_add(1);
        } else {
            out.push(byte);
            index = index.saturating_add(1);
        }
    }
    match String::from_utf8(out) {
        Ok(s) => Cow::Owned(s),
        Err(err) => Cow::Owned(String::from_utf8_lossy(err.as_bytes()).into_owned()),
    }
}

/// Percent-decode a query key for the check (`+` is a space).
#[inline]
fn decode_key(key: &str) -> Cow<'_, str> {
    percent_decode(key, true)
}

/// Percent-decode a value (a `+` stays a `+`).
#[inline]
fn decode_value(value: &str) -> Cow<'_, str> {
    percent_decode(value, false)
}

/// Percent-encode everything but the unreserved characters (RFC 3986).
fn encode_value(value: &str) -> String {
    const HEX_UPPER: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(value.len());
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            out.push(char::from(byte));
        } else {
            out.push('%');
            let hi = HEX_UPPER.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
            let lo = HEX_UPPER.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
            out.push(char::from(hi));
            out.push(char::from(lo));
        }
    }
    out
}

#[inline]
fn starts_with_ignore_ascii_case(text: &str, prefix: &[u8]) -> bool {
    text.as_bytes().get(..prefix.len()).is_some_and(|head| head.eq_ignore_ascii_case(prefix))
}

#[inline]
fn is_web_scheme(url: &str) -> bool {
    starts_with_ignore_ascii_case(url, b"http:")
        || starts_with_ignore_ascii_case(url, b"https:")
        || starts_with_ignore_ascii_case(url, b"ws:")
        || starts_with_ignore_ascii_case(url, b"wss:")
}

/// `url` without its user info (`user:pass@`), its secret path matrix
/// parameters (`;jsessionid=`), and its secret query and fragment keys
/// (`#access_token=`, a hash route's `#/cb?code=`). A redirect value
/// (`?redirect=https%3A…`) is stripped too, one level deep. Only web URLs
/// (`http`, `https`, `ws`, `wss`) are touched, and the kept parts stay byte
/// for byte: the query and fragment are filtered by their raw pairs
/// (separated by `&` or `;`), never re-encoded.
pub fn strip_url(url: &str) -> String {
    strip_url_cow(url, false).into_owned()
}

/// [`strip_url`]; `nested` when `url` is itself a redirect value, which is
/// not followed further.
fn strip_url_cow(url: &str, nested: bool) -> Cow<'_, str> {
    if !is_web_scheme(url) {
        return Cow::Borrowed(url);
    }
    let (before_fragment, fragment) = match url.split_once('#') {
        Some((before, fragment)) => (before, Some(fragment)),
        None => (url, None),
    };
    let (base, query) = match before_fragment.split_once('?') {
        Some((base, query)) => (base, Some(query)),
        None => (before_fragment, None),
    };
    let base_out = stripped_base(base);
    let query_out = query.map(|q| kept_pairs(q, true, nested));
    let frag_out = fragment.map(|f| kept_fragment(f, nested));

    let unchanged = matches!(base_out, Cow::Borrowed(_))
        && matches!(query_out, None | Some(Some(Cow::Borrowed(_))))
        && matches!(frag_out, None | Some(Some(Cow::Borrowed(_))));
    if unchanged {
        return Cow::Borrowed(url);
    }

    let mut stripped = String::with_capacity(url.len());
    stripped.push_str(&base_out);
    if let Some(Some(q)) = query_out {
        stripped.push('?');
        stripped.push_str(&q);
    }
    if let Some(Some(f)) = frag_out {
        stripped.push('#');
        stripped.push_str(&f);
    }
    Cow::Owned(stripped)
}

/// `base` (scheme, authority and path) without user info in the authority
/// and without secret matrix parameters in the path. A web URL's authority
/// starts after any run of `/` or `\` behind the scheme, as browsers read
/// it: `https:user@h` is `https://user@h`.
fn stripped_base(base: &str) -> Cow<'_, str> {
    let Some(colon) = base.find(':') else { return Cow::Borrowed(base) };
    let after_colon = base.get(colon.saturating_add(1)..).unwrap_or("");
    let slashes = after_colon.bytes().take_while(|byte| matches!(byte, b'/' | b'\\')).count();
    let start = colon.saturating_add(1).saturating_add(slashes);
    let rest = base.get(start..).unwrap_or("");
    let end = rest.find(['/', '\\']).map_or(base.len(), |at| start.saturating_add(at));
    let authority = base.get(start..end).unwrap_or("");
    let has_userinfo = authority.contains('@');
    let path = base.get(end..).unwrap_or("");
    let matrix = kept_matrix(path);
    if !has_userinfo && matches!(matrix, Cow::Borrowed(_)) {
        return Cow::Borrowed(base);
    }
    let host = authority
        .rfind('@')
        .and_then(|at| authority.get(at.saturating_add(1)..))
        .unwrap_or(authority);
    let prefix = base.get(..start).unwrap_or("");
    let mut out =
        String::with_capacity(prefix.len().saturating_add(host.len()).saturating_add(matrix.len()));
    out.push_str(prefix);
    out.push_str(host);
    out.push_str(&matrix);
    Cow::Owned(out)
}

/// `path` without its secret matrix parameters (`/p;jsessionid=X` is
/// `/p`); a parameter without a value stays, and so does everything else,
/// byte for byte.
fn kept_matrix(path: &str) -> Cow<'_, str> {
    if !path.contains(';') {
        return Cow::Borrowed(path);
    }
    let mut changed = false;
    let mut out = String::with_capacity(path.len());
    for (seg_idx, segment) in path.split('/').enumerate() {
        if seg_idx > 0 {
            out.push('/');
        }
        let mut parts = segment.split(';');
        out.push_str(parts.next().unwrap_or(""));
        for parameter in parts {
            let secret =
                parameter.split_once('=').is_some_and(|(key, _)| is_secret_key(&decode_key(key)));
            if secret {
                changed = true;
            } else {
                out.push(';');
                out.push_str(parameter);
            }
        }
    }
    if changed { Cow::Owned(out) } else { Cow::Borrowed(path) }
}

/// A fragment without its secret keys; None when nothing is left. A hash
/// route (`#/cb?code=abc`, `#!/cb?code=abc`: a fragment that starts with
/// `/` or `!/`) keeps its route, without secret matrix parameters, and
/// filters what follows its `?` as a query. Any other fragment is read as
/// keys, `?` and all (`#access_token=abc&redirect=https://x/?a=b`), and a
/// part is a key only when it has a value (`#section` and `#token` stay).
fn kept_fragment(fragment: &str, nested: bool) -> Option<Cow<'_, str>> {
    let route = fragment.starts_with('/') || fragment.starts_with("!/");
    if !route {
        return kept_pairs(fragment, false, nested);
    }
    let (path, query) = match fragment.split_once('?') {
        Some((path, query)) => (path, Some(query)),
        None => (fragment, None),
    };
    let path_out = kept_matrix(path);
    let query_out = query.map(|q| kept_pairs(q, true, nested));
    let unchanged = matches!(path_out, Cow::Borrowed(_))
        && matches!(query_out, None | Some(Some(Cow::Borrowed(_))));
    if unchanged {
        return (!fragment.is_empty()).then_some(Cow::Borrowed(fragment));
    }
    let mut kept = String::with_capacity(fragment.len());
    kept.push_str(&path_out);
    if let Some(Some(q)) = query_out {
        kept.push('?');
        kept.push_str(&q);
    }
    (!kept.is_empty()).then_some(Cow::Owned(kept))
}

/// The pairs of `part` (separated by `&` or `;`) that are not secrets, byte
/// for byte, each kept pair after the separator that preceded it; None when
/// nothing is left. `bare_keys`: a pair without `=` is a key too.
///
/// A `?` in a pair's key starts the pairs of what reads as a query there
/// (`#login?code=xyz`): a secret after it is dropped and the text before it
/// stays (`#login`). A kept redirect value is stripped as a URL unless
/// `nested`.
fn kept_pairs(part: &str, bare_keys: bool, nested: bool) -> Option<Cow<'_, str>> {
    let mut out: Option<String> = None;
    let mut kept_count = 0usize;
    let mut start = 0usize;
    let mut sep_start = 0usize;
    let bytes = part.as_bytes();
    let mut idx = 0usize;
    loop {
        let mut at = idx;
        while let Some(&b) = bytes.get(at) {
            if b == b'&' || b == b';' {
                break;
            }
            at = at.saturating_add(1);
        }
        let pair = part.get(start..at).unwrap_or("");
        let sep = part.get(sep_start..start).unwrap_or("");
        let res = kept_pair(pair, bare_keys, nested);
        match (&mut out, res) {
            (None, Some(Cow::Borrowed(new))) if new.len() == pair.len() && new == pair => {
                kept_count = kept_count.saturating_add(1);
            }
            (None, res) => {
                let mut buf = String::with_capacity(part.len());
                if kept_count > 0
                    && let Some(head) = part.get(..sep_start)
                {
                    buf.push_str(head);
                }
                if let Some(new) = res
                    && !new.is_empty()
                {
                    if kept_count > 0 {
                        buf.push_str(sep);
                    }
                    buf.push_str(&new);
                    kept_count = kept_count.saturating_add(1);
                }
                out = Some(buf);
            }
            (Some(buf), Some(new)) if new == pair || !new.is_empty() => {
                if kept_count > 0 {
                    buf.push_str(sep);
                }
                buf.push_str(&new);
                kept_count = kept_count.saturating_add(1);
            }
            (Some(_), _) => {}
        }
        if at >= bytes.len() {
            break;
        }
        sep_start = at;
        start = at.saturating_add(1);
        idx = start;
    }
    match out {
        None => Some(Cow::Borrowed(part)),
        Some(buf) => (kept_count > 0).then_some(Cow::Owned(buf)),
    }
}

/// One pair as [`kept_pairs`] keeps it: None when it is a secret, else the
/// pair with any secret after a `?` in its key dropped and its redirect
/// value stripped.
fn kept_pair(pair: &str, bare_keys: bool, nested: bool) -> Option<Cow<'_, str>> {
    let (key, value) = match pair.split_once('=') {
        Some((key, value)) => (key, Some(value)),
        None => (pair, None),
    };
    let keyed = bare_keys || value.is_some();
    // A `?` in the key starts what reads as a query there: before it is
    // text of its own (`#login`), after it the key of this pair (`code`).
    if let Some(at) = key.rfind('?') {
        let lead = key.get(..at).unwrap_or("");
        let tail = key.get(at.saturating_add(1)..).unwrap_or("");
        if bare_keys && is_secret_key(&decode_key(lead)) {
            return None;
        }
        if keyed && !tail.is_empty() && is_secret_key(&decode_key(tail)) {
            return Some(Cow::Borrowed(lead));
        }
        return Some(Cow::Borrowed(pair));
    }
    let decoded_key = decode_key(key);
    let check_redirect = value.is_some() && !nested;
    let class = if keyed || check_redirect {
        classify_key(&decoded_key, check_redirect)
    } else {
        KeyClass::Other
    };
    if keyed && class == KeyClass::Secret {
        return None;
    }
    let Some(value) = value.filter(|_| !nested && class == KeyClass::Redirect) else {
        return Some(Cow::Borrowed(pair));
    };
    let target = decode_value(value);
    if !(starts_with_ignore_ascii_case(&target, b"http://")
        || starts_with_ignore_ascii_case(&target, b"https://"))
    {
        return Some(Cow::Borrowed(pair));
    }
    let stripped = strip_url_cow(&target, true);
    if matches!(stripped, Cow::Borrowed(_)) {
        return Some(Cow::Borrowed(pair));
    }
    let encoded_value: Cow<'_, str> = if value.as_bytes().contains(&b'%') {
        Cow::Owned(encode_value(&stripped))
    } else {
        stripped
    };
    let mut out =
        String::with_capacity(key.len().saturating_add(1).saturating_add(encoded_value.len()));
    out.push_str(key);
    out.push('=');
    out.push_str(&encoded_value);
    Some(Cow::Owned(out))
}

/// A frontend browser's opaque session history (a JSON object) with every
/// `url` string in it stripped. History with nothing to strip is kept byte
/// for byte; history that does not parse is dropped.
pub fn strip_history(history: &str) -> Value {
    fn walk(value: &mut Value) -> bool {
        match value {
            Value::Object(map) => {
                let mut changed = false;
                for (key, item) in map.iter_mut() {
                    match item {
                        Value::String(text) if key == "url" => {
                            if let Cow::Owned(stripped) = strip_url_cow(text, false) {
                                *text = stripped;
                                changed = true;
                            }
                        }
                        _ => changed |= walk(item),
                    }
                }
                changed
            }
            Value::Array(items) => {
                items.iter_mut().fold(false, |changed, item| walk(item) | changed)
            }
            _ => false,
        }
    }
    let Ok(mut parsed) = serde_json::from_str::<Value>(history) else { return Value::Null };
    if walk(&mut parsed) {
        Value::String(parsed.to_string())
    } else {
        Value::String(history.to_string())
    }
}

/// The version of the rules above that every stored closed group meets.
/// Raise it with a rule that should reach rows written before it.
const SCRUB_VERSION: i64 = 2;

/// Starts that try a failing scrub of one rule version before it gives up.
const SCRUB_ATTEMPTS: i64 = 3;

/// Closed groups written before the current rules keep what those rules
/// strip until something rewrites them: once per store and rule version
/// (`closed_history_scrub`), every `url` in every stored record is
/// stripped again and every `browser_history` with it. Rows that need
/// nothing are not written.
///
/// The scrub never keeps the store from opening. Each start that tries it
/// counts an attempt first; on any error its writes roll back (a savepoint
/// inside the open's transaction) and the error is logged, so a later start
/// tries again, up to [`SCRUB_ATTEMPTS`] times per rule version.
pub fn scrub_closed_groups(transaction: &Transaction<'_>) -> anyhow::Result<()> {
    match scrub_attempt(transaction) {
        Ok(false) => {}
        Ok(true) => {
            if let Err(error) = scrub_in_savepoint(transaction) {
                eprintln!("cmux-tui: closed history scrub failed, retried next start: {error:#}");
            }
        }
        Err(error) => eprintln!("cmux-tui: closed history scrub skipped: {error:#}"),
    }
    Ok(())
}

/// Whether this start scrubs: the version is not done and has attempts
/// left, in which case this one is counted.
fn scrub_attempt(transaction: &Transaction<'_>) -> anyhow::Result<bool> {
    transaction.execute_batch(
        "CREATE TABLE IF NOT EXISTS closed_history_scrub (
           version INTEGER PRIMARY KEY NOT NULL,
           attempts INTEGER NOT NULL DEFAULT 0,
           done INTEGER NOT NULL DEFAULT 0
         );",
    )?;
    let done: bool = transaction.query_row(
        "SELECT EXISTS(SELECT 1 FROM closed_history_scrub WHERE version >= ?1 AND done != 0)",
        [SCRUB_VERSION],
        |row| row.get(0),
    )?;
    let attempts: i64 = transaction.query_row(
        "SELECT COALESCE(MAX(attempts), 0) FROM closed_history_scrub WHERE version = ?1",
        [SCRUB_VERSION],
        |row| row.get(0),
    )?;
    if done || attempts >= SCRUB_ATTEMPTS {
        return Ok(false);
    }
    transaction.execute(
        "INSERT INTO closed_history_scrub(version, attempts) VALUES(?1, 1)
         ON CONFLICT(version) DO UPDATE SET attempts = attempts + 1",
        [SCRUB_VERSION],
    )?;
    Ok(true)
}

/// The scrub in a savepoint, rolled back on any error.
fn scrub_in_savepoint(transaction: &Transaction<'_>) -> anyhow::Result<()> {
    transaction.execute_batch("SAVEPOINT closed_history_scrub")?;
    match scrub_rows(transaction) {
        Ok(()) => Ok(transaction.execute_batch("RELEASE closed_history_scrub")?),
        Err(error) => {
            if let Err(rollback) = transaction
                .execute_batch("ROLLBACK TO closed_history_scrub; RELEASE closed_history_scrub")
            {
                eprintln!("cmux-tui: closed history scrub could not roll back: {rollback:#}");
            }
            Err(error)
        }
    }
}

fn scrub_rows(transaction: &Transaction<'_>) -> anyhow::Result<()> {
    let rows = {
        let mut statement = transaction.prepare("SELECT seq, record_json FROM closed_groups")?;
        statement
            .query_map([], |row| Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?)))?
            .collect::<Result<Vec<_>, _>>()?
    };
    for (seq, record) in rows {
        let Ok(mut parsed) = serde_json::from_str::<Value>(&record) else { continue };
        if scrub_record(&mut parsed) {
            transaction.execute(
                "UPDATE closed_groups SET record_json = ?1 WHERE seq = ?2",
                params![parsed.to_string(), seq],
            )?;
        }
    }
    transaction
        .execute("UPDATE closed_history_scrub SET done = 1 WHERE version = ?1", [SCRUB_VERSION])?;
    Ok(())
}

/// Strip every `url` and `browser_history` string in `value`; whether any
/// changed.
fn scrub_record(value: &mut Value) -> bool {
    match value {
        Value::Object(map) => {
            let mut changed = false;
            for (key, item) in map.iter_mut() {
                match (key.as_str(), &mut *item) {
                    ("url", Value::String(url)) => {
                        let stripped = strip_url(url);
                        if stripped != *url {
                            *url = stripped;
                            changed = true;
                        }
                    }
                    ("browser_history", Value::String(history)) => {
                        let stripped = strip_history(history);
                        if stripped.as_str() != Some(history.as_str()) {
                            *item = stripped;
                            changed = true;
                        }
                    }
                    _ => changed |= scrub_record(item),
                }
            }
            changed
        }
        Value::Array(items) => {
            items.iter_mut().fold(false, |changed, item| scrub_record(item) | changed)
        }
        _ => false,
    }
}

/// Whether a window record that lists `keys` is an incognito window: every
/// key it lists is a live ephemeral workspace. A key this daemon does not
/// know (another machine's workspace, or one not loaded yet), a closed one,
/// or a window that lists nothing is not incognito.
pub fn is_private_window(connection: &Connection, keys: &[String]) -> anyhow::Result<bool> {
    let mut distinct = keys.to_vec();
    distinct.sort();
    distinct.dedup();
    if distinct.is_empty() {
        return Ok(false);
    }
    let ephemeral: i64 = connection.query_row(
        "SELECT COUNT(DISTINCT rw.workspace_key) FROM resource_workspaces AS rw
         JOIN workspace_state AS ws ON ws.workspace_id = rw.public_id
         WHERE rw.workspace_key IN (SELECT value FROM json_each(?1))
           AND rw.deleted_revision IS NULL AND ws.ephemeral != 0",
        [serde_json::to_string(&distinct)?],
        |row| row.get(0),
    )?;
    Ok(usize::try_from(ephemeral)? == distinct.len())
}

#[cfg(test)]
#[path = "closed_history_privacy_tests.rs"]
mod tests;

#[cfg(test)]
mod fast_path_tests {
    use super::*;

    #[test]
    fn encode_decode_and_long_or_unicode_keys_preserve_parity() {
        assert_eq!(encode_value("a-b_c.d~ 1/2?x=3&y=%"), "a-b_c.d~%201%2F2%3Fx%3D3%26y%3D%25");
        assert_eq!(decode_key("plain_key"), "plain_key");
        assert_eq!(decode_key("a+b%20c%2F"), "a b c/");
        assert_eq!(decode_value("a+b%20c"), "a+b c");
        // >128 byte key exercises the heap normalization fallback
        let long_secret = format!("{}token", "x".repeat(150));
        assert!(is_secret_key(&long_secret));
        let long_safe = format!("{}page", "x".repeat(150));
        assert!(!is_secret_key(&long_safe));
        // Unicode key exercises the non-ASCII path
        assert!(is_secret_key("café_token"));
        assert!(!is_secret_key("café_page"));
        // Semicolon separator preservation & empty pairs
        assert_eq!(
            strip_url("https://example.com/p?a=1&access_token=secret;b=2"),
            "https://example.com/p?a=1;b=2"
        );
        assert_eq!(
            strip_url("https://example.com/p?access_token=secret&b=2"),
            "https://example.com/p?b=2"
        );
    }

    #[test]
    fn strip_url_preserves_consecutive_and_trailing_empty_separators() {
        assert_eq!(strip_url("https://h/p?a=1&token=x&&b=2"), "https://h/p?a=1&&b=2");
        assert_eq!(strip_url("https://h/p?token=x&a=1&"), "https://h/p?a=1&");
        assert_eq!(strip_url("https://h/p?a=1&?token=x&b=2"), "https://h/p?a=1&b=2");
    }
}
