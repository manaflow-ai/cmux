//! Zero-DOM fast paths for hot `vnc_*` FFI operations.

use cmux_vnc::rules::{self, Refusal};

use crate::ERR_INVALID;
use crate::fast_json::{
    FastOutcome, ObjScanner, parse_bool, parse_i64, parse_plain_str, parse_u8_array, parse_u32,
    push_json_str, push_opt_json_str, push_u64,
};

pub(crate) fn try_write(operation: &str, request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    match operation {
        "vnc_keysym" => vnc_keysym(request, out),
        "vnc_address_parse" => vnc_address_parse(request, out),
        "vnc_security_choose" => vnc_security_choose(request, out),
        "vnc_security_server_chosen" => vnc_security_server_chosen(request, out),
        "vnc_version" => vnc_version(request, out),
        _ => FastOutcome::Fallback,
    }
}

fn vnc_keysym(request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    let Some(mut scanner) = ObjScanner::new(request) else {
        return FastOutcome::Fallback;
    };
    let mut character: Option<Option<&str>> = None;
    let mut hid_usage: Option<Option<u32>> = None;
    let mut function: Option<Option<i64>> = None;
    loop {
        let Ok(next) = scanner.next_field() else {
            return FastOutcome::Fallback;
        };
        let Some((key, raw)) = next else { break };
        match key {
            "character" if character.is_none() => {
                if raw == b"null" {
                    character = Some(None);
                } else {
                    let Some(val) = parse_plain_str(raw) else {
                        return FastOutcome::Fallback;
                    };
                    character = Some(Some(val));
                }
            }
            "hidUsage" if hid_usage.is_none() => {
                if raw == b"null" {
                    hid_usage = Some(None);
                } else {
                    let Some(val) = parse_u32(raw) else {
                        return FastOutcome::Fallback;
                    };
                    hid_usage = Some(Some(val));
                }
            }
            "function" if function.is_none() => {
                if raw == b"null" {
                    function = Some(None);
                } else {
                    let Some(val) = parse_i64(raw) else {
                        return FastOutcome::Fallback;
                    };
                    function = Some(Some(val));
                }
            }
            _ => return FastOutcome::Fallback,
        }
    }
    let keysym = match (character.flatten(), hid_usage.flatten(), function.flatten()) {
        (Some(c), None, None) => Some(rules::character_keysym(c)),
        (None, Some(usage), None) => rules::hid_keysym(usage),
        (None, None, Some(n)) => Some(rules::function_keysym(n)),
        _ => return FastOutcome::Err(ERR_INVALID),
    };
    match keysym {
        Some(k) => {
            out.extend_from_slice(b"{\"keysym\":");
            push_u64(out, u64::from(k));
            out.push(b'}');
        }
        None => out.extend_from_slice(b"{\"keysym\":null}"),
    }
    FastOutcome::Written
}

fn push_security_result(result: Result<u8, Refusal>, out: &mut Vec<u8>) {
    match result {
        Ok(t) => {
            out.extend_from_slice(b"{\"type\":");
            push_u64(out, u64::from(t));
            out.push(b'}');
        }
        Err(Refusal::CredentialsRequired) => {
            out.extend_from_slice(b"{\"refusal\":\"credentialsRequired\"}");
        }
        Err(Refusal::PasswordRequired) => {
            out.extend_from_slice(b"{\"refusal\":\"passwordRequired\"}");
        }
        Err(Refusal::NoSupportedSecurityType(offered)) => {
            out.extend_from_slice(b"{\"offered\":[");
            for (idx, &t) in offered.iter().enumerate() {
                if idx != 0 {
                    out.push(b',');
                }
                push_u64(out, u64::from(t));
            }
            out.extend_from_slice(b"],\"refusal\":\"noSupportedSecurityType\"}");
        }
    }
}

