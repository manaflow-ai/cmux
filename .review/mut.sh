#!/usr/bin/env bash
set -uo pipefail
cd cmux-tui
command -v cargo >/dev/null || ../scripts/install-rust-ci.sh
export PATH=$HOME/.cargo/bin:$PATH
[ -f ../ghostty-next/build.zig ] || (cd .. && git submodule update --init ghostty-next)
f=crates/cmux-terminal-projection/src/terminal.rs
cp $f /tmp/orig.rs
mut() { # name perl-expr
  cp /tmp/orig.rs $f
  perl -0pi -e "$2" $f
  if cmp -s /tmp/orig.rs $f; then echo "MUT $1: NOT APPLIED"; return; fi
  if cargo test --locked -q -p cmux-terminal-projection --lib printable_ascii_runs_parse_as_byte_by_byte >/tmp/m.log 2>&1; then echo "MUT $1: SURVIVED (test passed)"; else
    if grep -q "error\[" /tmp/m.log; then echo "MUT $1: COMPILE ERROR"; tail -5 /tmp/m.log; else echo "MUT $1: killed"; fi; fi
}
mut baseline 's/QQQnomatch//'
cp /tmp/orig.rs $f; cargo test --locked -q -p cmux-terminal-projection --lib printable_ascii_runs_parse_as_byte_by_byte 2>&1 | tail -3
mut no_charset_bail 's/(if self\.charsets\.get\(usize::from\(self\.shift_out\)\)\.copied\(\)\.unwrap_or\(false\) \{\n\s*)return 0;/${1}\/\/ x/'
mut no_insert_bail 's/ \|\| self\.insert \{\n(\s*)return 0;/ {\n${1}return 0;/'
mut no_clear_wide 's/Some\(WIDE_TAIL\) if at > 0 => Some\(at - 1\),/Some(WIDE_TAIL) if false => Some(at - 1),/'
mut no_clear_wide_head 's/Some\(WIDE\) if at \+ 1 < cols => Some\(at \+ 1\),/Some(WIDE) if false => Some(at + 1),/'
mut no_semantic 's/(self\.linefeed\(\);\n\s*)self\.semantic_next_row\(true\);(\n\s*self\.cursor\.x = 0;\n\s*\}\n\s*self\.cursor\.pending_wrap = false;\n\s*let style = self\.styles\.id\(self\.cursor\.style\);\n\s*let \(x, y\) = \(self\.cursor\.x, self\.cursor\.y\);\n\s*let take)/${1}${2}/'
mut no_wrapped_flag 's/(row\.wrapped = true;)(\n\s*\}\n\s*self\.linefeed\(\);\n\s*self\.semantic_next_row\(true\);\n\s*self\.cursor\.x = 0;\n\s*\}\n\s*self\.cursor\.pending_wrap = false;\n\s*let style = self\.styles\.id\(self\.cursor\.style\);\n\s*let \(x, y\) = \(self\.cursor\.x, self\.cursor\.y\);\n\s*let take)/${2}/'
mut pending_always 's/(self\.cursor\.x = cols - 1;\n\s*self\.cursor\.pending_wrap = )self\.autowrap;(\n\s*\} else \{\n\s*self\.cursor\.x = next;\n\s*\}\n\s*rest = rest)/${1}true;${2}/'
mut no_last_printed 's/self\.last_printed = Some\(\(u32::from\(last\), 1\)\);/let _ = last;/'
mut no_utf8_bail 's/self\.state != State::Ground \|\| self\.utf8_need > 0 \|\| self\.insert/self.state != State::Ground || self.insert/'
mut style_once 's/(let take = rest\.len\(\)\.min)/let _s = 0;\n            $1/'
cp /tmp/orig.rs $f