fn vnc_security_choose(request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    let Some(mut scanner) = ObjScanner::new(request) else {
        return FastOutcome::Fallback;
    };
    let mut offered_buf = [0u8; 32];
    let mut offered_len: Option<usize> = None;
    let mut has_username: Option<bool> = None;
    let mut has_password: Option<bool> = None;
    loop {
        let Ok(next) = scanner.next_field() else {
            return FastOutcome::Fallback;
        };
        let Some((key, raw)) = next else { break };
        match key {
            "offered" if offered_len.is_none() => {
                let Some(len) = parse_u8_array(raw, &mut offered_buf) else {
                    return FastOutcome::Fallback;
                };
                offered_len = Some(len);
            }
            "hasUsername" if has_username.is_none() => {
                let Some(val) = parse_bool(raw) else {
                    return FastOutcome::Fallback;
                };
                has_username = Some(val);
            }
            "hasPassword" if has_password.is_none() => {
                let Some(val) = parse_bool(raw) else {
                    return FastOutcome::Fallback;
                };
                has_password = Some(val);
            }
            _ => return FastOutcome::Fallback,
        }
    }
    let Some(len) = offered_len else {
        return FastOutcome::Fallback;
    };
    let Some(offered) = offered_buf.get(..len) else {
        return FastOutcome::Fallback;
    };
    let res = rules::choose_security(
        offered,
        has_username.unwrap_or(false),
        has_password.unwrap_or(false),
    );
    push_security_result(res, out);
    FastOutcome::Written
}

fn vnc_security_server_chosen(request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    let Some(mut scanner) = ObjScanner::new(request) else {
        return FastOutcome::Fallback;
    };
    let mut word: Option<u32> = None;
    let mut has_username: Option<bool> = None;
    loop {
        let Ok(next) = scanner.next_field() else {
            return FastOutcome::Fallback;
        };
        let Some((key, raw)) = next else { break };
        match key {
            "word" if word.is_none() => {
                let Some(val) = parse_u32(raw) else {
                    return FastOutcome::Fallback;
                };
                word = Some(val);
            }
            "hasUsername" if has_username.is_none() => {
                let Some(val) = parse_bool(raw) else {
                    return FastOutcome::Fallback;
                };
                has_username = Some(val);
            }
            _ => return FastOutcome::Fallback,
        }
    }
    let Some(word) = word else {
        return FastOutcome::Fallback;
    };
    let res = rules::server_chosen_security(word, has_username.unwrap_or(false));
    push_security_result(res, out);
    FastOutcome::Written
}

const B64_INVALID: u8 = 0xFF;

#[allow(clippy::indexing_slicing, reason = "compile-time ASCII LUT init: all indices < 128")]
const fn make_b64_table() -> [u8; 128] {
    let mut table = [B64_INVALID; 128];
    let mut i: u8 = 0;
    while i < 26 {
        table[b'A'.saturating_add(i) as usize] = i;
        table[b'a'.saturating_add(i) as usize] = i.saturating_add(26);
        i = i.saturating_add(1);
    }
    let mut d: u8 = 0;
    while d < 10 {
        table[b'0'.saturating_add(d) as usize] = d.saturating_add(52);
        d = d.saturating_add(1);
    }
    table[b'+' as usize] = 62;
    table[b'/' as usize] = 63;
    table
}

const B64_TABLE: [u8; 128] = make_b64_table();

/// Decodes a 16-byte standard base64 string (no padding) into 12 raw RFB banner bytes.
#[inline]
fn decode_b64_12(input: &[u8]) -> Option<[u8; 12]> {
    if input.len() != 16 {
        return None;
    }
    let mut out = [0u8; 12];
    let mut q = 0usize;
    while q < 4 {
        let base_in = q.saturating_mul(4);
        let base_out = q.saturating_mul(3);
        let a = *B64_TABLE.get(usize::from(*input.get(base_in)?))?;
        let b = *B64_TABLE.get(usize::from(*input.get(base_in.saturating_add(1))?))?;
        let c = *B64_TABLE.get(usize::from(*input.get(base_in.saturating_add(2))?))?;
        let d = *B64_TABLE.get(usize::from(*input.get(base_in.saturating_add(3))?))?;
        if (a | b | c | d) & 0xC0 != 0 {
            return None;
        }
        *out.get_mut(base_out)? = (a << 2) | (b >> 4);
        *out.get_mut(base_out.saturating_add(1))? = (b << 4) | (c >> 2);
        *out.get_mut(base_out.saturating_add(2))? = (c << 6) | d;
        q = q.saturating_add(1);
    }
    Some(out)
}

fn vnc_version(request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    let Some(mut scanner) = ObjScanner::new(request) else {
        return FastOutcome::Fallback;
    };
    let mut banner: Option<&str> = None;
    loop {
        let Ok(next) = scanner.next_field() else {
            return FastOutcome::Fallback;
        };
        let Some((key, raw)) = next else { break };
        match key {
            "banner" if banner.is_none() => {
                let Some(val) = parse_plain_str(raw) else {
                    return FastOutcome::Fallback;
                };
                banner = Some(val);
            }
            _ => return FastOutcome::Fallback,
        }
    }
    let Some(banner_b64) = banner else {
        return FastOutcome::Fallback;
    };
    let Some(raw_banner) = decode_b64_12(banner_b64.as_bytes()) else {
        return FastOutcome::Fallback;
    };
    let Some(server) = rules::server_minor(&raw_banner) else {
        out.extend_from_slice(b"null");
        return FastOutcome::Written;
    };
    let client = rules::client_minor(server);
    let reply_b64: &[u8] = match client {
        8 => b"UkZCIDAwMy4wMDgK",
        7 => b"UkZCIDAwMy4wMDcK",
        _ => b"UkZCIDAwMy4wMDMK",
    };
    out.extend_from_slice(b"{\"minor\":");
    push_u64(out, u64::from(client));
    out.extend_from_slice(b",\"reply\":\"");
    out.extend_from_slice(reply_b64);
    out.extend_from_slice(b"\",\"serverMinor\":");
    push_u64(out, u64::from(server));
    out.push(b'}');
    FastOutcome::Written
}

fn vnc_address_parse(request: &[u8], out: &mut Vec<u8>) -> FastOutcome {
    let Some(mut scanner) = ObjScanner::new(request) else {
        return FastOutcome::Fallback;
    };
    let mut text: Option<&str> = None;
    loop {
        let Ok(next) = scanner.next_field() else {
            return FastOutcome::Fallback;
        };
        let Some((key, raw)) = next else { break };
        match key {
            "text" if text.is_none() => {
                let Some(val) = parse_plain_str(raw) else {
                    return FastOutcome::Fallback;
                };
                text = Some(val);
            }
            _ => return FastOutcome::Fallback,
        }
    }
    let Some(text) = text else {
        return FastOutcome::Fallback;
    };
    let Some(address) = rules::parse_address(text) else {
        out.extend_from_slice(b"null");
        return FastOutcome::Written;
    };
    let label = rules::label(&address.host, address.port);
    out.extend_from_slice(b"{\"host\":");
    if push_json_str(out, &address.host).is_err() {
        return FastOutcome::Fallback;
    }
    out.extend_from_slice(b",\"label\":");
    if push_json_str(out, &label).is_err() {
        return FastOutcome::Fallback;
    }
    out.extend_from_slice(b",\"password\":");
    if push_opt_json_str(out, address.password.as_deref()).is_err() {
        return FastOutcome::Fallback;
    }
    out.extend_from_slice(b",\"port\":");
    push_u64(out, u64::from(address.port));
    out.extend_from_slice(b",\"username\":");
    if push_opt_json_str(out, address.username.as_deref()).is_err() {
        return FastOutcome::Fallback;
    }
    out.push(b'}');
    FastOutcome::Written
}
